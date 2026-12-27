import Foundation
import LustreCore
import Security

public struct LocalDownloadFolderStatus: Codable, Equatable, Sendable {
    public let mode: String
    public let folderName: String

    public init(mode: String, folderName: String) {
        self.mode = mode
        self.folderName = folderName
    }
}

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

private struct LocalDownloadFolderConfiguration: Codable {
    let path: String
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
    private let resolver: StaticProviderResolver
    private var downloadsDirectory: URL
    private let defaultDownloadsDirectory: URL
    private let localDownloadConfigurationURL: URL?
    private let automaticallyStartsDownloads: Bool
    private let progressDownloader: ProgressDownloader?
    private let remoteDownloader: RemoteProgressDownloader
    private let hlsMaterializer: HLSMaterializer
    private let pornHubResolver: PornHubResolver
    private let genericYtDlpResolver: GenericYtDlpResolver
    private let ytDlpMaterializer: YtDlpMaterializer
    private let stagedRemoteUploader: StagedRemoteUploader
    private let remoteDestinationTester: RemoteDestinationTester
    private let destinationProfiles: RemoteDestinationProfileStore
    private let destinationSecrets: RemoteDestinationSecretStore
    private let googleDriveProfiles: GoogleDriveDestinationStore
    private let googleDriveClient: GoogleDriveClient
    private let folderPicker: FolderPicker
    private let feed: FeedService
    private let feedAssetProxy: FeedAssetProxy
    private let pornHubAuth: PornHubAuthService
    private let allPornStreamCapture: AllPornStreamCaptureCoordinator?
    private let allPornStreamHTML: AllPornStreamHTML?
    private let directExtractor: DirectExtractor
    private let providerCDNRegistry: ProviderCDNRegistry
    private let mediaProbe: MediaProbe
    private let cloudExtractor: CloudExtractor?
    private let cloudStagingTransfer: CloudStagingTransfer?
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
        self.jobs = try JobStore(databaseURL: databaseURL)
        self.resolver = resolver
        self.defaultDownloadsDirectory = downloadsDirectory
        self.localDownloadConfigurationURL = downloadsDirectory.standardizedFileURL == AgentPaths.downloads.standardizedFileURL ? AgentPaths.localDownloadConfiguration : nil
        self.downloadsDirectory = Self.savedDownloadDirectory(at: self.localDownloadConfigurationURL) ?? downloadsDirectory
        self.automaticallyStartsDownloads = automaticallyStartsDownloads
        if let progressDownloader {
            self.progressDownloader = progressDownloader
        } else if let downloader {
            self.progressDownloader = { resolution, quality, directory, _ in
                try await downloader(resolution, quality, directory)
            }
        } else {
            self.progressDownloader = nil
        }
        self.destinationProfiles = try destinationProfiles ?? RemoteDestinationProfileStore(fileURL: AgentPaths.remoteDestinations)
        self.googleDriveProfiles = try googleDriveProfiles ?? GoogleDriveDestinationStore(fileURL: AgentPaths.googleDriveDestinations)
        self.googleDriveClient = GoogleDriveClient()
        self.destinationSecrets = destinationSecrets
        self.remoteDownloader = remoteDownloader ?? { resolution, quality, profile, password, onProgress in
            try await WebDAVClient(profile: profile, password: password).stream(
                MediaSource(quality), as: FilenamePolicy.remoteFilename(title: resolution.title, mediaURL: quality.url), onProgress: onProgress
            )
        }
        self.hlsMaterializer = hlsMaterializer ?? HLSDownload.materialize
        self.pornHubAuth = pornHubAuth
        self.allPornStreamCapture = allPornStreamCapture
        self.allPornStreamHTML = allPornStreamHTML
        self.providerCDNRegistry = providerCDNRegistry ?? ProviderCDNRegistry(fileURL: AgentPaths.providerCDNObservations)
        self.mediaProbe = mediaProbe ?? { quality in
            quality.mediaKind == .direct ? await MediaSource(quality).isReachable() : false
        }
        self.cloudExtractor = cloudExtractor
        self.cloudStagingTransfer = cloudStagingTransfer
        self.pornHubResolver = pornHubResolver ?? { source in
            let cookies = (try? await pornHubAuth.cookiesForYtDlp()) ?? []
            do { return try await PornHubYtDlp.resolve(source: source, cookies: cookies) }
            catch let error as PornHubYtDlpError {
                if !cookies.isEmpty { await pornHubAuth.recordYtDlpFailure(error) }
                throw error
            }
        }
        self.genericYtDlpResolver = genericYtDlpResolver ?? GenericYtDlp.resolve
        self.directExtractor = DirectExtractor(
            resolver: resolver,
            pornHubResolver: self.pornHubResolver,
            genericResolver: self.genericYtDlpResolver,
            allPornStreamHTML: allPornStreamHTML
        )
        self.ytDlpMaterializer = ytDlpMaterializer ?? { resolution, quality, directory, reportProgress in
            guard let selector = quality.formatSelector else { throw PornHubYtDlpError.invalidFormat }
            if resolution.provider != .pornHub {
                return try await GenericYtDlp.materialize(source: resolution.sourcePageURL, title: resolution.title, formatSelector: selector, directory: directory, onProgress: reportProgress)
            }
            let cookies = (try? await pornHubAuth.cookiesForYtDlp()) ?? []
            do { return try await PornHubYtDlp.materialize(source: resolution.sourcePageURL, title: resolution.title, formatSelector: selector, directory: directory, cookies: cookies, onProgress: reportProgress) }
            catch let error as PornHubYtDlpError {
                if !cookies.isEmpty { await pornHubAuth.recordYtDlpFailure(error) }
                throw error
            }
        }
        self.stagedRemoteUploader = stagedRemoteUploader ?? { _, _, file, profile, password, onProgress in
            try await WebDAVClient(profile: profile, password: password).upload(
                file, as: file.lastPathComponent, contentType: "video/mp4", onProgress: onProgress
            )
        }
        self.remoteDestinationTester = remoteDestinationTester ?? { profile, password in
            try await WebDAVClient(profile: profile, password: password).testWriteAccess()
            return RemoteDestinationTestResult(message: "WebDAV connection and write test succeeded.")
        }
        self.folderPicker = folderPicker ?? AgentService.chooseDownloadFolder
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
        let selectedPath = try await Task.detached(operation: picker).value
        let normalized = try await normalizedDestination(selectedPath)
        downloadsDirectory = URL(fileURLWithPath: normalized).standardizedFileURL
        try saveDownloadDirectory()
        return normalized
    }

    public func resetDownloadFolder() throws {
        downloadsDirectory = defaultDownloadsDirectory
        if let localDownloadConfigurationURL {
            try? FileManager.default.removeItem(at: localDownloadConfigurationURL)
        }
    }

    public func localDownloadFolderStatus() -> LocalDownloadFolderStatus {
        LocalDownloadFolderStatus(
            mode: downloadsDirectory.standardizedFileURL == defaultDownloadsDirectory.standardizedFileURL ? "default" : "custom",
            folderName: String(downloadsDirectory.lastPathComponent.prefix(128))
        )
    }

    private static func chooseDownloadFolder() throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "POSIX path of (choose folder with prompt \"Choose Lustre download folder\")"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let path = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else {
            throw AgentServiceError.folderSelectionCancelled
        }
        return path
    }

    private static func savedDownloadDirectory(at fileURL: URL?) -> URL? {
        guard let fileURL,
              let data = try? Data(contentsOf: fileURL),
              let configuration = try? JSONDecoder().decode(LocalDownloadFolderConfiguration.self, from: data)
        else { return nil }
        let directory = URL(fileURLWithPath: configuration.path).standardizedFileURL
        guard directory.path.hasPrefix("/"),
              (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        else { return nil }
        return directory
    }

    private func saveDownloadDirectory() throws {
        guard let localDownloadConfigurationURL else { return }
        try FileManager.default.createDirectory(at: localDownloadConfigurationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(LocalDownloadFolderConfiguration(path: downloadsDirectory.path))
        try data.write(to: localDownloadConfigurationURL, options: .atomic)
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
        guard let (run, job) = try? await jobs.begin(id: id) else { return }
        do {
            try await perform(job, run: run)
        } catch {
            await settle(run, after: error)
        }
    }

    /// Applies a change to a job that must still be running, and stops the work when it is not.
    @discardableResult
    private func update(_ run: JobRun, _ change: @Sendable (inout DownloadJob) -> Void) async throws -> DownloadJob {
        try Task.checkCancellation()
        guard let job = try await jobs.update(run, change) else { throw CancellationError() }
        return job
    }

    /// Records why a run stopped. Does nothing when a user action already ended the run.
    private func settle(_ run: JobRun, after error: any Error) async {
        let wasCancelled = Task.isCancelled
        _ = try? await jobs.update(run) { job in
            if wasCancelled {
                // The worker was stopped for an earlier run of this job; the current one still wants to run.
                job.status = .queued
                job.beginPhase(nil)
                job.log("Waiting for the resolver worker.")
            } else if job.assistedResolution != nil {
                // An app-provided media URL can expire between extraction and transfer. Give the
                // job one fresh resolution of its source page instead of failing outright.
                job.assistedResolution = nil
                job.cloudStageID = nil
                job.status = .queued
                job.beginPhase(nil)
                job.log("Assisted media expired or was rejected; re-resolving source page.")
            } else {
                job.status = .failed
                job.log("Download failed: \(error.localizedDescription)", level: .error)
            }
        }
    }

    private func perform(_ job: DownloadJob, run: JobRun) async throws {
            let extraction = try await extractionForJob(job)
            if extraction.resolutionState == "verificationRequired" {
                try await update(run) { job in
                    job.status = .verificationRequired
                    job.log("Provider requires interactive browser verification.", level: .error)
                }
                return
            }
            guard var resolution = extraction.resolution, !resolution.qualities.isEmpty else {
                throw AgentServiceError.noProviderResolved
            }
            guard var quality = selectedQuality(in: resolution, selector: job.qualitySelector, preferredLabel: job.preferredQualityLabel) else {
                throw AgentServiceError.noSelectedQuality
            }
            if resolution.provider == .hqPorner || resolution.provider == .myDaddy {
                let validated = try await validatedMyDaddyTransfer(
                    resolution: resolution,
                    quality: quality,
                    selector: job.qualitySelector,
                    preferredLabel: job.preferredQualityLabel
                )
                resolution = validated.resolution
                quality = validated.quality
            }
            let resolvedTitle = job.title ?? resolution.title
            resolution = ProviderResolution(
                sourcePageURL: resolution.sourcePageURL,
                provider: resolution.provider,
                title: resolvedTitle,
                thumbnailURL: resolution.thumbnailURL,
                qualities: resolution.qualities,
                trace: resolution.trace
            )
            let label = quality.label
            let initialPhase: TransferPhase = quality.mediaKind == .direct ? .downloading : .materializing
            let current = try await update(run) { job in
                job.title = resolvedTitle
                job.beginPhase(initialPhase)
                job.log("Downloading \(label).")
            }
            let throttle = ProgressThrottle()
            let reportProgress: @Sendable (DownloadProgress) async -> Void = { [jobs] progress in
                guard throttle.admits(progress) else { return }
                _ = try? await jobs.update(run) { $0.apply(progress) }
            }
            let output: URL
            if let profileID = RemoteDestination.googleDriveProfileID(from: current.destination) {
                guard let profile = await googleDriveProfiles.profile(id: profileID) else { throw RemoteDestinationError.notFound }
                try await update(run) { job in
                    job.beginPhase(.materializing)
                    job.log("Preparing \(label) for \(profile.name).")
                }
                let staging = FileManager.default.temporaryDirectory.appending(path: "lustre-gdrive-\(UUID().uuidString)", directoryHint: .isDirectory)
                defer { try? FileManager.default.removeItem(at: staging) }
                let media: URL
                switch quality.mediaKind {
                case .direct:
                    media = try await downloadDirect(resolution, quality, to: staging, onProgress: reportProgress)
                case .hls:
                    media = try await hlsMaterializer(resolution, quality, staging, reportProgress)
                case .ytDlp:
                    media = try await ytDlpMaterializer(resolution, quality, staging, reportProgress)
                }
                let size = (try? media.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                try await update(run) { job in
                    job.beginPhase(.uploading, totalBytes: size)
                    job.log("Uploading \(label) to \(profile.name).")
                }
                output = try await googleDriveClient.upload(file: media, profile: profile, onProgress: reportProgress)
            } else if quality.mediaKind != .direct, let profileID = RemoteDestination.webDAVProfileID(from: current.destination) {
                guard let profile = await destinationProfiles.profile(id: profileID) else { throw RemoteDestinationError.notFound }
                guard let password = try destinationSecrets.password(for: profileID), !password.isEmpty else {
                    throw RemoteDestinationError.missingCredentials
                }
                try await update(run) { job in
                    job.beginPhase(.materializing)
                    job.log("Materializing \(label) before upload to \(profile.name).")
                }
                let staging = FileManager.default.temporaryDirectory.appending(path: "lustre-materialized-\(UUID().uuidString)", directoryHint: .isDirectory)
                defer { try? FileManager.default.removeItem(at: staging) }
                let media = quality.mediaKind == .hls
                    ? try await hlsMaterializer(resolution, quality, staging, reportProgress)
                    : try await ytDlpMaterializer(resolution, quality, staging, reportProgress)
                let size = (try? media.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
                try await update(run) { job in
                    job.beginPhase(.uploading, totalBytes: size)
                    job.log("Uploading \(label) to \(profile.name).")
                }
                output = try await stagedRemoteUploader(resolution, quality, media, profile, password, reportProgress)
            } else if quality.mediaKind == .hls {
                output = try await hlsMaterializer(resolution, quality, try downloadDirectory(for: current.destination), reportProgress)
            } else if quality.mediaKind == .ytDlp {
                try await update(run) { job in
                    job.beginPhase(.materializing)
                    job.log("Materializing media.")
                }
                output = try await ytDlpMaterializer(resolution, quality, try downloadDirectory(for: current.destination), reportProgress)
            } else if let profileID = RemoteDestination.webDAVProfileID(from: current.destination) {
                guard let profile = await destinationProfiles.profile(id: profileID) else { throw RemoteDestinationError.notFound }
                guard let password = try destinationSecrets.password(for: profileID), !password.isEmpty else {
                    throw RemoteDestinationError.missingCredentials
                }
                try await update(run) { $0.log("Streaming \(label) to \(profile.name).") }
                output = try await remoteDownloader(resolution, quality, profile, password, reportProgress)
            } else if let stagingToken = quality.cloudStagingToken, let cloudStagingTransfer {
                try await update(run) { job in
                    job.beginPhase(.cloudStaging)
                    job.log("Staging \(label) in Lustre Cloud.")
                }
                let stageUpdate: @Sendable (UUID?) async -> Void = { [jobs] stageID in
                    _ = try? await jobs.update(run) { $0.cloudStageID = stageID }
                }
                do {
                    output = try await cloudStagingTransfer(current.cloudStageID, stagingToken, try downloadDirectory(for: current.destination), stageUpdate, reportProgress)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try await update(run) { job in
                        job.cloudStageID = nil
                        job.beginPhase(.downloading)
                        job.log("Cloud staging unavailable; downloading locally.")
                    }
                    output = try await downloadDirect(resolution, quality, to: try downloadDirectory(for: current.destination), run: run, onProgress: reportProgress)
                }
            } else {
                output = try await downloadDirect(resolution, quality, to: try downloadDirectory(for: current.destination), run: run, onProgress: reportProgress)
            }

            let artifact = completionArtifact(output: output, destination: current.destination)
            try await update(run) { job in
                job.status = .completed
                job.progress = 1
                job.assistedResolution = nil
                job.cloudStageID = nil
                job.completionArtifact = artifact
                job.phaseBytesPerSecond = nil
                job.phaseETASeconds = nil
                job.log("Completed: \(artifact.filename)")
            }
    }

    /// Downloads direct media into a folder. With a run, an interrupted download can be continued.
    private func downloadDirect(
        _ resolution: ProviderResolution,
        _ quality: ResolvedQuality,
        to directory: URL,
        run: JobRun? = nil,
        onProgress: @escaping @Sendable (DownloadProgress) async -> Void
    ) async throws -> URL {
        if let progressDownloader {
            return try await progressDownloader(resolution, quality, directory, onProgress)
        }
        var events = TransferEvents(onProgress: onProgress)
        if let run {
            events.onWorkerEvent = { [jobs] message in
                _ = try? await jobs.update(run) { $0.log(message) }
            }
            events.onRangeProbe = { [providerCDNRegistry] supportsRanges in
                await providerCDNRegistry.observeRangeSupport(url: quality.url, provider: resolution.provider, supportsRanges: supportsRanges)
            }
        }
        return try await DirectMediaTransfer.download(quality, title: resolution.title, to: directory, jobID: run?.jobID, events: events)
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

    private func extractionForJob(_ job: DownloadJob) async throws -> ExtractionResult {
        guard let assisted = job.assistedResolution else {
            return try await extract(url: job.sourcePageURL)
        }
        guard URLSafetyPolicy.isAllowed(assisted.mediaURL),
              assisted.headers.count <= 16,
              assisted.headers.allSatisfy({ $0.key.count <= 80 && $0.value.count <= 2_048 }),
              assisted.resolutionMethod.count <= 120
        else {
            throw AgentServiceError.invalidURL
        }
        let provider = job.qualitySelector?.provider ?? .direct
        let quality = ResolvedQuality(
            label: job.preferredQualityLabel ?? "Assisted video",
            url: assisted.mediaURL,
            headers: assisted.headers,
            resolutionMethod: assisted.resolutionMethod,
            mediaKind: assisted.mediaKind,
            formatSelector: job.qualitySelector?.formatSelector
        )
        let resolution = ProviderResolution(
            sourcePageURL: job.sourcePageURL,
            provider: provider,
            title: assisted.title ?? job.title,
            qualities: [quality],
            trace: ["Accepted loopback browser-assisted resolution."]
        )
        return ExtractionResult(
            sourcePageURL: job.sourcePageURL,
            isDirectMedia: assisted.mediaKind == .direct,
            resolutionState: "resolved",
            trace: resolution.trace,
            resolution: resolution
        )
    }

    private func selectedQuality(in resolution: ProviderResolution, selector: StableQualitySelector?, preferredLabel: String?) -> ResolvedQuality? {
        if let selector, selector.provider == resolution.provider {
            let candidates = resolution.qualities.filter { quality in
                quality.mediaKind == selector.mediaKind &&
                (selector.formatSelector == nil || quality.formatSelector == selector.formatSelector)
            }
            if let preferredLabel,
               let exact = candidates.first(where: {
                   $0.label.caseInsensitiveCompare(preferredLabel) == .orderedSame
               }) { return exact }
            if let first = candidates.first { return first }
        }
        guard let preferredLabel = preferredLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !preferredLabel.isEmpty else {
            return resolution.qualities.first
        }
        if let exact = resolution.qualities.first(where: {
            $0.label.caseInsensitiveCompare(preferredLabel) == .orderedSame
        }) {
            return exact
        }
        // The app's UI labels the top progressive quality simply "MP4"/"Video"/"stream".
        // Provider metadata names it "720p MP4" etc.; accept a token match so legacy queued
        // jobs and re-resolutions still select the best matching quality.
        let genericTokens: Set<String> = ["MP4", "M4V", "MOV", "WEBM", "MKV", "HLS", "VIDEO", "STREAM"]
        guard genericTokens.contains(preferredLabel.uppercased()) else { return nil }
        return resolution.qualities.first { quality in
            quality.label.uppercased().split(separator: " ").contains { $0 == Substring(preferredLabel.uppercased()) }
        }
    }

    private func validatedMyDaddyTransfer(
        resolution initialResolution: ProviderResolution,
        quality initialQuality: ResolvedQuality,
        selector: StableQualitySelector?,
        preferredLabel: String?
    ) async throws -> (resolution: ProviderResolution, quality: ResolvedQuality) {
        var resolution = initialResolution
        var quality = initialQuality
        var attemptedURLs = Set<URL>()

        for attempt in 0..<4 {
            for discovered in resolution.qualities where discovered.url != quality.url {
                await providerCDNRegistry.observe(url: discovered.url, provider: resolution.provider, probeSucceeded: nil)
            }
            if attemptedURLs.insert(quality.url).inserted {
                let succeeded = await mediaProbe(quality)
                await providerCDNRegistry.observe(url: quality.url, provider: resolution.provider, probeSucceeded: succeeded)
                if succeeded {
                    return (
                        ProviderResolution(
                            sourcePageURL: resolution.sourcePageURL,
                            provider: resolution.provider,
                            title: resolution.title,
                            thumbnailURL: resolution.thumbnailURL,
                            qualities: resolution.qualities,
                            trace: resolution.trace + ["Validated the selected MyDaddy media response before transfer."]
                        ),
                        quality
                    )
                }
            }
            guard attempt < 3 else { break }
            let refreshed = try await extract(url: resolution.sourcePageURL)
            guard let refreshedResolution = refreshed.resolution,
                  refreshedResolution.provider == .hqPorner || refreshedResolution.provider == .myDaddy,
                  let refreshedQuality = selectedQuality(
                      in: refreshedResolution,
                      selector: selector,
                      preferredLabel: preferredLabel ?? quality.label
                  ) else {
                continue
            }
            resolution = refreshedResolution
            quality = refreshedQuality
        }
        throw MediaTransferError.invalidResponse
    }

    private func completionArtifact(output: URL, destination: String) -> JobCompletionArtifact {
        if destination == "local" || destination.hasPrefix("/") {
            return JobCompletionArtifact(kind: "local", path: output.path, destination: destination, filename: output.lastPathComponent)
        }
        return JobCompletionArtifact(kind: "remote", path: nil, destination: destination, filename: output.lastPathComponent)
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

    private func downloadDirectory(for destination: String) throws -> URL {
        if destination == "local" { return downloadsDirectory }
        return URL(fileURLWithPath: destination)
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
