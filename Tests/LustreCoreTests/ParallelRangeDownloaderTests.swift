import Foundation
@testable import LustreAgent
import LustreCore
import os
import Testing

@Suite(.timeLimit(.minutes(1))) struct ParallelRangeDownloaderTests {
    private static let chunk = 1_024 * 1_024
    /// Four chunks of data in which every chunk is different.
    private static let sharedMedia = Data((0..<4 * chunk).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ $0 >> 13) })
    private var media: Data { Self.sharedMedia }
    private let directory = FileManager.default.temporaryDirectory.appending(path: "ranges-\(UUID().uuidString)", directoryHint: .isDirectory)

    private func downloader(_ server: LocalHTTPServer, streams: Int = 1, events: TransferEvents = .init()) -> ParallelRangeDownloader {
        ParallelRangeDownloader(
            source: MediaSource(url: server.url, isAllowed: { _ in true }),
            directory: directory, maxStreams: streams, chunkSize: Int64(Self.chunk), events: events
        )
    }

    /// Chunk requests only, without the small support probe.
    private func chunkRanges(_ server: LocalHTTPServer) -> [ClosedRange<Int>] {
        server.requests.compactMap(\.range).filter { $0.count > 1_024 }
    }

    /// Runs a download that is cancelled once two chunks are saved.
    private func interrupt(_ server: LocalHTTPServer) async throws {
        let saved = AsyncStream<Void>.makeStream()
        let task = Task {
            try await downloader(server, events: TransferEvents(onWorkerEvent: { event in
                if event.hasSuffix("done") { saved.continuation.yield() }
            })).download()
        }
        var iterator = saved.stream.makeAsyncIterator()
        await iterator.next()
        await iterator.next()
        task.cancel()
        await #expect(throws: (any Error).self) { try await task.value }
    }

    /// Serves two chunks, then stalls so that the test can interrupt the download.
    private func stallingServer(etag: String = "\"v1\"") async throws -> (LocalHTTPServer, resume: @Sendable () -> Void) {
        let stalls = OSAllocatedUnfairLock(initialState: true)
        let media = media
        let server = try await LocalHTTPServer { request in
            if let range = request.range, range.lowerBound >= 2 * Self.chunk, stalls.withLock({ $0 }) {
                try? await Task.sleep(for: .seconds(1))
            }
            return .media(media, for: request, etag: etag)
        }
        return (server, { stalls.withLock { $0 = false } })
    }

    @Test(arguments: [1, 4]) func `ranges are reassembled in order`(streams: Int) async throws {
        let media = media
        let server = try await LocalHTTPServer { .media(media, for: $0) }
        let supported = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let file = try await downloader(server, streams: streams, events: TransferEvents(onRangeProbe: { value in
            supported.withLock { $0 = value }
        })).download()
        #expect(try Data(contentsOf: file) == media)
        #expect(chunkRanges(server).count == 4)
        #expect(supported.withLock { $0 } == true)
    }

    @Test func `an interrupted download fetches only what is missing`() async throws {
        let (server, resume) = try await stallingServer()
        try await interrupt(server)
        resume()
        let before = chunkRanges(server).count
        let firstProgress = OSAllocatedUnfairLock<Int64?>(initialState: nil)

        let file = try await downloader(server, events: TransferEvents(onProgress: { progress in
            firstProgress.withLock { $0 = $0 ?? progress.bytesWritten }
        })).download()

        #expect(try Data(contentsOf: file) == media)
        let resumed = chunkRanges(server).dropFirst(before).filter { $0.lowerBound < 2 * Self.chunk }
        #expect(resumed.isEmpty, "Completed chunks must not be downloaded again.")
        #expect(firstProgress.withLock { $0 } == Int64(2 * Self.chunk))
    }

    @Test func `a finished partial needs no more ranges`() async throws {
        let media = media
        let server = try await LocalHTTPServer { .media(media, for: $0) }
        _ = try await downloader(server).download()
        let before = chunkRanges(server).count
        // The app can stop after the last chunk but before the file is moved into place.
        #expect(try Data(contentsOf: try await downloader(server).download()) == media)
        #expect(chunkRanges(server).count == before)
    }

    private enum Damage: CaseIterable { case newVersion, missingFile, shortFile, expired, unreadableRecord }

    @Test(arguments: Damage.allCases) private func `unusable partial data is downloaded again`(damage: Damage) async throws {
        let (original, _) = try await stallingServer()
        try await interrupt(original)
        let file = directory.appending(path: "media.part"), record = directory.appending(path: "media.meta.json")
        switch damage {
        case .newVersion: break
        case .missingFile: try FileManager.default.removeItem(at: file)
        case .shortFile: try Data(count: 10).write(to: file)
        case .unreadableRecord: try Data("{".utf8).write(to: record)
        case .expired:
            var state = try JSONDecoder().decode(DownloadResumeState.self, from: Data(contentsOf: record))
            state.startedAt = .now.addingTimeInterval(-73 * 3_600)
            try JSONEncoder().encode(state).write(to: record)
        }
        let current = damage == .newVersion ? Data(media.reversed()) : media
        let server = try await LocalHTTPServer { .media(current, for: $0, etag: damage == .newVersion ? "\"v2\"" : "\"v1\"") }

        let result = try await downloader(server).download()

        #expect(try Data(contentsOf: result) == current)
        #expect(chunkRanges(server).count == 4)
    }

    @Test func `a weak tag is never sent as a range condition`() async throws {
        let media = media
        let server = try await LocalHTTPServer { .media(media, for: $0, etag: "W/\"v1\"") }
        #expect(try Data(contentsOf: try await downloader(server).download()) == media)
        #expect(server.requests.allSatisfy { $0.headers["if-range"] == nil })
        #expect(chunkRanges(server).count == 4)
    }

    @Test func `a file that changes midway is restarted without old bytes`() async throws {
        let media = media, replacement = Data(repeating: 7, count: 2 * Self.chunk)
        let server = try await LocalHTTPServer { request in
            let changed = (request.range?.lowerBound ?? .max) >= Self.chunk && request.method == "GET"
            return .media(changed ? replacement : media, for: request, etag: changed ? "\"v2\"" : "\"v1\"")
        }
        #expect(try Data(contentsOf: try await downloader(server).download()) == replacement)
    }

    @Test func `a server that serves a different range is not trusted`() async throws {
        let media = media
        let server = try await LocalHTTPServer { request in
            var response = LocalHTTPServer.Response.media(media, for: request)
            if let range = request.range, range.count > 1_024 {
                response.headers["Content-Range"] = "bytes 0-\(range.count - 1)/\(media.count)"
            }
            return response
        }
        #expect(try Data(contentsOf: try await downloader(server).download()) == media)
    }

    @Test func `a truncated chunk is retried and a truncated file fails`() async throws {
        let media = media
        let cuts = OSAllocatedUnfairLock(initialState: 1)
        let flaky = try await LocalHTTPServer { request in
            var response = LocalHTTPServer.Response.media(media, for: request)
            if (request.range?.count ?? 0) > 1_024, cuts.withLock({ $0 -= 1; return $0 >= 0 }) { response.cutOff = 5_000 }
            return response
        }
        #expect(try Data(contentsOf: try await downloader(flaky).download()) == media)

        let broken = try await LocalHTTPServer { _ in .init(headers: ["Content-Type": "video/mp4"], body: media, cutOff: 5_000) }
        let target = directory.appending(path: "broken.part")
        await #expect(throws: (any Error).self) {
            try await MediaSource(url: broken.url, isAllowed: { _ in true }).download(to: target, onProgress: { _ in })
        }
    }

    @Test func `servers without ranges use one connection`() async throws {
        let media = media
        let server = try await LocalHTTPServer { _ in .init(headers: ["Content-Type": "video/mp4"], body: media) }
        #expect(try Data(contentsOf: try await downloader(server, streams: 4).download()) == media)
        #expect(chunkRanges(server).isEmpty)
    }

    @Test func `private addresses are refused by default`() async throws {
        let server = try await LocalHTTPServer { _ in .init(headers: ["Content-Type": "video/mp4"], body: Data(count: 2_000)) }
        await #expect(throws: MediaTransferError.self) {
            try await ParallelRangeDownloader(source: MediaSource(url: server.url), directory: directory).download()
        }
        #expect(server.requests.isEmpty)
    }

    @Test func `only expired partials are swept`() throws {
        let old = directory.appending(path: "old"), recent = directory.appending(path: "recent")
        for folder in [old, recent] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try FileManager.default.setAttributes([.modificationDate: Date.now.addingTimeInterval(-73 * 3_600)], ofItemAtPath: old.path)

        PartialDownload.removeExpired(in: directory, ttlHours: 72)

        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: recent.path))
    }

    @Test func `removing a job removes its partial download`() async throws {
        let database = FileManager.default.temporaryDirectory.appending(path: "partial-cleanup-\(UUID().uuidString).sqlite3")
        let service = try AgentService(databaseURL: database, automaticallyStartsDownloads: false)
        let job = try await service.createJob(CreateJobRequest(sourcePageURL: URL(string: "https://example.com/video")!))
        let partial = PartialDownload.directory(for: job.id)
        try FileManager.default.createDirectory(at: partial, withIntermediateDirectories: true)
        try await service.removeJob(id: job.id)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
    }

    @Test func `stored jobs with the old resume field still load`() async throws {
        let store = try JobStore(databaseURL: FileManager.default.temporaryDirectory.appending(path: "resume-\(UUID().uuidString).sqlite3"))
        let resume = DownloadResumeState(byteOffset: 512, totalBytes: 1_024, etag: "etag", rangesCompleted: [0...511])
        let job = try await store.create(DownloadJob(sourcePageURL: URL(string: "https://example.com/video")!, resumeState: resume))
        #expect(try await store.job(id: job.id)?.resumeState == resume)
    }
}
