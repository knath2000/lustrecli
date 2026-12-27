import Foundation
@testable import LustreAgent
import LustreCore
import os
import Testing

@Suite(.timeLimit(.minutes(1))) struct WebDAVClientTests {
    private static let sharedMedia = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 17) })
    private var media: Data { Self.sharedMedia }

    private func client(_ server: LocalHTTPServer) -> WebDAVClient {
        WebDAVClient(baseURL: server.url, remotePath: "/Videos/New clips", username: "user", password: "secret", allowInvalidCertificate: false)
    }

    private func source(_ server: LocalHTTPServer) -> MediaSource {
        MediaSource(url: server.url, isAllowed: { _ in true })
    }

    private func recorder() -> (OSAllocatedUnfairLock<[DownloadProgress]>, WebDAVClient.ProgressHandler) {
        let log = OSAllocatedUnfairLock<[DownloadProgress]>(initialState: [])
        return (log, { progress in log.withLock { $0.append(progress) } })
    }

    @Test func `uploading a file creates its folder and reports progress`() async throws {
        let server = try await LocalHTTPServer { .init(status: $0.method == "MKCOL" ? 405 : 201) }
        let file = FileManager.default.temporaryDirectory.appending(path: "webdav-\(UUID().uuidString).mp4")
        try media.write(to: file)
        let (progress, record) = recorder()

        let location = try await client(server).upload(file, as: "clip.mp4", contentType: "video/mp4", onProgress: record)

        #expect(server.requests.map(\.method) == ["MKCOL", "MKCOL", "PUT"])
        #expect(server.requests.map(\.path) == ["/Videos/", "/Videos/New%20clips/", "/Videos/New%20clips/clip.mp4"])
        let put = try #require(server.requests.last)
        #expect(put.body == media)
        #expect(put.headers["content-type"] == "video/mp4")
        #expect(server.requests.allSatisfy { $0.headers["authorization"] == "Basic dXNlcjpzZWNyZXQ=" })
        #expect(location.lastPathComponent == "clip.mp4")
        let reports = progress.withLock { $0 }
        #expect(reports.first?.bytesWritten == 0)
        #expect(reports.last?.fraction == 1)
        #expect(reports.allSatisfy { $0.phase == .uploading })
    }

    @Test func `streaming sends the source without staging it`() async throws {
        let media = media
        let origin = try await LocalHTTPServer { .media(media, for: $0) }
        let server = try await LocalHTTPServer { _ in .init(status: 201) }
        let (progress, record) = recorder()

        _ = try await client(server).stream(source(origin), as: "clip.mp4", onProgress: record)

        let put = try #require(server.requests.last)
        #expect(put.body == media)
        #expect(put.headers["content-length"] == String(media.count))
        #expect(progress.withLock { $0 }.last?.fraction == 1)
    }

    @Test func `a source that ends early fails the upload`() async throws {
        let media = media
        let origin = try await LocalHTTPServer { _ in .init(headers: ["Content-Type": "video/mp4"], body: media, cutOff: 200_000) }
        let server = try await LocalHTTPServer { _ in .init(status: 201) }
        await #expect(throws: (any Error).self) {
            _ = try await client(server).stream(source(origin), as: "clip.mp4", onProgress: { _ in })
        }
        #expect(!server.requests.contains { $0.method == "PUT" }, "The server must never see a complete upload.")
    }

    @Test func `a rejected upload reports the server's status`() async throws {
        let media = media
        let origin = try await LocalHTTPServer { .media(media, for: $0) }
        let server = try await LocalHTTPServer { .init(status: $0.method == "PUT" ? 507 : 201) }
        await #expect {
            _ = try await client(server).stream(source(origin), as: "clip.mp4", onProgress: { _ in })
        } throws: { $0.localizedDescription.contains("507") }
    }

    @Test(arguments: [true, false]) func `cancelling stops an upload the server never answers`(streaming: Bool) async throws {
        let media = media
        let origin = try await LocalHTTPServer { .media(media, for: $0) }
        let server = try await LocalHTTPServer { request in
            if request.method == "PUT" { try? await Task.sleep(for: .seconds(20)) }
            return .init(status: 201)
        }
        let file = FileManager.default.temporaryDirectory.appending(path: "webdav-\(UUID().uuidString).mp4")
        try media.write(to: file)
        let task = Task {
            if streaming { return try await client(server).stream(source(origin), as: "clip.mp4", onProgress: { _ in }) }
            return try await client(server).upload(file, as: "clip.mp4", onProgress: { _ in })
        }
        while !server.requests.contains(where: { $0.method == "PUT" }) { try await Task.sleep(for: .milliseconds(10)) }

        let cancelled = ContinuousClock.now
        task.cancel()
        await #expect(throws: (any Error).self) { _ = try await task.value }
        #expect(ContinuousClock.now - cancelled < .seconds(5))
    }

    @Test func `the connection test cleans up after itself`() async throws {
        let server = try await LocalHTTPServer { .init(status: $0.method == "DELETE" ? 204 : 201) }
        try await client(server).testWriteAccess()
        #expect(server.requests.map(\.method) == ["MKCOL", "MKCOL", "PUT", "DELETE"])
        #expect(server.requests[2].path == server.requests[3].path)
    }

    @Test func `a folder that cannot be created stops the upload`() async throws {
        let server = try await LocalHTTPServer { _ in .init(status: 403) }
        await #expect(throws: WebDAVError.self) { try await client(server).testWriteAccess() }
        #expect(server.requests.count == 1)
    }
}
