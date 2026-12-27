import Foundation
import LustreCore

enum WebDAVError: Error, LocalizedError {
    case streamUnavailable
    case streamWriteFailed
    case directoryCreationFailed
    case uploadFailed(Int)
    case testCleanupFailed(Int)

    var errorDescription: String? {
        switch self {
        case .streamUnavailable: "Lustre could not create the direct transfer stream."
        case .streamWriteFailed: "Writing the direct transfer stream failed."
        case .directoryCreationFailed: "Lustre could not create the remote WebDAV directory."
        case .uploadFailed(let status): "The WebDAV server rejected the upload (HTTP \(status))."
        case .testCleanupFailed(let status): "Lustre could not remove its temporary WebDAV test file (HTTP \(status))."
        }
    }
}

/// Writes files into one folder of a WebDAV server, creating the folder when needed.
/// Cancelling the calling task stops any transfer.
struct WebDAVClient: Sendable {
    typealias ProgressHandler = @Sendable (DownloadProgress) async -> Void

    let baseURL: URL
    let remotePath: String
    let username: String
    let password: String
    let allowInvalidCertificate: Bool

    /// Uploads a local file and returns its remote location.
    func upload(_ file: URL, as filename: String, contentType: String = "application/octet-stream", onProgress: @escaping ProgressHandler) async throws -> URL {
        let size = try file.fileSize()
        return try await put(.file(file), length: size, as: filename, contentType: contentType, onProgress: onProgress)
    }

    /// Sends remote media straight to the server without storing it on this Mac. When the source
    /// does not declare its size, the media is staged locally first.
    func stream(_ source: MediaSource, as filename: String, onProgress: @escaping ProgressHandler) async throws -> URL {
        let session = source.makeSession()
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await source.open(using: session)
        guard let length = response.mediaLength else {
            bytes.task.cancel()
            let staging = FileManager.default.temporaryDirectory.appending(path: "lustre-webdav-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: staging) }
            try await source.download(to: staging, onProgress: onProgress)
            return try await upload(staging, as: filename, onProgress: onProgress)
        }
        return try await put(.stream(bytes), length: length, as: filename, onProgress: onProgress)
    }

    /// Confirms that files can be created and removed in the folder.
    func testWriteAccess() async throws {
        let filename = ".lustre-connection-test-\(UUID().uuidString).tmp"
        let location = try await put(.data(Data("Lustre WebDAV write test".utf8)), length: nil, as: filename, timeout: 30) { _ in }
        let status = try await send(request("DELETE", location))
        guard (200...299).contains(status) else { throw WebDAVError.testCleanupFailed(status) }
    }

    // MARK: - Requests

    private enum Body {
        case data(Data)
        case file(URL)
        case stream(URLSession.AsyncBytes)
    }

    private func put(
        _ body: Body, length: Int64?, as filename: String,
        contentType: String = "application/octet-stream", timeout: TimeInterval = 7_200,
        onProgress: @escaping ProgressHandler
    ) async throws -> URL {
        let location = try await prepareFolder().appending(path: filename, directoryHint: .notDirectory)
        var request = request("PUT", location, timeout: timeout)
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        @Sendable func report(_ sent: Int64) async {
            await onProgress(DownloadProgress(bytesWritten: length.map { min(sent, $0) } ?? sent, totalBytes: length, phase: .uploading))
        }
        await report(0)

        // Only the latest count matters, so a slow receiver never holds the upload back.
        let (sentBytes, continuation) = AsyncStream.makeStream(of: Int64.self, bufferingPolicy: .bufferingNewest(1))
        let delegate = makeDelegate { continuation.yield($0) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { for await sent in sentBytes { await report(sent) } }
            if case .stream(let bytes) = body, let length {
                let pipe = try UploadPipe()
                request.httpBodyStream = pipe.input
                request.setValue(String(length), forHTTPHeaderField: "Content-Length")
                group.addTask { try await pipe.send(bytes, length: length) }
            }
            group.addTask { [request] in
                defer { continuation.finish() }
                let status = try await send(request, body: body, delegate: delegate)
                guard (200...299).contains(status) else { throw WebDAVError.uploadFailed(status) }
            }
            // Leaving the group on the first failure cancels the other half of the transfer.
            for try await _ in group {}
        }
        if let length { await report(length) }
        return location
    }

    /// Creates each missing part of the remote folder and returns its URL.
    private func prepareFolder() async throws -> URL {
        var folder = baseURL
        for component in remotePath.split(separator: "/") {
            folder.append(path: String(component), directoryHint: .isDirectory)
            let status = try await send(request("MKCOL", folder))
            guard [200, 201, 204, 301, 405].contains(status) else { throw WebDAVError.directoryCreationFailed }
        }
        return folder
    }

    private func request(_ method: String, _ url: URL, timeout: TimeInterval = 30) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        let credentials = Data("\(username):\(password)".utf8).base64EncodedString()
        request.setValue("Basic \(credentials)", forHTTPHeaderField: "Authorization")
        return request
    }

