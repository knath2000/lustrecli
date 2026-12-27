import Foundation
import LustreCore

/// What a server says identifies one exact version of a file.
struct MediaValidators: Equatable, Sendable {
    let etag: String?
    let lastModified: String?

    init(_ response: HTTPURLResponse) {
        etag = response.value(forHTTPHeaderField: "ETag")
        lastModified = response.value(forHTTPHeaderField: "Last-Modified")
    }

    /// The `If-Range` value that makes the server send the whole file instead of a range of a
    /// different version. Weak tags (`W/"…"`) are not allowed there.
    var ifRange: String? {
        strongETag ?? lastModified
    }

    /// Whether bytes saved under `state` belong to this version of the file.
    func match(_ state: DownloadResumeState) -> Bool {
        guard state.etag == etag, state.lastModified == lastModified else { return false }
        return ifRange != nil
    }

    private var strongETag: String? {
        etag.flatMap { $0.count > 2 && $0.hasPrefix("\"") && $0.hasSuffix("\"") ? $0 : nil }
    }
}

/// The saved bytes of one unfinished download, with a record of which ones are complete.
///
/// The record sits beside the bytes and is only updated after they are written, so an
/// interruption at any point can lose recent work but never claim bytes that are missing.
package struct PartialDownload {
    let file: URL
    private let record: URL
    private(set) var state: DownloadResumeState

    var completed: [ClosedRange<Int64>] { state.rangesCompleted }

    /// Continues the download in `directory` when it is the same file and recent enough.
    /// Otherwise discards it and starts an empty one.
    init(in directory: URL, totalBytes: Int64, validators: MediaValidators, ttlHours: Int) throws {
        file = directory.appending(path: "media.part")
        record = directory.appending(path: "media.meta.json")
        if let saved = Self.savedState(at: record),
           saved.isFresh(ttlHours: ttlHours),
           saved.totalBytes == totalBytes,
           validators.match(saved),
           saved.rangesCompleted.allSatisfy({ $0.lowerBound >= 0 && $0.upperBound < totalBytes }),
           try file.fileSize() == totalBytes {
            state = saved
            return
        }
        try? FileManager.default.removeItem(at: directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(totalBytes))
        state = DownloadResumeState(totalBytes: totalBytes, etag: validators.etag, lastModified: validators.lastModified)
        try save()
    }

    /// Records bytes that are already on disk.
    mutating func markCompleted(_ range: ClosedRange<Int64>) throws {
        state.rangesCompleted.append(range)
        state.byteOffset += Int64(range.count)
        try save()
    }

    /// The bytes still to fetch, split into chunks no larger than `chunkSize`.
    func missingChunks(of chunkSize: Int64) -> [ClosedRange<Int64>] {
        let total = state.totalBytes ?? 0
        var chunks: [ClosedRange<Int64>] = []
        var cursor: Int64 = 0
        func fill(upTo end: Int64) {
            while cursor < end {
                let next = min(cursor + chunkSize, end)
                chunks.append(cursor...(next - 1))
                cursor = next
            }
        }
        for range in completed.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            fill(upTo: range.lowerBound)
            cursor = max(cursor, range.upperBound + 1)
        }
        fill(upTo: total)
        return chunks
    }

    private func save() throws {
        try JSONEncoder().encode(state).write(to: record, options: .atomic)
    }

    private static func savedState(at url: URL) -> DownloadResumeState? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(DownloadResumeState.self, from: data)
    }
}

extension PartialDownload {
    static func directory(for jobID: UUID) -> URL {
        AgentPaths.partialsDirectory.appending(path: jobID.uuidString, directoryHint: .isDirectory)
    }

    static func remove(for jobID: UUID) {
        try? FileManager.default.removeItem(at: directory(for: jobID))
    }

    /// Deletes partial downloads that have not changed within the resume window.
    package static func removeExpired(
        in root: URL = AgentPaths.partialsDirectory,
        ttlHours: Int = AgentConfiguration.load().downloadResumeTTLHours,
        now: Date = .now
    ) {
        let directories = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for directory in directories {
            guard let changed = try? directory.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(changed) > Double(ttlHours) * 3_600 else { continue }
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

extension URL {
    /// The size of the file here, or `nil` when there is none. Never uses cached metadata.
    func fileSize() throws -> Int64? {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return try FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64
    }
}
