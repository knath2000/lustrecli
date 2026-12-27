import Foundation
@testable import LustreAgent
import Testing

@Suite(.timeLimit(.minutes(1))) struct LoopbackServerTests {
    private func status(_ request: String) -> Int? {
        if case .rejected(let status, _) = HTTPRequest.parse(Data(request.utf8)) { return status }
        return nil
    }

    @Test(arguments: [("-1", 400), ("abc", 400), ("+5", 400), ("", 400), ("9223372036854775807", 413), ("99999999999999999999999", 413), ("8388609", 413)])
    func `a dishonest length is rejected`(length: String, expected: Int) {
        #expect(status("POST /v1/jobs HTTP/1.1\r\nContent-Length: \(length)\r\n\r\nbody") == expected)
    }

    @Test func `endless headers are rejected`() {
        #expect(status("GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: 70_000)) == 413)
    }

    @Test func `a request is complete once its whole body has arrived`() throws {
        let head = "POST /v1/jobs HTTP/1.1\r\nContent-Length: 4\r\nAuthorization: Bearer t\r\n\r\n"
        guard case .incomplete = HTTPRequest.parse(Data((head + "bod").utf8)) else { Issue.record("Must wait for the body."); return }
        guard case .complete(let request) = HTTPRequest.parse(Data((head + "body!").utf8)) else { Issue.record("Must accept the body."); return }
        #expect(request.method == "POST")
        #expect(request.path == "/v1/jobs")
        #expect(request.headers["authorization"] == "Bearer t")
        #expect(request.body == Data("body".utf8))
    }

    @Test func `the server survives malformed requests and restarts of its listener`() async throws {
        let database = FileManager.default.temporaryDirectory.appending(path: "loopback-\(UUID().uuidString).sqlite3")
        let service = try AgentService(databaseURL: database, automaticallyStartsDownloads: false)
        let server = try LoopbackServer(service: service, token: "token", port: 0)
        let port = try await server.start()

        let reply = try await rawRequest("POST /v1/jobs HTTP/1.1\r\nContent-Length: -5\r\n\r\n", port: port)
        #expect(reply.hasPrefix("HTTP/1.1 400"))
        let health = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/health")!)
        #expect((health.1 as? HTTPURLResponse)?.statusCode == 200)

        // The listener reports a second state change here, which must not resume `start` again.
        server.cancel()
        try await Task.sleep(for: .milliseconds(100))
    }

    /// URLSession refuses to send an invalid length, so this writes the bytes itself.
    private func rawRequest(_ text: String, port: UInt16) async throws -> String {
        try await UserPrompt.waiting {
            let socket = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(socket) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
            try #require(connected == 0)
            let bytes = Array(text.utf8)
            try #require(send(socket, bytes, bytes.count, 0) == bytes.count)
            var buffer = [UInt8](repeating: 0, count: 1_024)
            let count = recv(socket, &buffer, buffer.count, 0)
            return String(decoding: buffer.prefix(max(count, 0)), as: UTF8.self)
        }
    }
}
