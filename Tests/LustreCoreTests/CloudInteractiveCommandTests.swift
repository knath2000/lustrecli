import Foundation
@testable import LustreAgent
import LustreCore
import os
import Testing

@Suite(.timeLimit(.minutes(1))) struct CloudInteractiveCommandTests {
    @Test func `heartbeats continue while a folder dialog is open`() async throws {
        let dialog = DispatchSemaphore(value: 0)
        let opened = OSAllocatedUnfairLock(initialState: 0)
        let folder = FileManager.default.temporaryDirectory
        let service = try AgentService(
            databaseURL: folder.appending(path: "interactive-\(UUID().uuidString).sqlite3"),
            downloadsDirectory: folder,
            automaticallyStartsDownloads: false,
            folderPicker: {
                opened.withLock { $0 += 1 }
                dialog.wait()
                return folder.path
            }
        )
        let control = CloudRemoteControl(service: service, receiptsURL: FileManager.default.temporaryDirectory.appending(path: "receipts-\(UUID().uuidString).json"))
        let (completions, completed) = AsyncStream.makeStream(of: Void.self)
        await control.setCompletionHandler { completed.yield() }
        let id = UUID()
        let json = #"{"id":"\#(id.uuidString)","kind":"local_folder_choose","payload":{"deliveryProtocol":"gateway-v1"}}"#
        let command = try JSONDecoder.cloud.decode(CloudRemoteCommand.self, from: Data(json.utf8))

        #expect(await control.handle(command) == false)
        #expect(await control.handle(command) == false, "A repeated delivery must not open a second dialog.")
        #expect(await control.heartbeatPayload().acks.isEmpty)

        dialog.signal()
        var iterator = completions.makeAsyncIterator()
        await iterator.next()
        let acknowledgement = try #require(await control.heartbeatPayload().acks.first)
        #expect(acknowledgement.id == id)
        #expect(acknowledgement.status == "completed")
        #expect(opened.withLock { $0 } == 1)
    }

    @Test(arguments: ["local_folder_choose", "pornhub_auth_login"])
    func `an interactive command without the gateway protocol fails at once`(kind: String) async throws {
        let service = try AgentService(
            databaseURL: FileManager.default.temporaryDirectory.appending(path: "interactive-\(UUID().uuidString).sqlite3"),
            automaticallyStartsDownloads: false,
            folderPicker: { Issue.record("Must not open a dialog."); return "/" }
        )
        let control = CloudRemoteControl(service: service, receiptsURL: FileManager.default.temporaryDirectory.appending(path: "receipts-\(UUID().uuidString).json"))
        let json = #"{"id":"\#(UUID().uuidString)","kind":"\#(kind)","payload":{}}"#
        #expect(await control.handle(try JSONDecoder.cloud.decode(CloudRemoteCommand.self, from: Data(json.utf8))))
        #expect(await control.heartbeatPayload().acks.first?.code == "invalid_request")
    }
}
