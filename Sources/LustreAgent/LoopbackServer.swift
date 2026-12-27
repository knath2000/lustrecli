import Foundation
import LustreCore
import Network
import os

public final class LoopbackServer: @unchecked Sendable {
    private let listener: NWListener
    private let service: AgentService
    private let collections: CloudCollectionStore?
    private let token: String
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var selfRetain: LoopbackServer?

    public init(service: AgentService, token: String, collections: CloudCollectionStore? = nil, port: UInt16 = AgentPaths.loopbackPort) throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any)
        self.listener = try NWListener(using: parameters)
        self.service = service
        self.token = token
        self.collections = collections
    }

    public func start() async throws -> UInt16 {
        selfRetain = self
        do {
            return try await withCheckedThrowingContinuation { continuation in
                // The listener can report a failure long after it became ready, but a continuation
                // may only be resumed once.
                let pending = OSAllocatedUnfairLock<CheckedContinuation<UInt16, any Error>?>(initialState: continuation)
                @Sendable func finish(_ result: Result<UInt16, any Error>) {
                    let waiting = pending.withLock { waiting in
                        defer { waiting = nil }
                        return waiting
                    }
                    if let waiting {
                        waiting.resume(with: result)
                    } else if case .failure(let error) = result, !(error is CancellationError) {
                        fputs("Lustre Agent loopback listener stopped: \(error.localizedDescription)\n", stderr)
                    }
                }
                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready: finish(.success(self?.listener.port?.rawValue ?? 0))
                    case .failed(let error): finish(.failure(error))
                    case .cancelled: finish(.failure(CancellationError()))
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    self?.serve(connection)
                }
                listener.start(queue: .global(qos: .userInitiated))
            }
        } catch {
            selfRetain = nil
            throw error
        }
    }

    public func cancel() {
        listener.cancel()
        selfRetain = nil
    }

    private func serve(_ connection: NWConnection) {
        HTTPConnection(connection: connection) { [weak self] request in
            guard let self else { return .text(status: 503, "Agent unavailable.") }
            return await self.route(request)
        }.start()
    }

    private func route(_ request: HTTPRequest) async -> HTTPResponse {
        let components = URLComponents(string: request.path)
        let routePath = components?.path ?? request.path
        if request.method == "GET", routePath == "/" {
            return .html(WebPanel.index)
        }
        if request.method == "GET", routePath == "/health" {
            return json(status: 200, value: await service.health())
        }
        guard routePath.hasPrefix("/v1/") else { return .text(status: 404, "Not found.") }
        guard request.headers["authorization"] == "Bearer \(token)" else {
            return json(status: 401, value: ErrorResponse(error: "Authorization required."))
        }

        do {
            if request.method == "GET", routePath == "/v1/collections" {
                guard let collections else { return json(status: 503, value: ErrorResponse(error: "Cloud collections are unavailable.")) }
                return json(status: 200, value: try await collections.snapshot())
            }
            if request.method == "POST", routePath == "/v1/collections/watchlist" {
                guard let collections else { return json(status: 503, value: ErrorResponse(error: "Cloud collections are unavailable.")) }
                let input = try decoder.decode(CloudWatchlistItem.self, from: request.body)
                try await collections.saveWatchlist(input)
                return json(status: 200, value: try await collections.snapshot())
            }
            if request.method == "DELETE", routePath == "/v1/collections/watchlist" {
                guard let collections else { return json(status: 503, value: ErrorResponse(error: "Cloud collections are unavailable.")) }
                let input = try decoder.decode(CollectionSourceRequest.self, from: request.body)
                try await collections.removeWatchlist(sourceURL: input.sourcePageURL)
                return json(status: 200, value: try await collections.snapshot())
            }
            if request.method == "PATCH", routePath == "/v1/collections/library" {
                guard let collections else { return json(status: 503, value: ErrorResponse(error: "Cloud collections are unavailable.")) }
                let input = try decoder.decode(LibraryOrganizationRequest.self, from: request.body)
                try await collections.organizeLibrary(sourceURL: input.sourcePageURL, tags: input.tags, collection: input.collection, favorite: input.favorite)
                return json(status: 200, value: try await collections.snapshot())
            }
            if request.method == "DELETE", routePath == "/v1/collections/library" {
                guard let collections else { return json(status: 503, value: ErrorResponse(error: "Cloud collections are unavailable.")) }
                let input = try decoder.decode(CollectionSourceRequest.self, from: request.body)
                try await collections.removeLibrary(sourceURL: input.sourcePageURL)
                return json(status: 200, value: try await collections.snapshot())
            }
            if request.method == "GET", routePath == "/v1/snapshot" {
                let query = (components?.queryItems ?? []).reduce(into: [String: String]()) { values, item in
                    if let value = item.value { values[item.name] = value }
                }
                return json(
                    status: 200,
                    value: try await service.operationalSnapshot(
                        terminalLimit: query["terminalLimit"].flatMap(Int.init) ?? 25
                    )
                )
            }
            if request.method == "GET", routePath == "/v1/jobs" {
                let query = (components?.queryItems ?? []).reduce(into: [String: String]()) { values, item in
                    if let value = item.value { values[item.name] = value }
                }
                if query["scope"] == "active" {
                    return json(
                        status: 200,
                        value: try await service.operationalJobs(terminalLimit: query["terminalLimit"].flatMap(Int.init) ?? 25)
                    )
                }
                return json(status: 200, value: try await service.allJobs())
            }
            if request.method == "GET", routePath.hasPrefix("/v1/jobs/") {
                let idString = String(routePath.dropFirst("/v1/jobs/".count))
                if let id = UUID(uuidString: idString), let job = try await service.job(id: id) {
                    return json(status: 200, value: job)
                }
                return json(status: 404, value: ErrorResponse(error: "Job not found."))
            }
            if request.method == "GET", routePath == "/v1/job-history" {
                let query = (components?.queryItems ?? []).reduce(into: [String: String]()) { values, item in
                    if let value = item.value { values[item.name] = value }
                }
                return json(
                    status: 200,
                    value: try await service.completedJobHistory(
                        cursor: query["cursor"].flatMap(Int.init) ?? 0,
                        limit: query["limit"].flatMap(Int.init) ?? 50
                    )
                )
            }
            if request.method == "POST", routePath == "/v1/entitlement" {
                let input = try decoder.decode(EntitlementProjectionRequest.self, from: request.body)
                await service.setMaximumConcurrentDownloads(input.maximumConcurrentDownloads)
                return json(status: 200, value: ["status": "updated"])
            }
            if request.method == "GET", routePath == "/v1/auth/pornhub" {
                return json(status: 200, value: await service.pornHubAuthStatus())
            }
            if request.method == "POST", routePath == "/v1/auth/pornhub/login" {
                do { return json(status: 200, value: try await service.signInWithPornHub()) }
                catch let error as PornHubAuthError { return json(status: authStatusCode(error), value: ErrorResponse(error: error.errorDescription ?? "PornHub sign-in failed.")) }
            }
            if request.method == "DELETE", routePath == "/v1/auth/pornhub/login" {
                return json(status: 200, value: await service.cancelPornHubSignIn())
            }
            if request.method == "DELETE", routePath == "/v1/auth/pornhub" {
                do { return json(status: 200, value: try await service.signOutOfPornHub()) }
                catch let error as PornHubAuthError { return json(status: authStatusCode(error), value: ErrorResponse(error: error.errorDescription ?? "PornHub sign-out failed.")) }
            }
            if request.method == "GET", routePath == "/v1/feed/sites" {
                return json(status: 200, value: await service.feedSites())
            }
            if request.method == "POST", routePath == "/v1/feed/verify/allpornstream" {
                try await service.verifyAllPornStream()
                return json(status: 200, value: EmptyAgentResponse())
            }
            if request.method == "GET", routePath == "/v1/feed/items" {
                let query = (components?.queryItems ?? []).reduce(into: [String: String]()) { values, item in
                    if let value = item.value { values[item.name] = value }
                }
                guard let rawSite = query["site"], let site = FeedSiteID(rawValue: rawSite) else {
                    return json(status: 400, value: ErrorResponse(error: "A supported feed site is required."))
                }
                let page = query["page"].flatMap(Int.init) ?? 1
                return json(status: 200, value: try await service.feedPage(site: site, query: query["q"], page: page))
            }
            if request.method == "GET", routePath == "/v1/feed/assets" {
                let query = (components?.queryItems ?? []).reduce(into: [String: String]()) { values, item in
                    if let value = item.value { values[item.name] = value }
                }
                guard let rawURL = query["url"], let url = URL(string: rawURL),
                      let rawKind = query["kind"], let kind = FeedAssetKind(rawValue: rawKind) else {
                    return json(status: 400, value: ErrorResponse(error: "An allowed feed asset URL and kind are required."))
                }
                let asset = try await service.feedAsset(url: url, kind: kind)
                return HTTPResponse(status: 200, headers: ["Content-Type": asset.contentType, "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"], body: asset.data)
            }
            if request.method == "GET", request.path == "/v1/destinations" {
                return json(status: 200, value: await service.allRemoteDestinations())
            }
            if request.method == "GET", routePath == "/v1/destinations/google-drive" {
                return json(status: 200, value: await service.allGoogleDriveDestinations())
            }
            if request.method == "POST", routePath == "/v1/destinations/google-drive/connect" {
                let input = try decoder.decode(GoogleDriveConnectRequest.self, from: request.body)
                return json(status: 201, value: try await service.connectGoogleDrive(remoteName: input.remoteName))
            }
            if request.method == "POST", routePath.hasPrefix("/v1/destinations/google-drive/"), routePath.hasSuffix("/select") {
                let segments = routePath.split(separator: "/")
                guard segments.count == 5, let id = UUID(uuidString: String(segments[3])) else {
                    return json(status: 400, value: ErrorResponse(error: "Invalid Google Drive destination id."))
                }
                let input = try decoder.decode(GoogleDrivePathRequest.self, from: request.body)
                return json(status: 200, value: try await service.selectGoogleDriveFolder(profileID: id, path: input.path))
            }
            if request.method == "POST", request.path == "/v1/destinations/webdav" {
                let input = try decoder.decode(WebDAVDestinationRequest.self, from: request.body)
                return json(status: 201, value: try await service.saveWebDAVDestination(input))
            }
            if request.method == "POST", request.path.hasPrefix("/v1/destinations/"), request.path.hasSuffix("/test") {
                let segments = request.path.split(separator: "/")
                guard segments.count == 4, let id = UUID(uuidString: String(segments[2])) else {
                    return json(status: 400, value: ErrorResponse(error: "Invalid destination id."))
                }
                return json(status: 200, value: try await service.testRemoteDestination(id: id))
            }
            if request.method == "DELETE", request.path.hasPrefix("/v1/destinations/") {
                let segments = request.path.split(separator: "/")
                guard segments.count == 3, let id = UUID(uuidString: String(segments[2])) else {
                    return json(status: 400, value: ErrorResponse(error: "Invalid destination id."))
                }
                try await service.removeRemoteDestination(id: id)
                return json(status: 200, value: ["status": "removed"])
            }
            if request.method == "POST", request.path == "/v1/extract" {
                let input = try decoder.decode(ExtractRequest.self, from: request.body)
                return json(status: 200, value: try await service.extract(url: input.url))
            }
            if request.method == "POST", request.path == "/v1/jobs" {
                let input = try decoder.decode(CreateJobRequest.self, from: request.body)
                return json(status: 201, value: try await service.createJob(input))
            }
            if request.method == "POST", request.path == "/v1/jobs/order" {
                let input = try decoder.decode(JobOrderRequest.self, from: request.body)
                return json(status: 200, value: try await service.reorderQueuedJobs(input.ids))
            }
            if request.method == "DELETE", routePath.hasPrefix("/v1/jobs/") {
                let segments = routePath.split(separator: "/")
                guard segments.count == 3, let id = UUID(uuidString: String(segments[2])) else {
                    return json(status: 400, value: ErrorResponse(error: "Invalid job id."))
                }
                try await service.removeJob(id: id)
                return json(status: 200, value: EmptyAgentResponse())
            }
            if request.method == "POST", request.path == "/v1/folders/select" {
                return json(status: 200, value: FolderSelection(path: try await service.selectDownloadFolder()))
            }
            if request.method == "POST", request.path.hasPrefix("/v1/jobs/"), request.path.hasSuffix("/action") {
                let segments = request.path.split(separator: "/")
                guard segments.count == 4, let id = UUID(uuidString: String(segments[2])) else {
                    return json(status: 400, value: ErrorResponse(error: "Invalid job id."))
                }
                let input = try decoder.decode(ActionRequest.self, from: request.body)
                return json(status: 200, value: try await service.apply(input.action, to: id))
            }
            return .text(status: 404, "Not found.")
        } catch JobStoreError.jobNotFound(let id) {
            return json(status: 404, value: ErrorResponse(error: JobStoreError.jobNotFound(id).localizedDescription))
        } catch {
            return json(status: 400, value: ErrorResponse(error: error.localizedDescription))
        }
    }

    private struct CollectionSourceRequest: Decodable {
        let sourcePageURL: URL
    }

    private struct LibraryOrganizationRequest: Decodable {
        let sourcePageURL: URL
        let tags: [String]
        let collection: String?
        let favorite: Bool
    }

    private func json<T: Encodable>(status: Int, value: T) -> HTTPResponse {
        do {
            return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: try encoder.encode(value))
        } catch {
            return .text(status: 500, "Response encoding failed.")
        }
    }

    private func authStatusCode(_ error: PornHubAuthError) -> Int {
        switch error {
        case .signingIn: 409
        case .signedOut, .cancelled, .expired, .invalidCookieState: 400
        case .helperUnavailable, .helperFailed, .timeout, .storageUnavailable: 503
        }
    }
}

