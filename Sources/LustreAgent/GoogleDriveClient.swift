import Foundation
import LustreCore

enum GoogleDriveClientError: Error, LocalizedError {
    case rcloneUnavailable
    case remoteUnavailable
    case commandFailed(String)
    case verificationFailed

    var errorDescription: String? {
        switch self {
        case .rcloneUnavailable: "rclone is not installed on the paired Mac."
        case .remoteUnavailable: "Google Drive is not connected in rclone on the paired Mac."
        case .commandFailed(let message): message
        case .verificationFailed: "Google Drive did not report the uploaded file after transfer."
        }
    }
}

struct GoogleDriveClient: Sendable {
    var locateRclone: @Sendable () -> URL? = CommandLineTool.rclone.locate

    private struct RemoteEntry: Decodable {
        let Name: String
        let Path: String?
        let Size: Int64?
        let IsDir: Bool
    }

    private struct RcloneLogEntry: Decodable {
        struct Stats: Decodable {
            let bytes: Int64
            let totalBytes: Int64?
            let speed: Double?
            let eta: Double?
        }

        let stats: Stats?
    }

    func configuredDriveRemotes() async throws -> [String] {
        let result = try await run(["config", "dump"], timeout: 10)
        guard result.status == 0,
              let object = try JSONSerialization.jsonObject(with: result.stdout) as? [String: [String: Any]] else {
            throw GoogleDriveClientError.commandFailed(cleaned(result))
        }
        return object.compactMap { name, configuration in
            (configuration["type"] as? String) == "drive" ? name : nil
        }.sorted()
    }

