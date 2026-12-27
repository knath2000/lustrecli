import Foundation

/// Dialogs shown on this Mac.
enum UserPrompt {
    /// Shows a dialog and returns the answer, or `nil` when the user dismisses it. Blocks until then.
    static func ask(_ appleScript: String) throws -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", appleScript]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let answer = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        process.waitUntilExit()
        return process.terminationStatus == 0 && !answer.isEmpty ? answer : nil
    }

    /// Waits for a blocking prompt on its own thread. A dialog can stay open for minutes, and
    /// Swift's shared threads must stay free for downloads meanwhile.
    static func waiting<Answer: Sendable>(for prompt: @escaping @Sendable () throws -> Answer) async throws -> Answer {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try prompt() }) }
        }
    }
}