private struct GoogleDriveConnectRequest: Codable {
    let remoteName: String?
}

private struct GoogleDrivePathRequest: Codable {
    let path: String
}

private struct ExtractRequest: Decodable {
    let url: URL
}

private struct ActionRequest: Decodable {
    let action: JobAction
}

private struct JobOrderRequest: Decodable {
    let ids: [UUID]
}

private struct EntitlementProjectionRequest: Decodable {
    let maximumConcurrentDownloads: Int
}

private struct FolderSelection: Encodable {
    let path: String
}

struct HTTPRequest {
    static let maximumHeaderBytes = 64 * 1_024
    static let maximumBodyBytes = 8 * 1_024 * 1_024

    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    enum Parsed {
        case incomplete
        case complete(HTTPRequest)
        case rejected(status: Int, reason: String)
    }

    /// Reads one request from the bytes received so far. This runs before the caller is
    /// authenticated, so nothing in `buffer` can be trusted, including its declared length.
    static func parse(_ buffer: Data) -> Parsed {
        let tooLarge = Parsed.rejected(status: 413, reason: "Request too large.")
        let malformed = Parsed.rejected(status: 400, reason: "Malformed request.")
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else {
            return buffer.count > maximumHeaderBytes ? tooLarge : .incomplete
        }
        let header = buffer[..<headerEnd.lowerBound]
        guard header.count <= maximumHeaderBytes else { return tooLarge }
        guard let lines = String(data: header, encoding: .utf8)?.components(separatedBy: "\r\n") else { return malformed }
        let requestLine = lines[0].split(separator: " ")
        guard requestLine.count >= 2 else { return malformed }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let pair = line.split(separator: ":", maxSplits: 1)
            if pair.count == 2 { headers[pair[0].lowercased()] = pair[1].trimmingCharacters(in: .whitespaces) }
        }
        var length = 0
        if let declared = headers["content-length"] {
            guard !declared.isEmpty, declared.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else { return malformed }
            guard let value = Int(declared), value <= maximumBodyBytes else { return tooLarge }
            length = value
        }
        let body = buffer[headerEnd.upperBound...]
        guard body.count >= length else { return .incomplete }
        return .complete(HTTPRequest(method: String(requestLine[0]), path: String(requestLine[1]), headers: headers, body: Data(body.prefix(length))))
    }
}

