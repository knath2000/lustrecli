import Foundation
@testable import LustreAgent
import LustreCore
import Testing

@Suite(.timeLimit(.minutes(1))) struct HLSDownloadTests {
    private struct EngineFailure: Error {}
    private let output = URL(filePath: "/tmp/video.mp4")

    @Test func `providers keep their engine order`() {
        let standard = AgentConfiguration(), preferring = AgentConfiguration(hlsVidaraURLSessionEnabled: true)
        #expect(HLSDownload.engines(for: .luluStream, configuration: standard) == [.urlSession])
        #expect(HLSDownload.engines(for: .vidara, configuration: standard) == [.ffmpeg, .urlSession])
        #expect(HLSDownload.engines(for: .vidara, configuration: preferring).prefix(2) == [.urlSession, .ffmpeg])
        #expect(HLSDownload.engines(for: .pmvHaven, configuration: preferring) == [.ffmpeg, .urlSession])
    }

    @Test func `a failed engine falls back to the next one`() async throws {
        var tried: [HLSDownload.Engine] = []
        let result = try await HLSDownload.firstSuccess(of: [.ffmpeg, .urlSession]) { engine in
            tried.append(engine)
            if engine == .ffmpeg { throw EngineFailure() }
            return output
        }
        #expect(result == output)
        #expect(tried == [.ffmpeg, .urlSession])
    }

    /// Engines report cancellation in different ways, so both forms must stop the fallback.
    @Test(arguments: [true, false]) func `cancelling never starts the fallback`(throwsCancellation: Bool) async {
        let task = Task {
            var tried = 0
            _ = try? await HLSDownload.firstSuccess(of: [.ffmpeg, .urlSession]) { _ in
                tried += 1
                withUnsafeCurrentTask { $0?.cancel() }
                if throwsCancellation { throw CancellationError() }
                throw EngineFailure()
            }
            return tried
        }
        #expect(await task.value == 1)
    }

    @Test func `a missing file is requested once`() async throws {
        let server = try await LocalHTTPServer { _ in .init(status: 404) }
        await #expect(throws: (any Error).self) {
            try await URLSessionHLSMaterializer.fetch(server.url, headers: [:], kind: "HLS segment", onRateLimit: {})
        }
        #expect(server.requests.count == 1)
    }

    @Test func `a server error is retried`() async throws {
        let server = try await LocalHTTPServer { [counter = Counter()] _ in
            await counter.next() == 1 ? .init(status: 503, headers: ["Retry-After": "0"]) : .init(body: Data("ok".utf8))
        }
        #expect(try await URLSessionHLSMaterializer.fetch(server.url, headers: [:], kind: "HLS key") == Data("ok".utf8))
        #expect(server.requests.count == 2)
    }

    private actor Counter {
        private var value = 0
        func next() -> Int { value += 1; return value }
    }
}