    private func makeDelegate(onSent: @escaping @Sendable (Int64) -> Void = { _ in }) -> WebDAVSessionDelegate {
        WebDAVSessionDelegate(trustedHost: allowInvalidCertificate ? baseURL.host?.lowercased() : nil, onSent: onSent)
    }

    /// Sends a request and returns its HTTP status.
    private func send(_ request: URLRequest, body: Body? = nil, delegate: WebDAVSessionDelegate? = nil) async throws -> Int {
        let delegate = delegate ?? makeDelegate()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let response = switch body {
        case .data(let data): try await session.upload(for: request, from: data, delegate: delegate).1
        case .file(let file): try await session.upload(for: request, fromFile: file, delegate: delegate).1
        case .stream, nil: try await session.data(for: request, delegate: delegate).1
        }
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }
}

extension WebDAVClient {
    init(profile: WebDAVDestinationProfile, password: String) {
        self.init(
            baseURL: profile.baseURL, remotePath: profile.remotePath, username: profile.username,
            password: password, allowInvalidCertificate: profile.allowInvalidCertificate
        )
    }
}

/// Carries downloaded bytes into a request body.
///
/// `@unchecked` because Foundation streams are not `Sendable`: `input` is only handed to the
/// request, and `output` is only touched by the one task running `send`.
private final class UploadPipe: @unchecked Sendable {
    let input: InputStream
    private let output: OutputStream

    init() throws {
        var input: InputStream?
        var output: OutputStream?
        Stream.getBoundStreams(withBufferSize: 1_024 * 1_024, inputStream: &input, outputStream: &output)
        guard let input, let output else { throw WebDAVError.streamUnavailable }
        self.input = input
        self.output = output
        output.open()
    }

    /// Writes exactly `length` bytes. Closing the pipe tells the server that the file is complete,
    /// so a short source fails the upload instead.
    func send(_ bytes: URLSession.AsyncBytes, length: Int64) async throws {
        defer { output.close() }
        guard length >= 1_024 else { throw MediaTransferError.responseTooSmall }
        var sent: Int64 = 0
        try await bytes.forEachBlock(of: 64 * 1_024) { block in
            try await write(block)
            sent += Int64(block.count)
        }
        guard sent == length else { throw MediaTransferError.incompleteResponse }
    }

    private func write(_ block: Data) async throws {
        var rest = block[...]
        while !rest.isEmpty {
            // A full pipe would block this thread, so wait for the server to catch up instead.
            while !output.hasSpaceAvailable {
                guard output.streamStatus == .open else { throw WebDAVError.streamWriteFailed }
                try await Task.sleep(for: .milliseconds(2))
            }
            let count = rest.withUnsafeBytes { buffer in
                buffer.bindMemory(to: UInt8.self).baseAddress.map { output.write($0, maxLength: buffer.count) } ?? 0
            }
            guard count > 0 else { throw WebDAVError.streamWriteFailed }
            rest = rest.dropFirst(count)
        }
    }
}

private final class WebDAVSessionDelegate: NSObject, URLSessionTaskDelegate {
    /// The one host whose certificate is accepted without validation, if the user allowed it.
    private let trustedHost: String?
    private let onSent: @Sendable (Int64) -> Void

    init(trustedHost: String?, onSent: @escaping @Sendable (Int64) -> Void) {
        self.trustedHost = trustedHost
        self.onSent = onSent
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        answer(challenge)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        answer(challenge)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        onSent(totalBytesSent)
    }

    private func answer(_ challenge: URLAuthenticationChallenge) -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        guard let trustedHost, space.host.lowercased() == trustedHost,
              space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = space.serverTrust else { return (.performDefaultHandling, nil) }
        return (.useCredential, URLCredential(trust: trust))
    }
}
