import Foundation
import LustreCore

public struct LocalDownloadFolderStatus: Codable, Equatable, Sendable {
    public let mode: String
    public let folderName: String

    public init(mode: String, folderName: String) {
        self.mode = mode
        self.folderName = folderName
    }
}

/// The folder for downloads without a destination of their own, remembered between launches.
struct LocalDownloadFolder {
    private struct Saved: Codable {
        let path: String
    }

    private(set) var url: URL
    private let defaultURL: URL
    /// Only the installed agent's own folder is remembered; other folders belong to one process.
    private let configuration: URL?

    init(defaultURL: URL) {
        self.defaultURL = defaultURL
        configuration = defaultURL.standardizedFileURL == AgentPaths.downloads.standardizedFileURL ? AgentPaths.localDownloadConfiguration : nil
        url = configuration.flatMap(Self.savedFolder) ?? defaultURL
    }

    var status: LocalDownloadFolderStatus {
        LocalDownloadFolderStatus(
            mode: url.standardizedFileURL == defaultURL.standardizedFileURL ? "default" : "custom",
            folderName: String(url.lastPathComponent.prefix(128))
        )
    }

    mutating func select(_ path: String) throws {
        url = URL(fileURLWithPath: path).standardizedFileURL
        guard let configuration else { return }
        try FileManager.default.createDirectory(at: configuration.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(Saved(path: url.path)).write(to: configuration, options: .atomic)
    }

    mutating func reset() {
        url = defaultURL
        if let configuration { try? FileManager.default.removeItem(at: configuration) }
    }

    private static func savedFolder(at configuration: URL) -> URL? {
        guard let data = try? Data(contentsOf: configuration),
              let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return nil }
        let folder = URL(fileURLWithPath: saved.path).standardizedFileURL
        guard (try? folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return nil }
        return folder
    }

    /// Asks the user to choose a folder. Blocks until the dialog closes.
    static func promptUser() throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "POSIX path of (choose folder with prompt \"Choose Lustre download folder\")"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        process.waitUntilExit()
        let path = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0, !path.isEmpty else { throw AgentServiceError.folderSelectionCancelled }
        return path
    }
}
