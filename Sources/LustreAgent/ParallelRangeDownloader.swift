import Foundation
import LustreCore

public struct ParallelRangeProgress: Sendable, Equatable {
    public let completedBytes: Int64
    public let totalBytes: Int64?
    public let rangesDone: Int
    public let rangesTotal: Int
}

public enum ParallelRangeDownloadError: Error, LocalizedError {
    case invalidURL
    case invalidResponse
    case unexpectedContentType
    case responseTooSmall
    case rangeRejected
    case rangesUnsupported
    case ifRangeMismatch

    public var errorDescription: String? {
        switch self {
        case .invalidURL: "The media URL is not safe to fetch."
        case .invalidResponse: "The provider did not return a successful media response."
        case .unexpectedContentType: "The provider returned an HTML, JSON, or XML response instead of media."
        case .responseTooSmall: "The provider response was too small to be a media file."
        case .rangeRejected: "The provider rejected the requested byte range (HTTP 416)."
        case .rangesUnsupported: "The provider does not advertise support for parallel byte ranges."
        case .ifRangeMismatch: "If-Range mismatch; restarting from byte 0."
        }
    }
}

public struct ParallelRangeResult: Sendable {
    public let destination: URL
    public let resumeState: DownloadResumeState
}

public struct ParallelRangeRequest: Sendable {
    public let jobID: UUID
    public let sourcePageURL: URL
    public let title: String?
    public let mediaURL: URL
    public let headers: [String: String]
    public let destinationDirectory: URL
    public let destinationFilename: URL
    public let maxStreams: Int
    public let chunkSize: Int64
    public let resumeState: DownloadResumeState?
    public let onProgress: @Sendable (DownloadProgress) async -> Void
    public let onWorkerEvent: @Sendable (String) async -> Void
    /// Called once with the result of the byte-range probe so the caller can remember whether
    /// this host supports parallel ranges (`ProviderCDNRegistry`).
    public let onRangeProbe: @Sendable (Bool) async -> Void

    public init(
        jobID: UUID,
        sourcePageURL: URL,
        title: String?,
        mediaURL: URL,
        headers: [String: String],
        destinationDirectory: URL,
        destinationFilename: URL,
        maxStreams: Int,
        chunkSize: Int64,
        resumeState: DownloadResumeState?,
        onProgress: @escaping @Sendable (DownloadProgress) async -> Void,
        onWorkerEvent: @escaping @Sendable (String) async -> Void,
        onRangeProbe: @escaping @Sendable (Bool) async -> Void = { _ in }
    ) {
        self.jobID = jobID
        self.sourcePageURL = sourcePageURL
        self.title = title
        self.mediaURL = mediaURL
        self.headers = headers
        self.destinationDirectory = destinationDirectory
        self.destinationFilename = destinationFilename
        self.maxStreams = max(1, min(maxStreams, 8))
        self.chunkSize = max(1_024 * 1_024, chunkSize)
        self.resumeState = resumeState
        self.onProgress = onProgress
        self.onWorkerEvent = onWorkerEvent
        self.onRangeProbe = onRangeProbe
    }
}

public enum ParallelRangeDownloader {
    private enum RangeProbeResult: String {
        case partialContent = "206"
        case fullResponse = "200"
        case failed = "error"
        case skipped = "skipped"
    }

    private struct Probe {
        let response: HTTPURLResponse
        let totalBytes: Int64?
        let etag: String?
        let lastModified: String?
    }

    private static func log(_ message: String) {
        fputs("ParallelRange: \(message)\n", stderr)
    }

    fileprivate struct ChunkWork {
        let index: Int
        let range: ClosedRange<Int64>
    }

