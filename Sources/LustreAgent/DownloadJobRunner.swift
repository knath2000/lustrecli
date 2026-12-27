import Foundation
import LustreCore

/// Takes one queued job from its source page to a finished file.
///
/// The runner decides what to do; `JobStore` decides whether it still may. Every write goes
/// through the job's run, so pausing, cancelling or removing a job stops the work at its next step.
struct DownloadJobRunner: Sendable {
    typealias ProgressHandler = @Sendable (DownloadProgress) async -> Void

    /// The operations that move media. Tests replace them to avoid the network.
    struct Transfers: Sendable {
        /// Replaces the built-in direct download, which can resume.
        let direct: AgentService.ProgressDownloader?
        let hls: AgentService.HLSMaterializer
        let ytDlp: AgentService.YtDlpMaterializer
        let webDAVStream: AgentService.RemoteProgressDownloader
        let webDAVUpload: AgentService.StagedRemoteUploader
        let cloudStaging: AgentService.CloudStagingTransfer?
    }

    let jobs: JobStore
    let transfers: Transfers
    let extract: @Sendable (URL) async throws -> ExtractionResult
    let mediaProbe: AgentService.MediaProbe
    let cdnRegistry: ProviderCDNRegistry
    let webDAVProfiles: RemoteDestinationProfileStore
    let webDAVSecrets: RemoteDestinationSecretStore
    let googleDriveProfiles: GoogleDriveDestinationStore
    let googleDriveClient: GoogleDriveClient

    /// Runs a job until it completes, fails, goes back in the queue or is stopped. Does nothing
    /// when the job is not queued.
    func run(id: UUID, localFolder: @Sendable () async -> URL) async {
        guard let (run, job) = try? await jobs.begin(id: id) else { return }
        do {
            try await perform(job, run: run, localFolder: localFolder)
        } catch {
            await settle(run, after: error)
        }
    }

    // MARK: - Pipeline

    /// Media chosen for a job.
    private struct Selection {
        let resolution: ProviderResolution
        let quality: ResolvedQuality
    }

    /// How the selected media reaches the job's destination.
    private enum Route {
        case folder(URL)
        /// Lustre Cloud fetches the file first, for hosts this Mac cannot reach.
        case cloudStaging(token: String, transfer: AgentService.CloudStagingTransfer, folder: URL)
        /// Straight from the source to the server, without a local copy.
        case webDAVStream(WebDAVDestinationProfile, password: String)
        /// Prepared on this Mac, then uploaded.
        case upload(name: String, send: @Sendable (URL, @escaping ProgressHandler) async throws -> URL)
    }

    private func perform(_ job: DownloadJob, run: JobRun, localFolder: @Sendable () async -> URL) async throws {
        let extraction = try await extraction(for: job)
        if extraction.resolutionState == "verificationRequired" {
            try await update(run) { job in
                job.status = .verificationRequired
                job.log("Provider requires interactive browser verification.", level: .error)
            }
            return
        }
        let media = try await select(from: extraction, for: job)
        let label = media.quality.label
        let title = media.resolution.title
        let phase: TransferPhase = media.quality.mediaKind == .direct ? .downloading : .materializing
        let current = try await update(run) { job in
            job.title = title
            job.beginPhase(phase)
            job.log("Downloading \(label).")
        }

        let route = try await route(for: media, job: current, localFolder: localFolder)
        let output = try await transfer(media, along: route, run: run, stageID: current.cloudStageID)
        let isLocal = current.destination == "local" || current.destination.hasPrefix("/")
        try await update(run) { job in
            job.status = .completed
            job.progress = 1
            job.assistedResolution = nil
            job.cloudStageID = nil
            job.completionArtifact = JobCompletionArtifact(
                kind: isLocal ? "local" : "remote", path: isLocal ? output.path : nil,
                destination: job.destination, filename: output.lastPathComponent
            )
            job.phaseBytesPerSecond = nil
            job.phaseETASeconds = nil
            job.log("Completed: \(output.lastPathComponent)")
        }
    }

    private func route(for media: Selection, job: DownloadJob, localFolder: @Sendable () async -> URL) async throws -> Route {
        if let profileID = RemoteDestination.googleDriveProfileID(from: job.destination) {
            guard let profile = await googleDriveProfiles.profile(id: profileID) else { throw RemoteDestinationError.notFound }
            return .upload(name: profile.name) { [googleDriveClient] file, onProgress in
                try await googleDriveClient.upload(file: file, profile: profile, onProgress: onProgress)
            }
        }
        if let profileID = RemoteDestination.webDAVProfileID(from: job.destination) {
            guard let profile = await webDAVProfiles.profile(id: profileID) else { throw RemoteDestinationError.notFound }
            guard let password = try webDAVSecrets.password(for: profileID), !password.isEmpty else {
                throw RemoteDestinationError.missingCredentials
            }
            if media.quality.mediaKind == .direct { return .webDAVStream(profile, password: password) }
            return .upload(name: profile.name) { [transfers] file, onProgress in
                try await transfers.webDAVUpload(media.resolution, media.quality, file, profile, password, onProgress)
            }
        }
        let folder = job.destination == "local" ? await localFolder() : URL(fileURLWithPath: job.destination)
        if media.quality.mediaKind == .direct, let token = media.quality.cloudStagingToken, let transfer = transfers.cloudStaging {
            return .cloudStaging(token: token, transfer: transfer, folder: folder)
        }
        return .folder(folder)
    }

