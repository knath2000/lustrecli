import Foundation
import LustreCore

enum MediaTransferError: Error, LocalizedError {
    case invalidURL
    case invalidResponse
    case unexpectedContentType
    case responseTooSmall
    case incompleteResponse
    case rangesUnsupported

    var errorDescription: String? {
        switch self {
        case .invalidURL: "The media URL is not safe to fetch."
        case .invalidResponse: "The provider did not return a successful media response."
        case .unexpectedContentType: "The provider returned an HTML, JSON, or XML response instead of media."
        case .responseTooSmall: "The provider response was too small to be a media file."
        case .incompleteResponse: "The provider closed the connection before sending the whole file."
        case .rangesUnsupported: "The provider does not support the requested byte range."
        }
    }
}

/// A remote media file, and the only code that opens one.
///
/// Every request made through a source follows the same rules: the URL, each redirect and the
/// final address must pass the URL policy, and the response must be successful media.
struct MediaSource: Sendable {
    typealias URLPolicy = @Sendable (URL) -> Bool

    let url: URL
    var headers: [String: String] = [:]
    var isAllowed: URLPolicy = URLSafetyPolicy.isAllowed

    var host: String { url.host ?? "" }

    func makeSession(maxConnections: Int = 1) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = maxConnections
        return URLSession(configuration: configuration, delegate: MediaRedirectDelegate(isAllowed: isAllowed), delegateQueue: nil)
    }

    /// Sends a `HEAD` request and returns its validated response.
    func head(using session: URLSession) async throws -> HTTPURLResponse {
        guard isAllowed(url) else { throw MediaTransferError.invalidURL }
        var request = makeRequest(timeout: 30)
        request.httpMethod = "HEAD"
        return try validate(try await session.data(for: request).1)
    }

    /// Opens the media body. Callers that stop reading early must cancel `bytes.task`.
    func open(
        range: ClosedRange<Int64>? = nil,
        ifRange: String? = nil,
        timeout: TimeInterval = 60,
        using session: URLSession
    ) async throws -> (bytes: URLSession.AsyncBytes, response: HTTPURLResponse) {
        guard isAllowed(url) else { throw MediaTransferError.invalidURL }
        var request = makeRequest(timeout: timeout)
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
            request.setValue(ifRange, forHTTPHeaderField: "If-Range")
        } else if requiresInitialRange, request.value(forHTTPHeaderField: "Range") == nil {
            request.setValue("bytes=0-", forHTTPHeaderField: "Range")
        }
        let (bytes, response) = try await session.bytes(for: request)
        do {
            return (bytes, try validate(response))
        } catch {
            bytes.task.cancel()
            throw error
        }
    }

    /// Downloads the whole file over one connection, replacing whatever is at `file`.
    func download(to file: URL, onProgress: @Sendable (DownloadProgress) async -> Void) async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await open(using: session)
        let total = response.mediaLength
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var written: Int64 = 0
        try await bytes.forEachBlock(of: 64 * 1_024) { block in
            try handle.write(contentsOf: block)
            written += Int64(block.count)
            await onProgress(DownloadProgress(bytesWritten: written, totalBytes: total))
        }
        guard written >= 1_024 else { throw MediaTransferError.responseTooSmall }
        // A compressed response is decoded in transit, so its declared length says nothing about the file.
        if let total, response.value(forHTTPHeaderField: "Content-Encoding") == nil, written != total {
            throw MediaTransferError.incompleteResponse
        }
    }

    /// Whether the source currently answers with playable media.
    func isReachable() async -> Bool {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        return (try? await open(range: 0...0, timeout: 20, using: session)) != nil
    }

    private func makeRequest(timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        return request
    }

    private func validate(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else { throw MediaTransferError.invalidResponse }
        guard isAllowed(http.url ?? url) else { throw MediaTransferError.invalidURL }
        if http.statusCode == 416 { throw MediaTransferError.rangesUnsupported }
        guard (200...299).contains(http.statusCode) else { throw MediaTransferError.invalidResponse }
        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        guard ["video/", "audio/", "application/octet-stream"].contains(where: contentType.hasPrefix) else {
            throw MediaTransferError.unexpectedContentType
        }
        return http
    }

    /// These CDNs reject a plain `GET` that has no `Range` header.
    private var requiresInitialRange: Bool {
        ["cloudatacdn.com", "mxcontent.net"].contains { host.lowercased() == $0 || host.lowercased().hasSuffix(".\($0)") }
    }
}

extension MediaSource {
    init(_ quality: ResolvedQuality) {
        self.init(url: quality.url, headers: quality.headers)
    }
}

extension HTTPURLResponse {
    /// The size of the media body, when the server declares one.
    var mediaLength: Int64? {
        if expectedContentLength > 0 { return expectedContentLength }
        if let total = contentRange?.total { return total }
        return value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0) }.flatMap { $0 > 0 ? $0 : nil }
    }

    /// The bytes a `206` response says it carries. The total is `nil` when the server sends `*`.
    var contentRange: (range: ClosedRange<Int64>, total: Int64?)? {
        guard let header = value(forHTTPHeaderField: "Content-Range"),
              let match = header.wholeMatch(of: /\s*bytes\s+(\d+)-(\d+)\/(\d+|\*)\s*/.ignoresCase()),
              let lower = Int64(match.1), let upper = Int64(match.2), lower <= upper else { return nil }
        return (lower...upper, Int64(match.3))
    }
}

extension URLSession.AsyncBytes {
    /// Delivers the body in blocks, checking for cancellation before each one.
    func forEachBlock(of size: Int, _ body: (Data) async throws -> Void) async throws {
        var block = Data()
        block.reserveCapacity(size)
        for try await byte in self {
            block.append(byte)
            guard block.count == size else { continue }
            try Task.checkCancellation()
            try await body(block)
            block.removeAll(keepingCapacity: true)
        }
        try Task.checkCancellation()
        if !block.isEmpty { try await body(block) }
    }
}

private final class MediaRedirectDelegate: NSObject, URLSessionTaskDelegate {
    private let isAllowed: MediaSource.URLPolicy

    init(isAllowed: @escaping MediaSource.URLPolicy) {
        self.isAllowed = isAllowed
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(request.url.map(isAllowed) == true ? request : nil)
    }
}