    public static func download(_ request: ParallelRangeRequest) async throws -> ParallelRangeResult {
        if ProcessInfo.processInfo.environment["LUSTRE_TEST_SKIP_SAFETY"] != "1" {
            guard URLSafetyPolicy.isAllowed(request.mediaURL) else { throw ParallelRangeDownloadError.invalidURL }
        }
        try FileManager.default.createDirectory(at: request.destinationDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: partialDirectory(for: request.jobID), withIntermediateDirectories: true)

        let hostBudget = AgentConfiguration.load().downloadMaxConnectionsPerHost
        await HostConnectionGovernor.shared.setLimit(hostBudget)

        let probeSession = makeSession(maxConnections: 1)
        defer { probeSession.invalidateAndCancel() }

        let probe: Probe
        do {
            probe = try await probeHead(session: probeSession, request: request)
            try validateMediaResponse(probe.response)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ParallelRangeDownloadError {
            // Some hosts reject HEAD even though GET works. Fall back rather
            // than failing the whole download from an unsupported probe.
            if case .invalidURL = error { throw error }
            return try await singleStreamDownload(
                request: request,
                session: probeSession,
                totalBytes: nil,
                startingOffset: 0,
                etag: nil,
                lastModified: nil
            )
        } catch {
            return try await singleStreamDownload(
                request: request,
                session: probeSession,
                totalBytes: nil,
                startingOffset: 0,
                etag: nil,
                lastModified: nil
            )
        }

        let total = probe.totalBytes
        let resume = request.resumeState
        let resumeValid = resume.flatMap { isResumeValid(state: $0, etag: probe.etag, lastModified: probe.lastModified, total: total) } ?? false
        let startingOffset: Int64 = resumeValid ? (resume?.byteOffset ?? 0) : 0

        if let total, startingOffset >= total {
            _ = try await finalizeNoOpDownload(request: request, resumeState: resume)
            throw CancellationError.destinationAlreadyComplete
        }

        if let total, total < request.chunkSize {
            return try await singleStreamDownload(
                request: request,
                session: probeSession,
                totalBytes: total,
                startingOffset: startingOffset,
                etag: probe.etag,
                lastModified: probe.lastModified
            )
        }

        let acceptsRangesHint = probe.response.value(forHTTPHeaderField: "Accept-Ranges")?
            .lowercased()
            .contains("bytes") == true
        let probeResult: RangeProbeResult
        if total == nil {
            probeResult = .skipped
        } else {
            probeResult = await advertiseRangeSupport(session: probeSession, request: request)
        }
        log("range probe: host=\(request.mediaURL.host ?? "?") header=\(acceptsRangesHint ? "bytes" : "none") result=\(probeResult.rawValue)")
        let accepted = probeResult == .partialContent
        await request.onRangeProbe(accepted)
        guard accepted else {
            return try await singleStreamDownload(
                request: request,
                session: probeSession,
                totalBytes: total,
                startingOffset: startingOffset,
                etag: probe.etag,
                lastModified: probe.lastModified
            )
        }

        guard let total else {
            return try await singleStreamDownload(
                request: request,
                session: probeSession,
                totalBytes: nil,
                startingOffset: startingOffset,
                etag: probe.etag,
                lastModified: probe.lastModified
            )
        }

        let partialPath = partialFile(for: request)
        let chunkSize = effectiveChunkSize(totalBytes: total, requested: request.chunkSize)
        let chunks = makeChunks(totalBytes: total, startingOffset: startingOffset, chunkSize: chunkSize)
        guard !chunks.isEmpty else {
            return try await singleStreamDownload(
                request: request,
                session: probeSession,
                totalBytes: total,
                startingOffset: startingOffset,
                etag: probe.etag,
                lastModified: probe.lastModified
            )
        }

        try preparePartialFile(at: partialPath, totalBytes: total)
        let workerCount = min(request.maxStreams, chunks.count)
        await request.onWorkerEvent(
            "Range fan-out: \(chunks.count) chunks of \(formatBytes(chunkSize)) with \(workerCount) connection\(workerCount == 1 ? "" : "s")."
        )

        let chunkQueue = ChunkQueue(chunks: chunks)
        let completedRangesBox = CompletedRangesBox(initial: resumeValid ? (resume?.rangesCompleted ?? []) : [])
        let progressBox = ChunkProgressBox()
        let totalBox = AtomicInt64(value: startingOffset)
        let rateBox = ChunkRateBox()
        let reporter = ProgressReporter(request: request, total: total, totalBox: totalBox, completedRangesBox: completedRangesBox, plannedCount: chunks.count)

        do {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for _ in 0..<workerCount {
                    group.addTask {
                        try await runWorker(
                            request: request,
                            queue: chunkQueue,
                            partialPath: partialPath,
                            totalBox: totalBox,
                            progressBox: progressBox,
                            completedRangesBox: completedRangesBox,
                            rateBox: rateBox,
                            reporter: reporter,
                            etag: probe.etag,
                            lastModified: probe.lastModified,
                            totalBytes: total
                        )
                    }
                }
                try await group.waitForAll()
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ParallelRangeDownloadError {
            // If a server ignored a Range request mid-flight, restart from zero
            // on the single-stream path rather than leaving a corrupted file.
            if case .rangesUnsupported = error {
                try? FileManager.default.removeItem(at: partialPath)
                return try await singleStreamDownload(
                    request: request,
                    session: probeSession,
                    totalBytes: nil,
                    startingOffset: 0,
                    etag: nil,
                    lastModified: nil
                )
            }
            throw error
        }

        await reporter.finish()

        let finalResume = DownloadResumeState(
            byteOffset: total,
            totalBytes: total,
            etag: probe.etag,
            lastModified: probe.lastModified,
            startedAt: resume?.startedAt ?? .now,
            rangesCompleted: completedRangesBox.snapshot()
        )
        let destination = request.destinationFilename
        try FileManager.default.moveItem(at: partialPath, to: destination)
        try? FileManager.default.removeItem(at: partialDirectory(for: request.jobID))
        return ParallelRangeResult(destination: destination, resumeState: finalResume)
    }

    public static func partialDirectory(for jobID: UUID) -> URL {
        AgentPaths.partialsDirectory.appending(path: jobID.uuidString, directoryHint: .isDirectory)
    }

    public static func partialFile(for request: ParallelRangeRequest) -> URL {
        partialDirectory(for: request.jobID).appending(path: request.destinationFilename.lastPathComponent + ".part")
    }

    public static func metadataFile(for request: ParallelRangeRequest) -> URL {
        partialDirectory(for: request.jobID).appending(path: request.destinationFilename.lastPathComponent + ".meta.json")
    }

    public static func removePartials(for jobID: UUID) {
        try? FileManager.default.removeItem(at: partialDirectory(for: jobID))
    }

    private static func makeSession(maxConnections: Int) -> URLSession {
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.httpMaximumConnectionsPerHost = max(1, min(maxConnections, 8))
        let delegate = AgentDownloadRedirectDelegate()
        return URLSession(configuration: sessionConfig, delegate: delegate, delegateQueue: nil)
    }

    private static func probeHead(session: URLSession, request: ParallelRangeRequest) async throws -> Probe {
        var headRequest = URLRequest(url: request.mediaURL)
        headRequest.httpMethod = "HEAD"
        headRequest.timeoutInterval = 30
        applyHeaders(request.headers, to: &headRequest)
        let (_, response) = try await session.data(for: headRequest)
        guard let http = response as? HTTPURLResponse else { throw ParallelRangeDownloadError.invalidResponse }
        if ProcessInfo.processInfo.environment["LUSTRE_TEST_SKIP_SAFETY"] != "1" {
            guard URLSafetyPolicy.isAllowed(http.url ?? request.mediaURL) else { throw ParallelRangeDownloadError.invalidURL }
        }
        guard (200...299).contains(http.statusCode) else { throw ParallelRangeDownloadError.invalidResponse }
        let total = expectedBytes(from: http)
        let etag = http.value(forHTTPHeaderField: "ETag")
        let lastModified = http.value(forHTTPHeaderField: "Last-Modified")
        return Probe(response: http, totalBytes: total, etag: etag, lastModified: lastModified)
    }

    /// Probes with a small `Range:` GET even when the HEAD response omitted `Accept-Ranges`,
    /// because several CDNs honor ranges without advertising them. A `200` means the server
    /// ignored the header; the body is never consumed so a full file is not buffered.
    private static func advertiseRangeSupport(session: URLSession, request: ParallelRangeRequest) async -> RangeProbeResult {
        var rangeRequest = URLRequest(url: request.mediaURL)
        rangeRequest.httpMethod = "GET"
        rangeRequest.timeoutInterval = 30
        applyHeaders(request.headers, to: &rangeRequest)
        rangeRequest.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        do {
            let (bytes, response) = try await session.bytes(for: rangeRequest)
            guard let http = response as? HTTPURLResponse else { return .failed }
            log("range probe response: status=\(http.statusCode) contentRange=\(http.value(forHTTPHeaderField: "Content-Range") ?? "none")")
            // Do not consume the body here. If the server ignored Range and
            // returned 200, iterating would buffer the entire media file; the
            // sequence is cancelled when it goes out of scope.
            _ = bytes
            switch http.statusCode {
            case 206: return .partialContent
            case 200: return .fullResponse
            default: return .failed
            }
        } catch {
            return .failed
        }
    }

    private static func singleStreamDownload(
        request: ParallelRangeRequest,
        session: URLSession,
        totalBytes: Int64?,
        startingOffset: Int64,
        etag: String?,
        lastModified: String?
    ) async throws -> ParallelRangeResult {
        var downloadRequest = URLRequest(url: request.mediaURL)
        downloadRequest.httpMethod = "GET"
        downloadRequest.timeoutInterval = 600
        applyHeaders(request.headers, to: &downloadRequest)
        if startingOffset > 0 {
            downloadRequest.setValue("bytes=\(startingOffset)-", forHTTPHeaderField: "Range")
        }

        let partialPath = partialFile(for: request)
        try preparePartialFile(at: partialPath, totalBytes: totalBytes, minimumSize: startingOffset)
        let handle = try FileHandle(forWritingTo: partialPath)
        defer { try? handle.close() }
        var offset = startingOffset
        if offset > 0 {
            try handle.seek(toOffset: UInt64(offset))
        }

        let (bytes, response) = try await session.bytes(for: downloadRequest)
        guard let http = response as? HTTPURLResponse else { throw ParallelRangeDownloadError.invalidResponse }
        if ProcessInfo.processInfo.environment["LUSTRE_TEST_SKIP_SAFETY"] != "1" {
            guard URLSafetyPolicy.isAllowed(http.url ?? request.mediaURL) else { throw ParallelRangeDownloadError.invalidURL }
        }
        guard (200...299).contains(http.statusCode) else { throw ParallelRangeDownloadError.invalidResponse }
        try validateMediaResponse(http)
        if offset > 0, http.statusCode != 206 {
            // The server ignored our resume Range and returned the whole file.
            try handle.truncate(atOffset: 0)
            try handle.seek(toOffset: 0)
            offset = 0
        }
        let responseTotal = expectedBytes(from: http) ?? totalBytes
        var buffer = Data()
        buffer.reserveCapacity(64 * 1024)
        var totalWritten = offset
        for try await byte in bytes {
            if Task.isCancelled { throw CancellationError() }
            buffer.append(byte)
            if buffer.count >= 64 * 1024 {
                try handle.write(contentsOf: buffer)
                totalWritten += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                await request.onProgress(DownloadProgress(bytesWritten: totalWritten, totalBytes: responseTotal))
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            totalWritten += Int64(buffer.count)
            await request.onProgress(DownloadProgress(bytesWritten: totalWritten, totalBytes: responseTotal))
        }
        try handle.close()
        guard totalWritten >= 1_024 else { throw ParallelRangeDownloadError.responseTooSmall }
        let destination = request.destinationFilename
        try FileManager.default.moveItem(at: partialPath, to: destination)
        try? FileManager.default.removeItem(at: partialDirectory(for: request.jobID))
        return ParallelRangeResult(
            destination: destination,
            resumeState: DownloadResumeState(
                byteOffset: totalWritten,
                totalBytes: responseTotal,
                etag: etag ?? http.value(forHTTPHeaderField: "ETag"),
                lastModified: lastModified ?? http.value(forHTTPHeaderField: "Last-Modified"),
                startedAt: request.resumeState?.startedAt ?? .now,
                rangesCompleted: []
            )
        )
    }

    /// Keeps the default chunk size for small/medium files, but uses larger chunks for very
    /// large files so chunk bookkeeping and per-request overhead do not dominate. The slow-edge
    /// recycle threshold still applies to each chunk.
    private static func effectiveChunkSize(totalBytes: Int64, requested: Int64) -> Int64 {
        let sixteenMB: Int64 = 16 * 1_024 * 1_024
        let thirtyTwoMB: Int64 = 32 * 1_024 * 1_024
        if totalBytes >= 8 * 1_024 * 1_024 * 1_024 {
            return max(requested, thirtyTwoMB)
        }
        if totalBytes >= 2 * 1_024 * 1_024 * 1_024 {
            return max(requested, sixteenMB)
        }
        return requested
    }

    private static func makeChunks(totalBytes: Int64, startingOffset: Int64, chunkSize: Int64) -> [ClosedRange<Int64>] {        guard totalBytes > startingOffset, chunkSize > 0 else { return [] }
        var output: [ClosedRange<Int64>] = []
        var cursor = max(0, startingOffset)
        while cursor < totalBytes {
            let upper = min(totalBytes - 1, cursor + chunkSize - 1)
            output.append(cursor...upper)
            cursor = upper + 1
        }
        return output
    }

    private static func runWorker(
        request: ParallelRangeRequest,
        queue: ChunkQueue,
        partialPath: URL,
        totalBox: AtomicInt64,
        progressBox: ChunkProgressBox,
        completedRangesBox: CompletedRangesBox,
        rateBox: ChunkRateBox,
        reporter: ProgressReporter,
        etag: String?,
        lastModified: String?,
        totalBytes: Int64
    ) async throws {
        var session = makeSession(maxConnections: 1)
        defer { session.invalidateAndCancel() }
        let handle = try FileHandle(forWritingTo: partialPath)
        defer { try? handle.close() }

        while let work = queue.next() {
            let host = request.mediaURL.host ?? ""
            await HostConnectionGovernor.shared.acquire(host: host)
            let started = Date()
            do {
                try await runChunkWorker(
                    session: session,
                    request: request,
                    handle: handle,
                    work: work,
                    totalBox: totalBox,
                    progressBox: progressBox,
                    completedRangesBox: completedRangesBox,
                    reporter: reporter,
                    etag: etag,
                    lastModified: lastModified,
                    totalBytes: totalBytes
                )
            } catch {
                await HostConnectionGovernor.shared.release(host: host)
                throw error
            }
            await HostConnectionGovernor.shared.release(host: host)
            let elapsed = max(Date().timeIntervalSince(started), 0.001)
            let bytes = Double(work.range.upperBound - work.range.lowerBound + 1)
            let rate = bytes / elapsed / 1_048_576.0
            let best = rateBox.observe(rate)
            await request.onWorkerEvent("chunk [\(work.range.lowerBound)–\(work.range.upperBound)] done")

            // A slow CDN edge can pin one connection while the others are fast.
            // Recycle that connection for the next chunk so it can land on a
            // fresh edge instead of becoming the download's tail latency.
            if queue.hasRemaining, rate < max(0.35, best * 0.35) {
                session.invalidateAndCancel()
                session = makeSession(maxConnections: 1)
                await request.onWorkerEvent("recycled slow connection after \(String(format: "%.2f", rate)) MB/s chunk")
            }
        }
    }

    private static func runChunkWorker(
        session: URLSession,
        request: ParallelRangeRequest,
        handle: FileHandle,
        work: ChunkWork,
        totalBox: AtomicInt64,
        progressBox: ChunkProgressBox,
        completedRangesBox: CompletedRangesBox,
        reporter: ProgressReporter,
        etag: String?,
        lastModified: String?,
        totalBytes: Int64
    ) async throws {
        var attempt = 0
        while true {
            attempt += 1
            do {
                try await runChunkWorkerOnce(
                    session: session,
                    request: request,
                    handle: handle,
                    work: work,
                    totalBox: totalBox,
                    progressBox: progressBox,
                    reporter: reporter,
                    etag: etag,
                    lastModified: lastModified,
                    totalBytes: totalBytes
                )
                completedRangesBox.append(work.range)
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ParallelRangeDownloadError {
                if case .rangesUnsupported = error { throw error }
                if attempt >= 3 {
                    await request.onWorkerEvent("chunk [\(work.range.lowerBound)–\(work.range.upperBound)] failed: \(error.errorDescription ?? "unknown")")
                    throw error
                }
                let backoff = UInt64(50_000_000) * UInt64(attempt)
                try? await Task.sleep(nanoseconds: backoff)
            } catch {
                if attempt >= 3 {
                    await request.onWorkerEvent("chunk [\(work.range.lowerBound)–\(work.range.upperBound)] failed: \(error.localizedDescription)")
                    throw error
                }
                let backoff = UInt64(50_000_000) * UInt64(attempt)
                try? await Task.sleep(nanoseconds: backoff)
            }
        }
    }

    private static func runChunkWorkerOnce(
        session: URLSession,
        request: ParallelRangeRequest,
        handle: FileHandle,
        work: ChunkWork,
        totalBox: AtomicInt64,
        progressBox: ChunkProgressBox,
        reporter: ProgressReporter,
        etag: String?,
        lastModified: String?,
        totalBytes: Int64
    ) async throws {
        var rangeRequest = URLRequest(url: request.mediaURL)
        rangeRequest.httpMethod = "GET"
        rangeRequest.timeoutInterval = 600
        applyHeaders(request.headers, to: &rangeRequest)
        rangeRequest.setValue("bytes=\(work.range.lowerBound)-\(work.range.upperBound)", forHTTPHeaderField: "Range")
        if let etag {
            let value = etag.hasPrefix("\"") ? etag : "\"\(etag)\""
            rangeRequest.setValue(value, forHTTPHeaderField: "If-Range")
        } else if let lastModified {
            rangeRequest.setValue(lastModified, forHTTPHeaderField: "If-Range")
        }
        let (bytes, response) = try await session.bytes(for: rangeRequest)
        guard let http = response as? HTTPURLResponse else { throw ParallelRangeDownloadError.invalidResponse }
        if ProcessInfo.processInfo.environment["LUSTRE_TEST_SKIP_SAFETY"] != "1" {
            guard URLSafetyPolicy.isAllowed(http.url ?? request.mediaURL) else { throw ParallelRangeDownloadError.invalidURL }
        }
        if http.statusCode == 416 {
            throw ParallelRangeDownloadError.rangeRejected
        }
        if work.range.lowerBound >= totalBytes {
            return
        }
        guard http.statusCode == 206 else {
            // A 200 means the server ignored Range (or If-Range detected a
            // changed file). Writing it from the chunk offset would corrupt
            // the file, so abandon the fan-out and restart single-stream.
            throw ParallelRangeDownloadError.rangesUnsupported
        }
        try validateMediaResponse(http)

        try handle.seek(toOffset: UInt64(work.range.lowerBound))
        var buffer = Data()
        buffer.reserveCapacity(1_048_576)
        var cursor = work.range.lowerBound
        var chunkWritten: Int64 = 0
        for try await byte in bytes {
            if Task.isCancelled { throw CancellationError() }
            buffer.append(byte)
            if buffer.count >= 1_048_576 {
                try handle.write(contentsOf: buffer)
                cursor += Int64(buffer.count)
                chunkWritten += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                let delta = progressBox.record(chunkIndex: work.index, bytes: chunkWritten)
                if delta > 0 {
                    totalBox.add(delta)
                    await reporter.tick()
                }
                if cursor > work.range.upperBound { break }
            }
        }
        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            cursor += Int64(buffer.count)
            chunkWritten += Int64(buffer.count)
            buffer.removeAll(keepingCapacity: true)
        }
        let delta = progressBox.record(chunkIndex: work.index, bytes: chunkWritten)
        if delta > 0 {
            totalBox.add(delta)
            await reporter.tick(force: true)
        }
    }

    private static func preparePartialFile(at url: URL, totalBytes: Int64?, minimumSize: Int64 = 0) throws {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let target: Int64
        if let totalBytes {
            target = max(0, max(totalBytes, minimumSize))
        } else {
            target = max(0, minimumSize)
        }
        guard target > 0 else { return }
        try handle.truncate(atOffset: UInt64(target))
    }

    private static func finalizeNoOpDownload(request: ParallelRangeRequest, resumeState: DownloadResumeState?) async throws -> ParallelRangeResult {
        let partialPath = partialFile(for: request)
        try? FileManager.default.removeItem(at: partialPath)
        let destination = request.destinationFilename
        if !FileManager.default.fileExists(atPath: destination.path) {
            try Data().write(to: destination)
        }
        return ParallelRangeResult(destination: destination, resumeState: resumeState ?? DownloadResumeState())
    }

    private static func isResumeValid(state: DownloadResumeState, etag: String?, lastModified: String?, total: Int64?) -> Bool {
        guard state.isFresh() else { return false }
        if let etag, let stored = state.etag, etag != stored { return false }
        if let lastModified, let stored = state.lastModified, lastModified != stored { return false }
        if let total, let stored = state.totalBytes, total != stored { return false }
        return true
    }

    private static func applyHeaders(_ headers: [String: String], to request: inout URLRequest) {
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
    }

    private static func formatBytes(_ value: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: value)
    }
}

private extension CancellationError {
    static var destinationAlreadyComplete: CancellationError { CancellationError() }
}

private final class ChunkQueue: @unchecked Sendable {
    private let lock = NSLock()
    private let chunks: [ClosedRange<Int64>]
    private var nextIndex = 0

    init(chunks: [ClosedRange<Int64>]) {
        self.chunks = chunks
    }

    func next() -> ParallelRangeDownloader.ChunkWork? {
        lock.lock()
        defer { lock.unlock() }
        guard nextIndex < chunks.count else { return nil }
        let index = nextIndex
        nextIndex += 1
        return ParallelRangeDownloader.ChunkWork(index: index, range: chunks[index])
    }

    var hasRemaining: Bool {
        lock.withLock { nextIndex < chunks.count }
    }
}

private final class ChunkProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var bytesByChunk: [Int: Int64] = [:]

    func record(chunkIndex: Int, bytes: Int64) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        let previous = bytesByChunk[chunkIndex] ?? 0
        guard bytes > previous else { return 0 }
        bytesByChunk[chunkIndex] = bytes
        return bytes - previous
    }
}