private struct HTTPResponse {
    let status: Int
    let headers: [String: String]
    let body: Data

    static func text(status: Int, _ body: String) -> HTTPResponse {
        HTTPResponse(status: status, headers: ["Content-Type": "text/plain; charset=utf-8"], body: Data(body.utf8))
    }

    static func html(_ body: String) -> HTTPResponse {
        HTTPResponse(status: 200, headers: ["Content-Type": "text/html; charset=utf-8"], body: Data(body.utf8))
    }
}

private final class HTTPConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let handler: (HTTPRequest) async -> HTTPResponse
    private var buffer = Data()
    private var selfRetain: HTTPConnection?

    init(connection: NWConnection, handler: @escaping (HTTPRequest) async -> HTTPResponse) {
        self.connection = connection
        self.handler = handler
    }

    func start() {
        selfRetain = self
        connection.start(queue: .global(qos: .userInitiated))
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data { self.buffer.append(data) }
            switch HTTPRequest.parse(self.buffer) {
            case .complete(let request):
                Task {
                    self.send(await self.handler(request))
                }
            case .rejected(let status, let reason):
                self.send(.text(status: status, reason))
            case .incomplete where complete || error != nil:
                self.send(.text(status: 400, "Malformed request."))
            case .incomplete:
                self.receive()
            }
        }
    }

    private func send(_ response: HTTPResponse) {
        let reason = [200: "OK", 201: "Created", 400: "Bad Request", 401: "Unauthorized", 404: "Not Found", 409: "Conflict", 413: "Content Too Large", 500: "Internal Server Error", 503: "Service Unavailable"][response.status] ?? "OK"
        var header = "HTTP/1.1 \(response.status) \(reason)\r\nContent-Length: \(response.body.count)\r\nConnection: close\r\n"
        for (name, value) in response.headers { header += "\(name): \(value)\r\n" }
        header += "\r\n"
        connection.send(content: Data(header.utf8) + response.body, completion: .contentProcessed { [weak self, connection] _ in
            self?.selfRetain = nil
            connection.cancel()
        })
    }
}
