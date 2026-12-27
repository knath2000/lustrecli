import Foundation
import LustreCore

/// Saves a directly downloadable media file into a folder.
enum DirectMediaTransfer {
    /// Downloads the selected quality and returns its final location.
    ///
    /// With a `jobID`, an interrupted parallel download leaves its partial file behind and the next
    /// call for the same job continues it. Without one, nothing is kept after a failure.
    static func download(
        _ quality: ResolvedQuality,
        title: String?,
        to directory: URL,
        jobID: UUID? = nil,
        configuration: AgentConfiguration = .load(),
        events: TransferEvents = TransferEvents()
    ) async throws -> URL {
        let source = MediaSource(quality)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        func destination() -> URL {
            FilenamePolicy.uniqueLocalURL(directory: directory, title: title, mediaURL: quality.url)
        }

        guard configuration.downloadParallelRangeEnabled else {
            let partial = destination().appendingPathExtension("part")
            defer { try? FileManager.default.removeItem(at: partial) }
            try await source.download(to: partial, onProgress: events.onProgress)
            return try move(partial, to: destination())
        }

        let workingID = jobID ?? UUID()
        defer { if jobID == nil { PartialDownload.remove(for: workingID) } }
        let finished = try await ParallelRangeDownloader(
            source: source,
            directory: PartialDownload.directory(for: workingID),
            maxStreams: configuration.downloadMaxStreamsPerJob,
            resumeTTLHours: configuration.downloadResumeTTLHours,
            events: events
        ).download()
        // Named only now: another job may have taken the same name while this one was running.
        let saved = try move(finished, to: destination())
        PartialDownload.remove(for: workingID)
        return saved
    }

    private static func move(_ file: URL, to destination: URL) throws -> URL {
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: file, to: destination)
        return destination
    }
}
