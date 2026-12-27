import Foundation
@testable import LustreAgent
import LustreCore
import Testing

@Suite(.timeLimit(.minutes(1))) struct GoogleDriveClientTests {
    /// A client whose rclone is a shell script.
    private func client(_ script: String) throws -> GoogleDriveClient {
        let tool = FileManager.default.temporaryDirectory.appending(path: "rclone-\(UUID().uuidString)")
        try Data("#!/bin/sh\n\(script)\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        return GoogleDriveClient(locateRclone: { tool })
    }

    /// A pipe holds 64 KB, so rclone used to block until its timeout on anything larger.
    @Test func `large output on both pipes does not stall`() async throws {
        let client = try client("""
        yes 'log line that is long enough to fill the pipe' | head -c 300000 >&2
        printf '['
        i=0; while [ $i -lt 4000 ]; do printf '{"Name":"Folder %05d","Path":"Folder %05d","IsDir":true},' $i $i; i=$((i+1)); done
        printf '{"Name":"Last","Path":"Last","IsDir":true}]'
        """)
        let started = ContinuousClock.now
        let folders = try await client.folders(remoteName: "gdrive", path: "/")
        #expect(folders.count == 4_001)
        #expect(ContinuousClock.now - started < .seconds(15))
    }

    @Test func `errors carry rclone's own message`() async throws {
        let client = try client("echo 'directory not found' >&2; exit 3")
        await #expect { try await client.createFolder(remoteName: "gdrive", path: "/x") } throws: {
            $0.localizedDescription == "directory not found"
        }
    }

    @Test func `cancelling stops rclone even when it ignores the request`() async throws {
        let client = try client("trap '' TERM; while true; do sleep 0.1; done")
        let task = Task { try await client.createFolder(remoteName: "gdrive", path: "/x") }
        try await Task.sleep(for: .milliseconds(300))
        let cancelled = ContinuousClock.now
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(ContinuousClock.now - cancelled < .seconds(8))
    }
}