    private func transfer(_ media: Selection, along route: Route, run: JobRun, stageID: UUID?) async throws -> URL {
        let label = media.quality.label
        let throttle = ProgressThrottle()
        let onProgress: ProgressHandler = { progress in
            guard throttle.admits(progress) else { return }
            _ = try? await jobs.update(run) { $0.apply(progress) }
        }

        switch route {
        case .folder(let folder):
            if media.quality.mediaKind == .ytDlp { try await update(run) { $0.log("Materializing media.") } }
            return try await save(media, to: folder, resumable: run, onProgress: onProgress)

        case .cloudStaging(let token, let transfer, let folder):
            try await update(run) { job in
                job.beginPhase(.cloudStaging)
                job.log("Staging \(label) in Lustre Cloud.")
            }
            do {
                return try await transfer(stageID, token, folder, { stageID in
                    _ = try? await jobs.update(run) { $0.cloudStageID = stageID }
                }, onProgress)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try await update(run) { job in
                    job.cloudStageID = nil
                    job.beginPhase(.downloading)
                    job.log("Cloud staging unavailable; downloading locally.")
                }
                return try await save(media, to: folder, resumable: run, onProgress: onProgress)
            }

        case .webDAVStream(let profile, let password):
            try await update(run) { $0.log("Streaming \(label) to \(profile.name).") }
            return try await transfers.webDAVStream(media.resolution, media.quality, profile, password, onProgress)

        case .upload(let name, let send):
            try await update(run) { job in
                job.beginPhase(.materializing)
                job.log("Preparing \(label) for \(name).")
            }
            let staging = FileManager.default.temporaryDirectory.appending(path: "lustre-staging-\(UUID().uuidString)", directoryHint: .isDirectory)
            defer { try? FileManager.default.removeItem(at: staging) }
            let file = try await save(media, to: staging, resumable: nil, onProgress: onProgress)
            let size = try? file.fileSize()
            try await update(run) { job in
                job.beginPhase(.uploading, totalBytes: size)
                job.log("Uploading \(label) to \(name).")
            }
            return try await send(file, onProgress)
        }
    }

    /// Saves the media as a file in `folder`. With a run, an interrupted direct download can be
    /// continued by the job's next run.
    private func save(_ media: Selection, to folder: URL, resumable run: JobRun?, onProgress: @escaping ProgressHandler) async throws -> URL {
        switch media.quality.mediaKind {
        case .hls: return try await transfers.hls(media.resolution, media.quality, folder, onProgress)
        case .ytDlp: return try await transfers.ytDlp(media.resolution, media.quality, folder, onProgress)
        case .direct: break
        }
        if let direct = transfers.direct { return try await direct(media.resolution, media.quality, folder, onProgress) }
        var events = TransferEvents(onProgress: onProgress)
        if let run {
            events.onWorkerEvent = { message in _ = try? await jobs.update(run) { $0.log(message) } }
            events.onRangeProbe = { supportsRanges in
                await cdnRegistry.observeRangeSupport(url: media.quality.url, provider: media.resolution.provider, supportsRanges: supportsRanges)
            }
        }
        return try await DirectMediaTransfer.download(media.quality, title: media.resolution.title, to: folder, jobID: run?.jobID, events: events)
    }

    // MARK: - Job state

    /// Changes a job that must still be running, and stops the work when it is not.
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
                // The cancellation was meant for an earlier run; this one is still wanted.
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

    // MARK: - Choosing media

    private func extraction(for job: DownloadJob) async throws -> ExtractionResult {
        guard let assisted = job.assistedResolution else { return try await extract(job.sourcePageURL) }
        guard URLSafetyPolicy.isAllowed(assisted.mediaURL),
              assisted.headers.count <= 16,
              assisted.headers.allSatisfy({ $0.key.count <= 80 && $0.value.count <= 2_048 }),
              assisted.resolutionMethod.count <= 120
        else { throw AgentServiceError.invalidURL }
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
            provider: job.qualitySelector?.provider ?? .direct,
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

    private func select(from extraction: ExtractionResult, for job: DownloadJob) async throws -> Selection {
        guard let resolution = extraction.resolution, !resolution.qualities.isEmpty else { throw AgentServiceError.noProviderResolved }
        guard let quality = resolution.quality(matching: job.qualitySelector, preferredLabel: job.preferredQualityLabel) else {
            throw AgentServiceError.noSelectedQuality
        }
        var media = Selection(resolution: resolution, quality: quality)
        if Self.usesRotatingMirrors(resolution.provider) { media = try await firstReachable(media, for: job) }
        return Selection(resolution: media.resolution.titled(job.title ?? media.resolution.title), quality: media.quality)
    }

    private static func usesRotatingMirrors(_ provider: ProviderKind) -> Bool {
        provider == .hqPorner || provider == .myDaddy
    }

    /// These providers often return a dead mirror, and resolving the page again returns another
    /// one. Tries up to four, remembering which hosts work.
    private func firstReachable(_ initial: Selection, for job: DownloadJob) async throws -> Selection {
        var media = initial
        var attempted: Set<URL> = []
        for attempt in 1...4 {
            let provider = media.resolution.provider
            for other in media.resolution.qualities where other.url != media.quality.url {
                await cdnRegistry.observe(url: other.url, provider: provider, probeSucceeded: nil)
            }
            if attempted.insert(media.quality.url).inserted {
                let reachable = await mediaProbe(media.quality)
                await cdnRegistry.observe(url: media.quality.url, provider: provider, probeSucceeded: reachable)
                if reachable { return media }
            }
            guard attempt < 4 else { break }
            if let refreshed = try await extract(media.resolution.sourcePageURL).resolution,
               Self.usesRotatingMirrors(refreshed.provider),
               let quality = refreshed.quality(matching: job.qualitySelector, preferredLabel: job.preferredQualityLabel ?? media.quality.label) {
                media = Selection(resolution: refreshed, quality: quality)
            }
        }
        throw MediaTransferError.invalidResponse
    }
}
