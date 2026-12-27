import Foundation
import LustreCore

public struct JobHistoryPage: Codable, Equatable, Sendable {
    public let jobs: [DownloadJob]
    public let nextCursor: Int?

    public init(jobs: [DownloadJob], nextCursor: Int?) {
        self.jobs = jobs
        self.nextCursor = nextCursor
    }
}

public struct AgentOperationalSnapshot: Codable, Equatable, Sendable {
    public let health: AgentHealth
    public let jobs: [DownloadJob]

    public init(health: AgentHealth, jobs: [DownloadJob]) {
        self.health = health
        self.jobs = jobs
    }
}

private extension JobStatus {
    var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled:
            true
        case .queued, .running, .paused, .verificationRequired:
            false
        }
    }
}

public actor AgentService {
    public typealias Downloader = @Sendable (ProviderResolution, ResolvedQuality, URL) async throws -> URL
    public typealias ProgressDownloader = @Sendable (ProviderResolution, ResolvedQuality, URL, @escaping @Sendable (DownloadProgress) async -> Void) async throws -> URL
    public typealias RemoteProgressDownloader = @Sendable (ProviderResolution, ResolvedQuality, WebDAVDestinationProfile, String, @escaping @Sendable (DownloadProgress) async -> Void) async throws -> URL
    public typealias HLSMaterializer = @Sendable (ProviderResolution, ResolvedQuality, URL, @escaping @Sendable (DownloadProgress) async -> Void) async throws -> URL
    public typealias PornHubResolver = @Sendable (URL) async throws -> ProviderResolution
    public typealias GenericYtDlpResolver = @Sendable (URL) async throws -> ProviderResolution
    public typealias YtDlpMaterializer = @Sendable (ProviderResolution, ResolvedQuality, URL, @escaping @Sendable (DownloadProgress) async -> Void) async throws -> URL
    public typealias StagedRemoteUploader = @Sendable (ProviderResolution, ResolvedQuality, URL, WebDAVDestinationProfile, String, @escaping @Sendable (DownloadProgress) async -> Void) async throws -> URL
    public typealias RemoteDestinationTester = @Sendable (WebDAVDestinationProfile, String) async throws -> RemoteDestinationTestResult
    public typealias FolderPicker = @Sendable () throws -> String
    public typealias AllPornStreamHTML = @Sendable (URL) async throws -> String
    public typealias MediaProbe = @Sendable (ResolvedQuality) async -> Bool
    public typealias CloudExtractor = @Sendable (URL) async throws -> ExtractionResult
    public typealias CloudStagingTransfer = @Sendable (UUID?, String, URL, @escaping @Sendable (UUID?) async -> Void, @escaping @Sendable (DownloadProgress) async -> Void) async throws -> URL

    private struct ActiveDownload {
        let token: UUID
        let task: Task<Void, Never>
    }

    private let jobs: JobStore
    private let runner: DownloadJobRunner
    private var downloadFolder: LocalDownloadFolder
    private let automaticallyStartsDownloads: Bool
    private let remoteDestinationTester: RemoteDestinationTester
    private let destinationProfiles: RemoteDestinationProfileStore
    private let destinationSecrets: RemoteDestinationSecretStore
    private let googleDriveProfiles: GoogleDriveDestinationStore
    private let googleDriveClient: GoogleDriveClient
    private let folderPicker: FolderPicker
    private let extractor: @Sendable (URL) async throws -> ExtractionResult
    private let feed: FeedService
    private let feedAssetProxy: FeedAssetProxy
    private let pornHubAuth: PornHubAuthService
    private let allPornStreamCapture: AllPornStreamCaptureCoordinator?
    private var maximumConcurrentDownloads: Int
    private var activeDownloadTasks: [UUID: ActiveDownload] = [:]

    public init(
        databaseURL: URL = AgentPaths.database,
        resolver: StaticProviderResolver = StaticProviderResolver(),
        downloadsDirectory: URL = AgentPaths.downloads,
        automaticallyStartsDownloads: Bool = true,
        downloader: Downloader? = nil,
        progressDownloader: ProgressDownloader? = nil,
        folderPicker: FolderPicker? = nil,
        destinationProfiles: RemoteDestinationProfileStore? = nil,
        googleDriveProfiles: GoogleDriveDestinationStore? = nil,
        destinationSecrets: RemoteDestinationSecretStore = KeychainRemoteDestinationSecretStore(),
        remoteDownloader: RemoteProgressDownloader? = nil,
        hlsMaterializer: HLSMaterializer? = nil,
        pornHubResolver: PornHubResolver? = nil,
        genericYtDlpResolver: GenericYtDlpResolver? = nil,
        ytDlpMaterializer: YtDlpMaterializer? = nil,
        stagedRemoteUploader: StagedRemoteUploader? = nil,
        remoteDestinationTester: RemoteDestinationTester? = nil,
        feed: FeedService? = nil,
        feedAssetProxy: FeedAssetProxy = FeedAssetProxy(),
        pornHubAuth: PornHubAuthService = PornHubAuthService(),
        allPornStreamCapture: AllPornStreamCaptureCoordinator? = nil,
        allPornStreamHTML: AllPornStreamHTML? = nil,
        providerCDNRegistry: ProviderCDNRegistry? = nil,
        mediaProbe: MediaProbe? = nil,
        cloudExtractor: CloudExtractor? = nil,
        cloudStagingTransfer: CloudStagingTransfer? = nil,
        maximumConcurrentDownloads: Int = 1
    ) throws {
        let jobs = try JobStore(databaseURL: databaseURL)
        let destinationProfiles = try destinationProfiles ?? RemoteDestinationProfileStore(fileURL: AgentPaths.remoteDestinations)
        let googleDriveProfiles = try googleDriveProfiles ?? GoogleDriveDestinationStore(fileURL: AgentPaths.googleDriveDestinations)
        let googleDriveClient = GoogleDriveClient()

        /// Runs yt-dlp for PornHub with the signed-in session, reporting failures that end it.
        @Sendable func withPornHubCookies<T>(_ body: ([PornHubCookieRecord]) async throws -> T) async throws -> T {
            let cookies = (try? await pornHubAuth.cookiesForYtDlp()) ?? []
            do {
                return try await body(cookies)
            } catch let error as PornHubYtDlpError {
                if !cookies.isEmpty { await pornHubAuth.recordYtDlpFailure(error) }
                throw error
            }
        }

        let directExtractor = DirectExtractor(
            resolver: resolver,
            pornHubResolver: pornHubResolver ?? { source in
                try await withPornHubCookies { try await PornHubYtDlp.resolve(source: source, cookies: $0) }
            },
            genericResolver: genericYtDlpResolver ?? GenericYtDlp.resolve,
            allPornStreamHTML: allPornStreamHTML
        )
        let extractor: @Sendable (URL) async throws -> ExtractionResult = { url in
            if let cloudExtractor {
                do {
                    return try await cloudExtractor(url)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    fputs("Lustre extraction fallback: cloud unavailable; using local Agent.\n", stderr)
                }
            }
            return try await directExtractor.extract(url: url)
        }

        let direct: ProgressDownloader? = if let progressDownloader {
            progressDownloader
        } else if let downloader {
            { resolution, quality, directory, _ in try await downloader(resolution, quality, directory) }
        } else {
            nil
        }
        let ytDlp: YtDlpMaterializer = ytDlpMaterializer ?? { resolution, quality, directory, onProgress in
            guard let selector = quality.formatSelector else { throw PornHubYtDlpError.invalidFormat }
            guard resolution.provider == .pornHub else {
                return try await GenericYtDlp.materialize(source: resolution.sourcePageURL, title: resolution.title, formatSelector: selector, directory: directory, onProgress: onProgress)
            }
            return try await withPornHubCookies { cookies in
                try await PornHubYtDlp.materialize(source: resolution.sourcePageURL, title: resolution.title, formatSelector: selector, directory: directory, cookies: cookies, onProgress: onProgress)
            }
        }
        let webDAVStream: RemoteProgressDownloader = remoteDownloader ?? { resolution, quality, profile, password, onProgress in
            let filename = FilenamePolicy.remoteFilename(title: resolution.title, mediaURL: quality.url)
            return try await WebDAVClient(profile: profile, password: password).stream(MediaSource(quality), as: filename, onProgress: onProgress)
        }
        let webDAVUpload: StagedRemoteUploader = stagedRemoteUploader ?? { _, _, file, profile, password, onProgress in
            try await WebDAVClient(profile: profile, password: password)
                .upload(file, as: file.lastPathComponent, contentType: "video/mp4", onProgress: onProgress)
        }
        let transfers = DownloadJobRunner.Transfers(
            direct: direct,
            hls: hlsMaterializer ?? HLSDownload.materialize,
            ytDlp: ytDlp,
            webDAVStream: webDAVStream,
            webDAVUpload: webDAVUpload,
            cloudStaging: cloudStagingTransfer
        )

        self.jobs = jobs
        self.destinationProfiles = destinationProfiles
        self.destinationSecrets = destinationSecrets
        self.googleDriveProfiles = googleDriveProfiles
        self.googleDriveClient = googleDriveClient
        self.extractor = extractor
        self.pornHubAuth = pornHubAuth
        self.allPornStreamCapture = allPornStreamCapture
        self.downloadFolder = LocalDownloadFolder(defaultURL: downloadsDirectory)
        self.automaticallyStartsDownloads = automaticallyStartsDownloads
        self.folderPicker = folderPicker ?? LocalDownloadFolder.promptUser
        self.runner = DownloadJobRunner(
            jobs: jobs,
            transfers: transfers,
            extract: extractor,
            mediaProbe: mediaProbe ?? { quality in
                quality.mediaKind == .direct ? await MediaSource(quality).isReachable() : false
            },
            cdnRegistry: providerCDNRegistry ?? ProviderCDNRegistry(fileURL: AgentPaths.providerCDNObservations),
            webDAVProfiles: destinationProfiles,
            webDAVSecrets: destinationSecrets,
            googleDriveProfiles: googleDriveProfiles,
            googleDriveClient: googleDriveClient
        )
        self.remoteDestinationTester = remoteDestinationTester ?? { profile, password in
            try await WebDAVClient(profile: profile, password: password).testWriteAccess()
            return RemoteDestinationTestResult(message: "WebDAV connection and write test succeeded.")
        }
        self.feed = feed ?? FeedService(
            fetch: PornHubFeedRequest.fetch,
            pornHubCookieHeader: { url in try await pornHubAuth.cookieHeader(for: url) },
            pornHubHomepageSession: { url in
                do {
                    guard let cookieHeader = try await pornHubAuth.regularHomepageCookieHeader(for: url) else { return .anonymous }
                    return .authenticated(cookieHeader: cookieHeader)
                } catch {
                    throw FeedError.authenticationUnavailable
                }
            }
        )
        self.feedAssetProxy = feedAssetProxy
        self.maximumConcurrentDownloads = max(1, maximumConcurrentDownloads)
        Task { [weak self] in
            await self?.recoverDurableJobs()
        }
    }

    public func health() async -> AgentHealth {
        let storedJobs = try? await jobs.allJobs()
        return AgentHealth(
            status: storedJobs == nil ? "degraded" : "ok",
            runtimeVersion: ProcessInfo.processInfo.environment["LUSTRE_RUNTIME_VERSION"] ?? "development",
            databaseReady: storedJobs != nil,
            activeJobs: storedJobs?.filter { $0.status == .running }.count ?? 0
        )
    }

    public func setMaximumConcurrentDownloads(_ limit: Int) async {
        maximumConcurrentDownloads = min(max(limit, 1), 8)
        await scheduleQueuedDownloads()
    }

    public func allJobs() async throws -> [DownloadJob] {
        try await jobs.allJobs()
    }

    public func operationalJobs(terminalLimit: Int = 25) async throws -> [DownloadJob] {
        Self.operationalJobs(from: try await jobs.allJobs(), terminalLimit: terminalLimit)
    }

    public func operationalSnapshot(terminalLimit: Int = 25) async throws -> AgentOperationalSnapshot {
        let allJobs = try await jobs.allJobs()
        return AgentOperationalSnapshot(
            health: AgentHealth(
                status: "ok",
                runtimeVersion: ProcessInfo.processInfo.environment["LUSTRE_RUNTIME_VERSION"] ?? "development",
                databaseReady: true,
                activeJobs: allJobs.filter { $0.status == .running }.count
            ),
            jobs: Self.operationalJobs(from: allJobs, terminalLimit: terminalLimit)
        )
    }

    private static func operationalJobs(from allJobs: [DownloadJob], terminalLimit: Int) -> [DownloadJob] {
        let unfinished = allJobs.filter { !$0.status.isTerminal }
        let recentTerminal = allJobs.filter(\.status.isTerminal).prefix(min(max(terminalLimit, 0), 100))
        return (unfinished + recentTerminal).sorted { $0.updatedAt > $1.updatedAt }
    }

    public func completedJobHistory(cursor: Int = 0, limit: Int = 50) async throws -> JobHistoryPage {
        let offset = max(cursor, 0)
        let pageLimit = min(max(limit, 1), 100)
        let completed = try await jobs.allJobs().filter { $0.status == .completed }
        guard offset < completed.count else {
            return JobHistoryPage(jobs: [], nextCursor: nil)
        }
        let end = min(offset + pageLimit, completed.count)
        return JobHistoryPage(
            jobs: Array(completed[offset..<end]),
            nextCursor: end < completed.count ? end : nil
        )
    }

    public func reorderQueuedJobs(_ ids: [UUID]) async throws -> [DownloadJob] {
        try await jobs.reorderQueue(ids)
        return try await jobs.allJobs()
    }

    public func feedSites() async -> [FeedSite] {
        let sites = feed.sites()
        return await pornHubAuth.status().state == .signedIn ? sites + FeedSite.authenticatedPornHub : sites
    }

    public func feedPage(site: FeedSiteID, query: String? = nil, page: Int) async throws -> FeedPage {
        let result: FeedPage
        if site == .allPornStream {
            guard let allPornStreamCapture else { throw BrowserCaptureError.browserExtensionRequired }
            let feedQuery = try FeedQuery(site: site, text: query, page: page)
            guard var components = URLComponents(url: FeedSite.allPornStream.homeURL, resolvingAgainstBaseURL: false) else { throw FeedError.invalidPage }
            var items: [URLQueryItem] = []
            if let text = feedQuery.text { items.append(URLQueryItem(name: "s", value: text)) }
            if page > 1 { items.append(URLQueryItem(name: "page", value: String(page))) }
            components.queryItems = items.isEmpty ? nil : items
            guard let url = components.url else { throw FeedError.invalidPage }
            result = try await allPornStreamCapture.capture(url: url, page: page)
        } else {
            result = try await feed.page(FeedQuery(site: site, text: query, page: page))
        }
        return DownloadedFeedHistory(jobs: try await jobs.allJobs()).decorate(result)
    }

    public func verifyAllPornStream() async throws {
        _ = try await feedPage(site: .allPornStream, page: 1)
    }

    public func feedAsset(url: URL, kind: FeedAssetKind) async throws -> FeedAssetResponse {
        try await feedAssetProxy.load(url: url, kind: kind)
    }

    public func pornHubAuthStatus() async -> PornHubAuthStatus { await pornHubAuth.status() }
    public func signInWithPornHub() async throws -> PornHubAuthStatus { try await pornHubAuth.login() }
    public func cancelPornHubSignIn() async -> PornHubAuthStatus { await pornHubAuth.cancelLogin() }
    public func signOutOfPornHub() async throws -> PornHubAuthStatus {
        try await pornHubAuth.logout()
    }

    public func allRemoteDestinations() async -> [WebDAVDestinationProfile] {
        await destinationProfiles.all()
    }

    public func saveWebDAVDestination(_ request: WebDAVDestinationRequest) async throws -> WebDAVDestinationProfile {
        let profile = try await destinationProfiles.save(request)
        do {
            try destinationSecrets.save(password: request.password, for: profile.id)
            return profile
        } catch {
            try? await destinationProfiles.remove(id: profile.id)
            throw error
        }
    }

    public func removeRemoteDestination(id: UUID) async throws {
        try await destinationProfiles.remove(id: id)
        try destinationSecrets.remove(profileID: id)
    }

    public func testRemoteDestination(id: UUID) async throws -> RemoteDestinationTestResult {
        guard let profile = await destinationProfiles.profile(id: id) else { throw RemoteDestinationError.notFound }
        guard let password = try destinationSecrets.password(for: id), !password.isEmpty else {
            throw RemoteDestinationError.missingCredentials
        }
        return try await remoteDestinationTester(profile, password)
    }

    public func allGoogleDriveDestinations() async -> [GoogleDriveDestinationProfile] {
        await googleDriveProfiles.all()
    }

    public func connectGoogleDrive(remoteName: String? = nil) async throws -> GoogleDriveDestinationProfile {
        let remotes = try await googleDriveClient.configuredDriveRemotes()
        let selected = remoteName.flatMap { requested in
            remotes.first { $0.caseInsensitiveCompare(requested) == .orderedSame }
        } ?? remotes.first(where: { $0.caseInsensitiveCompare("gdrive") == .orderedSame }) ?? remotes.first
        guard let selected else { throw GoogleDriveClientError.remoteUnavailable }
        return try await googleDriveProfiles.save(remoteName: selected, remotePath: "/")
    }

    public func googleDriveFolders(profileID: UUID, path: String) async throws -> [GoogleDriveFolder] {
        guard let profile = await googleDriveProfiles.profile(id: profileID) else { throw RemoteDestinationError.notFound }
        return try await googleDriveClient.folders(remoteName: profile.remoteName, path: path)
    }

    public func createGoogleDriveFolder(profileID: UUID, path: String) async throws {
        guard let profile = await googleDriveProfiles.profile(id: profileID) else { throw RemoteDestinationError.notFound }
        try await googleDriveClient.createFolder(remoteName: profile.remoteName, path: path)
    }

    public func selectGoogleDriveFolder(profileID: UUID, path: String) async throws -> GoogleDriveDestinationProfile {
        guard let profile = await googleDriveProfiles.profile(id: profileID) else { throw RemoteDestinationError.notFound }
        _ = try await googleDriveClient.folders(remoteName: profile.remoteName, path: path)
        return try await googleDriveProfiles.save(name: profile.name, remoteName: profile.remoteName, remotePath: path, id: profile.id)
    }

    public func testGoogleDriveDestination(id: UUID) async throws -> RemoteDestinationTestResult {
        guard let profile = await googleDriveProfiles.profile(id: id) else { throw RemoteDestinationError.notFound }
        return try await googleDriveClient.test(profile: profile)
    }

    public func removeGoogleDriveDestination(id: UUID) async throws {
        try await googleDriveProfiles.remove(id: id)
    }

    public func extract(url: URL) async throws -> ExtractionResult {
        try await extractor(url)
    }

    public func createJob(_ request: CreateJobRequest) async throws -> DownloadJob {
        guard URLSafetyPolicy.isAllowed(request.sourcePageURL) else {
            throw AgentServiceError.invalidURL
        }
        let destination = try await normalizedDestination(request.destination)
        let preferredQualityLabel = request.preferredQualityLabel?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = request.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundedTitle = title.flatMap { $0.isEmpty ? nil : String($0.prefix(512)) }
        var job = DownloadJob(
            id: request.id ?? UUID(),
            sourcePageURL: request.sourcePageURL,
            title: boundedTitle,
            preferredQualityLabel: preferredQualityLabel?.isEmpty == false ? preferredQualityLabel : nil,
            qualitySelector: request.qualitySelector,
            assistedResolution: request.assistedResolution,
            destination: destination
        )
        let queueMessage = if RemoteDestination.googleDriveProfileID(from: destination) != nil {
            "Queued for Google Drive upload."
        } else if RemoteDestination.webDAVProfileID(from: destination) != nil {
            "Queued for remote WebDAV download."
        } else {
            "Queued for local download."
        }
        job.log(queueMessage)
        let created = try await jobs.create(job)
        if automaticallyStartsDownloads { await enqueueDownload(created.id) }
        return created
    }

    public func job(id: UUID) async throws -> DownloadJob? {
        try await jobs.job(id: id)
    }

    func normalizedCloudDestination(_ destination: String?) async throws -> String {
        try await normalizedDestination(destination)
    }

    public func selectDownloadFolder() async throws -> String {
        let picker = folderPicker
        // The picker blocks until the user answers, so it needs a thread outside the shared pool.
        let selected = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try picker() }) }
        }
        let normalized = try await normalizedDestination(selected)
        try downloadFolder.select(normalized)
        return normalized
    }

    public func resetDownloadFolder() throws {
        downloadFolder.reset()
    }

    public func localDownloadFolderStatus() -> LocalDownloadFolderStatus {
        downloadFolder.status
    }

    public func apply(_ action: JobAction, to id: UUID) async throws -> DownloadJob {
        let job = try await jobs.apply(action, to: id)
        switch action {
        case .pause, .cancel:
            activeDownloadTasks[id]?.task.cancel()
        case .resume, .retry:
            await enqueueDownload(id)
        case .forceStart:
            startDownload(id)
        }
        return job
    }

    public func removeJob(id: UUID) async throws {
        try await jobs.delete(id: id)
        activeDownloadTasks.removeValue(forKey: id)?.task.cancel()
        PartialDownload.remove(for: id)
        await scheduleQueuedDownloads()
    }

    /// Runs one queued job to its next resting state. Does nothing when the job is not queued.
    public func processQueuedJob(id: UUID) async {
        await runner.run(id: id) { await self.downloadFolder.url }
    }

    private func enqueueDownload(_ id: UUID) async {
        if let activeTask = activeDownloadTasks[id] {
            if activeTask.task.isCancelled { startDownload(id) }
            return
        }
        guard activeDownloadTasks.count < maximumConcurrentDownloads else { return }
        startDownload(id)
    }

    private func startDownload(_ id: UUID) {
        if let activeTask = activeDownloadTasks[id], !activeTask.task.isCancelled { return }
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.processQueuedJob(id: id)
            await self.finishDownload(id: id, token: token)
        }
        activeDownloadTasks[id] = ActiveDownload(token: token, task: task)
    }

    private func finishDownload(id: UUID, token: UUID) async {
        guard activeDownloadTasks[id]?.token == token else { return }
        activeDownloadTasks[id] = nil
        await scheduleQueuedDownloads()
    }

    private func scheduleQueuedDownloads() async {
        guard automaticallyStartsDownloads,
              activeDownloadTasks.count < maximumConcurrentDownloads,
              let queued = try? await jobs.queuedJobs() else { return }
        for job in queued where activeDownloadTasks[job.id] == nil && activeDownloadTasks.count < maximumConcurrentDownloads {
            startDownload(job.id)
        }
    }

    private func recoverDurableJobs() async {
        // Jobs are durable: when recovery fails, the next agent start tries again.
        try? await jobs.requeueInterrupted()
        await scheduleQueuedDownloads()
    }

    private func normalizedDestination(_ value: String?) async throws -> String {
        guard let value, value != "local" else { return "local" }
        if let profileID = RemoteDestination.webDAVProfileID(from: value) {
            guard await destinationProfiles.profile(id: profileID) != nil else { throw RemoteDestinationError.notFound }
            return RemoteDestination.webDAV(profileID)
        }
        if let profileID = RemoteDestination.googleDriveProfileID(from: value) {
            guard await googleDriveProfiles.profile(id: profileID) != nil else { throw RemoteDestinationError.notFound }
            return RemoteDestination.googleDrive(profileID)
        }
        guard value.hasPrefix("/") else { throw AgentServiceError.unsupportedDestination }
        let directory = URL(fileURLWithPath: value).standardizedFileURL
        guard (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw AgentServiceError.invalidDestination
        }
        return directory.path
    }
}

enum AgentServiceError: Error, LocalizedError {
    case invalidURL
    case unsupportedDestination
    case invalidDestination
    case folderSelectionCancelled
    case noProviderResolved
    case noSelectedQuality

    var errorDescription: String? {
        switch self {
        case .invalidURL: "Only absolute HTTP(S) URLs can be processed."
        case .unsupportedDestination: "Download destinations must be absolute local folder paths."
        case .invalidDestination: "The selected download destination is not an accessible folder."
        case .folderSelectionCancelled: "Folder selection was cancelled."
        case .noProviderResolved: "No provider resolved usable media from the source page."
        case .noSelectedQuality: "The requested quality was not available after resolving the source page."
        }
    }
}