private final class ChunkRateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var best: Double = 0

    func observe(_ rate: Double) -> Double {
        lock.lock()
        defer { lock.unlock() }
        best = max(best, rate)
        return best
    }
}

private final class ProgressReporter: @unchecked Sendable {
    private let total: Int64?
    private let totalBox: AtomicInt64
    private let completedRangesBox: CompletedRangesBox
    private let plannedCount: Int
    private let onProgress: @Sendable (DownloadProgress) async -> Void
    private let onWorkerEvent: @Sendable (String) async -> Void
    private let lock = NSLock()
    private var lastEmitted: Int64 = 0

    init(request: ParallelRangeRequest, total: Int64?, totalBox: AtomicInt64, completedRangesBox: CompletedRangesBox, plannedCount: Int) {
        self.total = total
        self.totalBox = totalBox
        self.completedRangesBox = completedRangesBox
        self.plannedCount = plannedCount
        self.onProgress = request.onProgress
        self.onWorkerEvent = request.onWorkerEvent
    }

    func tick(force: Bool = false) async {
        let current = totalBox.value
        var shouldEmit = false
        lock.withLock {
            if force {
                shouldEmit = current > lastEmitted
            } else if current - lastEmitted >= 512 * 1024 {
                shouldEmit = true
            }
            if shouldEmit { lastEmitted = current }
        }
        guard shouldEmit else { return }
        await onProgress(DownloadProgress(bytesWritten: current, totalBytes: total))
    }

    func finish() async {
        await onProgress(DownloadProgress(bytesWritten: totalBox.value, totalBytes: total))
        await onWorkerEvent("All \(plannedCount) range chunks completed.")
    }
}

final class AtomicInt64: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Int64
    init(value: Int64) { self.storage = value }
    var value: Int64 { lock.withLock { storage } }
    func add(_ delta: Int64) { lock.withLock { storage += delta } }
}

final class CompletedRangesBox: @unchecked Sendable {
    private let lock = NSLock()
    private var ranges: [ClosedRange<Int64>]
    init(initial: [ClosedRange<Int64>]) { self.ranges = initial }
    func append(_ range: ClosedRange<Int64>) {
        lock.withLock { ranges.append(range) }
    }
    func snapshot() -> [ClosedRange<Int64>] {
        lock.withLock { ranges }
    }
}