    func folders(remoteName: String, path: String) async throws -> [GoogleDriveFolder] {
        let destination = rclonePath(remoteName: remoteName, path: path)
        let result = try await run(["lsjson", destination, "--dirs-only", "--max-depth", "1", "--no-mimetype", "--no-modtime"], timeout: 30)
        guard result.status == 0 else { throw GoogleDriveClientError.commandFailed(cleaned(result)) }
        let entries = try JSONDecoder().decode([RemoteEntry].self, from: result.stdout)
        let parent = normalizedPath(path)
        return entries.filter(\.IsDir).map {
            let child = $0.Path ?? $0.Name
            return GoogleDriveFolder(name: $0.Name, path: parent == "/" ? "/\(child)" : "\(parent)/\(child)")
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    func createFolder(remoteName: String, path: String) async throws {
        let result = try await run(["mkdir", rclonePath(remoteName: remoteName, path: path)], timeout: 30)
        guard result.status == 0 else { throw GoogleDriveClientError.commandFailed(cleaned(result)) }
    }

    func test(profile: GoogleDriveDestinationProfile) async throws -> RemoteDestinationTestResult {
        let result = try await run(["lsjson", rclonePath(remoteName: profile.remoteName, path: profile.remotePath), "--max-depth", "1", "--dirs-only", "--no-mimetype", "--no-modtime"], timeout: 30)
        guard result.status == 0 else { throw GoogleDriveClientError.commandFailed(cleaned(result)) }
        return RemoteDestinationTestResult(message: "Google Drive connection succeeded.")
    }

    func upload(file: URL, profile: GoogleDriveDestinationProfile, onProgress: @escaping @Sendable (DownloadProgress) async -> Void) async throws -> URL {
        let size = Int64((try file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        await onProgress(DownloadProgress(bytesWritten: 0, totalBytes: size, phase: .uploading))
        let destinationPath = profile.remotePath == "/" ? "/\(file.lastPathComponent)" : "\(profile.remotePath)/\(file.lastPathComponent)"
        let destination = rclonePath(remoteName: profile.remoteName, path: destinationPath)
        var lastFailure = ""
        for delay in [0, 15, 45] {
            if delay > 0 {
                try await Task.sleep(for: .seconds(delay))
            }
            let result = try await run(
                ["copyto", file.path, destination, "--transfers", "1", "--fast-list", "--stats", "1s", "--stats-one-line", "--use-json-log", "--log-level", "INFO"],
                timeout: 7_200
            ) { line in
                if let progress = Self.rcloneProgress(line, expectedSize: size) { await onProgress(progress) }
            }
            if result.status == 0 {
                await onProgress(DownloadProgress(bytesWritten: size, totalBytes: size, phase: .verifying))
                let verified = try await verify(destination: destination, expectedSize: size)
                guard verified else { throw GoogleDriveClientError.verificationFailed }
                return URL(string: "https://drive.google.com/drive/my-drive")!
            }
            lastFailure = cleaned(result)
            if !isQuotaFailure(lastFailure) { break }
            if try await verify(destination: destination, expectedSize: size) {
                return URL(string: "https://drive.google.com/drive/my-drive")!
            }
        }
        throw GoogleDriveClientError.commandFailed(isQuotaFailure(lastFailure) ? "Google Drive rate limit persisted after two retries. \(lastFailure)" : lastFailure)
    }

    private func verify(destination: String, expectedSize: Int64) async throws -> Bool {
        let result = try await run(["lsjson", destination, "--stat", "--files-only", "--no-mimetype", "--no-modtime"], timeout: 30)
        guard result.status == 0,
              let entry = try? JSONDecoder().decode(RemoteEntry.self, from: result.stdout),
              entry.IsDir == false else { return false }
        return expectedSize > 0 ? entry.Size == expectedSize : (entry.Size ?? 0) > 0
    }

    private func rclonePath(remoteName: String, path: String) -> String {
        let normalized = normalizedPath(path)
        return normalized == "/" ? "\(remoteName):" : "\(remoteName):\(normalized.dropFirst())"
    }

    private func normalizedPath(_ value: String) -> String {
        let components = value.split(separator: "/", omittingEmptySubsequences: true)
        return components.isEmpty ? "/" : "/" + components.joined(separator: "/")
    }

    private func isQuotaFailure(_ message: String) -> Bool {
        let value = message.lowercased()
        return value.contains("quota exceeded") || value.contains("rate limit") || value.contains("rate_limit_exceeded")
    }

    private struct Output {
        let status: Int32
        let stdout: Data
        let stderr: Data
    }

    private func cleaned(_ result: Output) -> String {
        let value = String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : value
    }

    static func rcloneProgress(_ line: Data, expectedSize: Int64) -> DownloadProgress? {
        guard expectedSize > 0,
              let stats = try? JSONDecoder().decode(RcloneLogEntry.self, from: line).stats
        else { return nil }
        let bytes = min(max(0, stats.bytes), expectedSize)
        let eta = stats.eta.flatMap { $0.isFinite && $0 >= 0 ? Int($0.rounded(.up)) : nil }
        return DownloadProgress(
            bytesWritten: bytes,
            totalBytes: expectedSize,
            phase: .uploading,
            bytesPerSecond: stats.speed,
            etaSeconds: eta
        )
    }

    /// Runs rclone, reading both outputs while it works so that a full pipe can never stall it.
    /// Keeps the first 64 KB of its log for error messages.
    private func run(_ arguments: [String], timeout: TimeInterval, onLogLine: @escaping @Sendable (Data) async -> Void = { _ in }) async throws -> Output {
        guard let executable = locateRclone() else { throw GoogleDriveClientError.rcloneUnavailable }
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        let outputChunks = stdout.fileHandleForReading.chunks, logChunks = stderr.fileHandleForReading.chunks
        try process.run()

        async let output = outputChunks.reduce(into: Data()) { $0 += $1 }
        async let log = {
            var kept = Data(), pending = Data()
            for await chunk in logChunks {
                kept += chunk.prefix(max(0, 65_536 - kept.count))
                pending += chunk
                let lines = pending.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
                for line in lines.dropLast() { await onLogLine(Data(line)) }
                pending = Data(lines.last ?? Data())
            }
            return kept
        }()

        let deadline = ContinuousClock.now + .seconds(timeout)
        while process.isRunning {
            if Task.isCancelled || ContinuousClock.now >= deadline {
                await stop(process)
                try Task.checkCancellation()
                throw GoogleDriveClientError.commandFailed("rclone timed out.")
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return Output(status: process.terminationStatus, stdout: await output, stderr: await log)
    }

    /// Ends the process, by force if it has not reacted within two seconds.
    private func stop(_ process: Process) async {
        process.terminate()
        // Not a child task: the caller is usually cancelled, which would cut the grace period short.
        await Task {
            for _ in 0..<40 where process.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }.value
    }
}

private extension FileHandle {
    /// The data written to a pipe, as it arrives, until the writer closes it.
    var chunks: AsyncStream<Data> {
        AsyncStream { continuation in
            readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    continuation.finish()
                } else {
                    continuation.yield(data)
                }
            }
        }
    }
}
