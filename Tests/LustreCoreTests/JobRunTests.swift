import Foundation
import Testing
@testable import LustreAgent
@testable import LustreCore

@Suite struct JobRunTests {
    private let store: JobStore

    init() throws {
        store = try JobStore(databaseURL: FileManager.default.temporaryDirectory.appending(path: "job-run-\(UUID().uuidString).sqlite3"))
    }

    private func queuedJob(_ name: String = "video") async throws -> DownloadJob {
        try await store.create(DownloadJob(sourcePageURL: URL(string: "https://example.com/\(name)")!))
    }

    @Test(arguments: [(JobAction.pause, JobStatus.paused), (.cancel, .cancelled)])
    func `late progress cannot undo a user action`(action: JobAction, expected: JobStatus) async throws {
        let id = try await queuedJob().id
        let run = try #require(try await store.begin(id: id)).run
        _ = try await store.apply(action, to: id)

        let written = try await store.update(run) { $0.apply(DownloadProgress(bytesWritten: 10, totalBytes: 100)) }

        #expect(written == nil)
        let job = try #require(try await store.job(id: id))
        #expect(job.status == expected)
        #expect(job.downloadedBytes == nil)
    }

    @Test func `an earlier run cannot change the run that replaced it`() async throws {
        let id = try await queuedJob().id
        let first = try #require(try await store.begin(id: id)).run
        _ = try await store.apply(.pause, to: id)
        _ = try await store.apply(.resume, to: id)
        let second = try #require(try await store.begin(id: id)).run

        #expect(try await store.update(first) { $0.status = .failed } == nil)
        #expect(try await store.update(second) { $0.log("Still going.") }?.status == .running)
    }

    @Test func `a job can only be started once`() async throws {
        let id = try await queuedJob().id
        #expect(try await store.begin(id: id) != nil)
        #expect(try await store.begin(id: id) == nil)
    }

    @Test func `finishing or deleting a job ends its run`() async throws {
        let finished = try #require(try await store.begin(id: queuedJob("a").id)).run
        try await store.update(finished) { $0.status = .completed }
        #expect(try await store.update(finished) { $0.status = .running } == nil)

        let deleted = try #require(try await store.begin(id: queuedJob("b").id)).run
        try await store.delete(id: deleted.jobID)
        #expect(try await store.update(deleted) { $0.log("Ghost") } == nil)
    }

    @Test func `recovery requeues abandoned jobs but not live runs`() async throws {
        let abandoned = try await store.create(DownloadJob(sourcePageURL: URL(string: "https://example.com/old")!, status: .running))
        let live = try #require(try await store.begin(id: queuedJob("new").id)).run

        try await store.requeueInterrupted()

        #expect(try await store.job(id: abandoned.id)?.status == .queued)
        #expect(try await store.job(id: live.jobID)?.status == .running)
    }

    @Test func `reordering leaves a running job running`() async throws {
        let first = try await queuedJob("1"), second = try await queuedJob("2"), third = try await queuedJob("3")
        _ = try await store.begin(id: first.id)

        try await store.reorderQueue([third.id, first.id])

        #expect(try await store.job(id: first.id)?.status == .running)
        #expect(try await store.queuedJobs().map(\.id) == [third.id, second.id])
    }

    @Test func `phase changes are logged once and uploads never move backwards`() {
        var job = DownloadJob(sourcePageURL: URL(string: "https://example.com/video")!)
        job.beginPhase(.downloading)
        job.apply(DownloadProgress(bytesWritten: 5, totalBytes: 10, phase: .postProcessing))
        job.apply(DownloadProgress(bytesWritten: 6, totalBytes: 10, phase: .postProcessing))
        #expect(job.logs?.map(\.message) == ["Merging video and audio."])

        job.beginPhase(.uploading, totalBytes: 100)
        job.apply(DownloadProgress(bytesWritten: 9, totalBytes: 10, phase: .materializing))
        #expect(job.transferPhase == .uploading)
        #expect(job.totalBytes == 100)
        #expect(job.progress == 0)
    }

    @Test func `throttle passes changes and drops repeats`() {
        let throttle = ProgressThrottle()
        let start = Date.now
        func admits(_ bytes: Int64, total: Int64? = 10_000_000, phase: TransferPhase = .downloading, after seconds: Double = 0) -> Bool {
            throttle.admits(DownloadProgress(bytesWritten: bytes, totalBytes: total, phase: phase), now: start + seconds)
        }
        #expect(admits(0))
        #expect(!admits(1_000))
        #expect(admits(600_000))
        #expect(admits(600_001, after: 1))
        #expect(admits(600_001, phase: .postProcessing, after: 1))
        #expect(admits(10_000_000, phase: .postProcessing, after: 1))
    }
}
