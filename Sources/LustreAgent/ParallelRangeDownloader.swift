import Foundation
import LustreCore

/// Callbacks from a direct transfer. All of them are optional.
struct TransferEvents: Sendable {
    var onProgress: @Sendable (DownloadProgress) async -> Void = { _ in }
    var onWorkerEvent: @Sendable (String) async -> Void = { _ in }
    /// Called with the result of the byte-range probe, so the caller can remember whether this
    /// host supports parallel ranges.
    var onRangeProbe: @Sendable (Bool) async -> Void = { _ in }
}

/// Downloads one media file over several connections, continuing earlier work when the file is
/// unchanged. Falls back to a single connection when the server cannot do byte ranges.
struct ParallelRangeDownloader: Sendable {
    let source: MediaSource
    /// Holds this download's partial file. Keep it after a failure to resume later.
    let directory: URL
    var maxStreams = 8
    var chunkSize: Int64 = 8 * 1_024 * 1_024
    var resumeTTLHours = DownloadResumeState.ttlHoursDefault
    var events = TransferEvents()

    /// Returns the finished file, which is still inside `directory`.
    func download() async throws -> URL {
        guard let target = try await probe() else { return try await downloadWithoutRanges() }
        do {
            return try await downloadRanges(of: target)
        } catch MediaTransferError.rangesUnsupported {
            // The file changed, or the server ignores ranges after all. The saved bytes are unusable.
            try? FileManager.default.removeItem(at: directory)
            return try await downloadWithoutRanges()
        } catch MediaTransferError.invalidResponse {
            // Some hosts refuse parallel requests but accept a single one. Keep the saved bytes in
            // case this fails too.
            return try await downloadWithoutRanges()
        }
    }

    private struct Target {
        let totalBytes: Int64
        let validators: MediaValidators
    }

    /// Finds out whether the file can be fetched in ranges. Several CDNs honor ranges without
    /// advertising them, and some reject `HEAD`, so only a real ranged `GET` settles it.
    private func probe() async throws -> Target? {
        let session = source.makeSession()
        defer { session.invalidateAndCancel() }
        let response: HTTPURLResponse
        do {
            response = try await source.head(using: session)
        } catch MediaTransferError.invalidURL {
            throw MediaTransferError.invalidURL
        } catch {
            try Task.checkCancellation()
            return nil
        }
        guard let total = response.mediaLength, total >= chunkSize else { return nil }
        let ranged = try? await source.open(range: 0...1_023, timeout: 30, using: session)
        // The body may be the whole file, so never read it.
        ranged?.bytes.task.cancel()
        try Task.checkCancellation()
        let supported = ranged?.response.statusCode == 206
        fputs("ParallelRange: host=\(source.host) ranges=\(supported ? "yes" : "no")\n", stderr)
        await events.onRangeProbe(supported)
        return supported ? Target(totalBytes: total, validators: MediaValidators(response)) : nil
    }

    private func downloadWithoutRanges() async throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A separate file, so bytes from an earlier ranged attempt can never end up in this one.
        let file = directory.appending(path: "single.part")
        do {
            try await source.download(to: file, onProgress: events.onProgress)
            return file
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    private func downloadRanges(of target: Target) async throws -> URL {
        let partial = try PartialDownload(
            in: directory, totalBytes: target.totalBytes, validators: target.validators, ttlHours: resumeTTLHours
        )
        let chunks = partial.missingChunks(of: effectiveChunkSize(for: target.totalBytes))
        let ledger = RangeLedger(partial: partial, chunks: chunks, onProgress: events.onProgress)
        await ledger.reportResumedBytes()

        if !chunks.isEmpty {
            await HostConnectionGovernor.shared.setLimit(AgentConfiguration.load().downloadMaxConnectionsPerHost)
            let workers = min(max(1, min(maxStreams, 8)), chunks.count)
            let resumed = partial.state.byteOffset
            await events.onWorkerEvent(
                (resumed > 0 ? "Resuming after \(resumed.formatted(.byteCount(style: .file))). " : "")
                + "Range fan-out: \(chunks.count) chunks with \(workers) connection\(workers == 1 ? "" : "s")."
            )
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<workers {
                    group.addTask { try await work(through: ledger, writingTo: partial.file, target: target) }
                }
                // Leaving the group on the first failure cancels the other workers.
                for try await _ in group {}
            }
            await events.onWorkerEvent("All \(chunks.count) range chunks completed.")
        }
        guard try partial.file.fileSize() == target.totalBytes else { throw MediaTransferError.incompleteResponse }
        return partial.file
    }

    /// Uses larger chunks for very large files so per-request overhead does not dominate.
    private func effectiveChunkSize(for totalBytes: Int64) -> Int64 {
        let megabyte: Int64 = 1_024 * 1_024
        return switch totalBytes {
        case (8_192 * megabyte)...: max(chunkSize, 32 * megabyte)
        case (2_048 * megabyte)...: max(chunkSize, 16 * megabyte)
        default: chunkSize
        }
    }

    private func work(through ledger: RangeLedger, writingTo file: URL, target: Target) async throws {
        var session = source.makeSession()
        defer { session.invalidateAndCancel() }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }

        while let chunk = await ledger.nextChunk() {
            let started = ContinuousClock.now
            try await withHostConnection {
                try await fetchWithRetry(chunk, using: session, into: handle, ledger: ledger, target: target)
            }
            let seconds = max((ContinuousClock.now - started) / .seconds(1), 0.001)
            let rate = Double(chunk.count) / seconds / 1_048_576
            try await ledger.complete(chunk)
            await events.onWorkerEvent("chunk [\(chunk.lowerBound)–\(chunk.upperBound)] done")

            // A slow CDN edge can pin one connection while the others are fast. Reconnect so the
            // next chunk can land on another edge instead of becoming the download's tail.
            if await ledger.isSlow(rate) {
                session.invalidateAndCancel()
                session = source.makeSession()
                await events.onWorkerEvent("recycled slow connection after \(String(format: "%.2f", rate)) MB/s chunk")
            }
        }
    }

    private func withHostConnection(_ body: () async throws -> Void) async throws {
        await HostConnectionGovernor.shared.acquire(host: source.host)
        let result: Result<Void, any Error>
        do {
            try Task.checkCancellation()
            result = .success(try await body())
        } catch {
            result = .failure(error)
        }
        await HostConnectionGovernor.shared.release(host: source.host)
        try result.get()
    }

    private func fetchWithRetry(
        _ chunk: ClosedRange<Int64>, using session: URLSession, into handle: FileHandle, ledger: RangeLedger, target: Target
    ) async throws {
        for attempt in 1... {
            do {
                return try await fetch(chunk, using: session, into: handle, ledger: ledger, target: target)
            } catch MediaTransferError.rangesUnsupported {
                throw MediaTransferError.rangesUnsupported
            } catch {
                try Task.checkCancellation()
                guard attempt < 3 else {
                    await events.onWorkerEvent("chunk [\(chunk.lowerBound)–\(chunk.upperBound)] failed: \(error.localizedDescription)")
                    throw error
                }
                try await Task.sleep(for: .milliseconds(50 * attempt))
            }
        }
    }

    private func fetch(
        _ chunk: ClosedRange<Int64>, using session: URLSession, into handle: FileHandle, ledger: RangeLedger, target: Target
    ) async throws {
        let (bytes, response) = try await source.open(range: chunk, ifRange: target.validators.ifRange, timeout: 600, using: session)
        // Anything but exactly the requested bytes would corrupt the file at this offset.
        guard response.statusCode == 206, let served = response.contentRange, served.range == chunk,
              served.total == nil || served.total == target.totalBytes else {
            bytes.task.cancel()
            throw MediaTransferError.rangesUnsupported
        }
        try handle.seek(toOffset: UInt64(chunk.lowerBound))
        var written: Int64 = 0
        try await bytes.forEachBlock(of: 1_048_576) { block in
            guard written + Int64(block.count) <= Int64(chunk.count) else { throw MediaTransferError.incompleteResponse }
            try handle.write(contentsOf: block)
            written += Int64(block.count)
            await ledger.report(written, of: chunk)
        }
        guard written == Int64(chunk.count) else { throw MediaTransferError.incompleteResponse }
        // The ledger is about to vouch for these bytes, so they must survive a crash.
        try handle.synchronize()
    }
}

/// Shared bookkeeping for the connections of one download: which chunk is next, what is done,
/// and how far the whole transfer has come.
private actor RangeLedger {
    private var partial: PartialDownload
    private var waiting: ArraySlice<ClosedRange<Int64>>
    private var unfinishedBytes: [ClosedRange<Int64>: Int64] = [:]
    private var bestRate = 0.0
    private var lastReported: Int64 = 0
    private let onProgress: @Sendable (DownloadProgress) async -> Void

    init(partial: PartialDownload, chunks: [ClosedRange<Int64>], onProgress: @escaping @Sendable (DownloadProgress) async -> Void) {
        self.partial = partial
        self.waiting = chunks[...]
        self.onProgress = onProgress
    }

    func nextChunk() -> ClosedRange<Int64>? {
        waiting.popFirst()
    }

    func report(_ bytes: Int64, of chunk: ClosedRange<Int64>) async {
        unfinishedBytes[chunk] = max(bytes, unfinishedBytes[chunk] ?? 0)
        await emit(minimumStep: 512 * 1_024)
    }

    func complete(_ chunk: ClosedRange<Int64>) async throws {
        try Task.checkCancellation()
        try partial.markCompleted(chunk)
        unfinishedBytes[chunk] = nil
        await emit(minimumStep: 1)
    }

    func reportResumedBytes() async {
        await emit(minimumStep: 1)
    }

    /// Records a chunk's speed, and says whether its connection is worth replacing.
    func isSlow(_ rate: Double) -> Bool {
        bestRate = max(bestRate, rate)
        return !waiting.isEmpty && rate < max(0.35, bestRate * 0.35)
    }

    private func emit(minimumStep: Int64) async {
        let current = partial.state.byteOffset + unfinishedBytes.values.reduce(0, +)
        guard current - lastReported >= minimumStep else { return }
        lastReported = current
        await onProgress(DownloadProgress(bytesWritten: current, totalBytes: partial.state.totalBytes))
    }
}
