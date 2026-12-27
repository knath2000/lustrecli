import Foundation
import Network
import os

/// A real HTTP server on a free loopback port. Serves one request per connection.
final class LocalHTTPServer: Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        var body = Data()

        var range: ClosedRange<Int>? {
            guard let match = headers["range"]?.wholeMatch(of: /bytes=(\d+)-(\d+)/),
                  let lower = Int(match.1), let upper = Int(match.2) else { return nil }
            return lower...upper
        }
    }

    struct Response: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        /// Closes the connection after this many body bytes, although `Content-Length` promises more.
        var cutOff: Int?
    }

    let url: URL
    private let listener: NWListener
    private let received: OSAllocatedUnfairLock<[Request]>

    /// Requests received so far, in completion order.
    var requests: [Request] { received.withLock { $0 } }

    init(_ respond: @escaping @Sendable (Request) async -> Response) async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let received = OSAllocatedUnfairLock<[Request]>(initialState: [])
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            Task {
                defer { connection.cancel() }
                guard let request = try? await Self.read(from: connection) else { return }
                received.withLock { $0.append(request) }
                await Self.send(await respond(request), to: request, over: connection)
            }
        }
        let states = AsyncStream<NWListener.State> { continuation in
            listener.stateUpdateHandler = { continuation.yield($0) }
        }
        listener.start(queue: .global())
        for await state in states {
            if case .ready = state { break }
            if case .failed(let error) = state { throw error }
        }
        self.listener = listener
        self.received = received
        url = URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/")!
    }

    deinit { listener.cancel() }

    private static func read(from connection: NWConnection) async throws -> Request {
        var buffer = Data()
        let separator = Data("\r\n\r\n".utf8)
        while buffer.range(of: separator) == nil { buffer += try await receive(from: connection) }
        let headerEnd = buffer.range(of: separator)!
        let lines = String(decoding: buffer[..<headerEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let requestLine = lines[0].split(separator: " ")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let parts = line.split(separator: ":", maxSplits: 1)
            headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces)
        }
        var body = Data(buffer[headerEnd.upperBound...])
        if let length = headers["content-length"].flatMap({ Int($0) }) {
            while body.count < length { body += try await receive(from: connection) }
        } else if headers["transfer-encoding"] == "chunked" {
            while !body.suffix(5).elementsEqual("0\r\n\r\n".utf8) { body += try await receive(from: connection) }
            body = decodeChunks(body)
        }
        return Request(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers, body: body)
    }

    private static func decodeChunks(_ encoded: Data) -> Data {
        var output = Data(), rest = encoded[...]
        while let lineEnd = rest.range(of: Data("\r\n".utf8)),
              let size = Int(String(decoding: rest[..<lineEnd.lowerBound], as: UTF8.self), radix: 16), size > 0 {
            output += rest[lineEnd.upperBound..<(lineEnd.upperBound + size)]
            rest = rest[(lineEnd.upperBound + size + 2)...]
        }
        return output
    }

    private static func receive(from connection: NWConnection) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
                if let data, !data.isEmpty { continuation.resume(returning: data) }
                else { continuation.resume(throwing: error ?? NWError.posix(.ECONNRESET)) }
            }
        }
    }

    private static func send(_ response: Response, to request: Request, over connection: NWConnection) async {
        var headers = response.headers
        headers["Content-Length"] = headers["Content-Length"] ?? String(response.body.count)
        headers["Connection"] = "close"
        var message = Data("HTTP/1.1 \(response.status) Test\r\n".utf8)
        for (name, value) in headers { message += Data("\(name): \(value)\r\n".utf8) }
        message += Data("\r\n".utf8)
        if request.method != "HEAD" { message += response.body.prefix(response.cutOff ?? .max) }
        await withCheckedContinuation { continuation in
            connection.send(content: message, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in continuation.resume() })
        }
    }
}

extension LocalHTTPServer.Response {
    /// Serves `media` like a CDN that honors `Range` and strong-validator `If-Range` headers.
    static func media(_ media: Data, for request: LocalHTTPServer.Request, etag: String? = "\"v1\"") -> Self {
        var headers = ["Content-Type": "video/mp4"]
        headers["ETag"] = etag
        if let condition = request.headers["if-range"], condition != etag || condition.hasPrefix("W/") {
            return Self(headers: headers, body: media)
        }
        guard let range = request.range else { return Self(headers: headers, body: media) }
        headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound)/\(media.count)"
        return Self(status: 206, headers: headers, body: media.subdata(in: range.lowerBound..<(range.upperBound + 1)))
    }
}
