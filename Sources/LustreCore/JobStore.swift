import Foundation

public enum JobStoreError: Error, LocalizedError {
    case sqlite(String)
    case jobNotFound(UUID)
    case invalidAction(JobAction, JobStatus)

    public var errorDescription: String? {
        switch self {
        case .sqlite(let message): message
        case .jobNotFound(let id): "No job exists with id \(id.uuidString)."
        case .invalidAction(let action, let status): "Cannot \(action.rawValue) a job while it is \(status.rawValue)."
        }
    }
}

/// Permission to change one running job. A run ends when its job leaves `running` for any reason:
/// a user action, completion, failure or removal. Later writes made with it are ignored.
package struct JobRun: Hashable, Sendable {
    package let jobID: UUID
    fileprivate let token = UUID()
}

/// Durable jobs, and the only owner of job state transitions.
///
/// Every method reads, changes and writes without suspending, so no caller can overwrite a
/// transition it did not see.
public actor JobStore {
    private let database: SQLiteDatabase
    private var liveRuns: [UUID: JobRun] = [:]
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(databaseURL: URL) throws {
        database = try SQLiteDatabase(
            url: databaseURL,
            schema: "CREATE TABLE IF NOT EXISTS jobs (id TEXT PRIMARY KEY NOT NULL, payload BLOB NOT NULL, updated_at REAL NOT NULL);"
        )
    }

    // MARK: - Reading

    public func allJobs() throws -> [DownloadJob] {
        try database.query("SELECT payload FROM jobs ORDER BY updated_at DESC") {
            try decoder.decode(DownloadJob.self, from: $0.blob(0))
        }
    }

    public func job(id: UUID) throws -> DownloadJob? {
        try database.query("SELECT payload FROM jobs WHERE id = ?", .text(id.uuidString)) {
            try decoder.decode(DownloadJob.self, from: $0.blob(0))
        }.first
    }

    /// Queued jobs in the order they should start.
    package func queuedJobs() throws -> [DownloadJob] {
        try allJobs().filter { $0.status == .queued }.sorted { left, right in
            let priorities = (left.queuePriority ?? .max, right.queuePriority ?? .max)
            if priorities.0 != priorities.1 { return priorities.0 < priorities.1 }
            if left.createdAt != right.createdAt { return left.createdAt < right.createdAt }
            return left.id.uuidString < right.id.uuidString
        }
    }

    // MARK: - Changing jobs

    /// Stores a new job. A queued job without a priority goes to the back of the queue.
    @discardableResult
    public func create(_ job: DownloadJob) throws -> DownloadJob {
        var job = job
        if job.status == .queued, job.queuePriority == nil {
            job.queuePriority = try queuedJobs().compactMap(\.queuePriority).max().map { $0 + 1 } ?? 0
        }
        try database.execute(
            "INSERT INTO jobs (id, payload, updated_at) VALUES (?, ?, ?)",
            .text(job.id.uuidString), .blob(try encoder.encode(job)), .real(job.updatedAt.timeIntervalSince1970)
        )
        return job
    }

    public func apply(_ action: JobAction, to id: UUID) throws -> DownloadJob {
        guard var job = try job(id: id) else { throw JobStoreError.jobNotFound(id) }
        guard job.status.allows(action) else { throw JobStoreError.invalidAction(action, job.status) }
        switch action {
        case .pause:
            job.status = .paused
            job.log("Paused.")
        case .resume:
            job.status = .queued
            job.log("Waiting for the resolver worker.")
        case .cancel:
            job.status = .cancelled
            job.log("Cancelled.")
        case .retry:
            job.status = .queued
            job.attempts += 1
            job.assistedResolution = nil
            job.log("Queued for retry.")
        case .forceStart:
            job.log("Force start requested; bypassing normal concurrency limit.")
        }
        return try save(job)
    }

    public func delete(id: UUID) throws {
        guard try database.execute("DELETE FROM jobs WHERE id = ?", .text(id.uuidString)) > 0 else {
            throw JobStoreError.jobNotFound(id)
        }
        liveRuns[id] = nil
    }

    /// Moves the given jobs to the front of the queue. Jobs that are no longer queued are left alone.
    package func reorderQueue(_ ids: [UUID]) throws {
        let queued = try queuedJobs()
        let requested = ids.compactMap { id in queued.first { $0.id == id } }
        let remaining = queued.filter { !ids.contains($0.id) }
        try database.transaction {
            for (priority, job) in (requested + remaining).enumerated() {
                var job = job
                job.queuePriority = priority
                try save(job)
            }
        }
    }

    /// Requeues jobs left `running` by an earlier process. Jobs started by this one are untouched.
    package func requeueInterrupted() throws {
        let interrupted = try allJobs().filter { $0.status == .running && liveRuns[$0.id] == nil }
        try database.transaction {
            for var job in interrupted {
                job.status = .queued
                job.log("Requeued after agent restart.")
                try save(job)
            }
        }
    }

    // MARK: - Runs

    /// Starts a queued job, or returns `nil` when it is no longer waiting to start.
    package func begin(id: UUID) throws -> (run: JobRun, job: DownloadJob)? {
        guard var job = try job(id: id), job.status == .queued else { return nil }
        job.status = .running
        job.log("Resolving source page.")
        let started = try save(job)
        let run = JobRun(jobID: id)
        liveRuns[id] = run
        return (run, started)
    }

    /// Changes a running job, or returns `nil` without changing anything when the run has ended.
    @discardableResult
    package func update(_ run: JobRun, _ change: @Sendable (inout DownloadJob) -> Void) throws -> DownloadJob? {
        guard liveRuns[run.jobID] == run, let current = try job(id: run.jobID) else { return nil }
        var job = current
        change(&job)
        return job == current ? current : try save(job)
    }

    @discardableResult
    private func save(_ job: DownloadJob) throws -> DownloadJob {
        var job = job
        job.updatedAt = .now
        try database.execute(
            "UPDATE jobs SET payload = ?, updated_at = ? WHERE id = ?",
            .blob(try encoder.encode(job)), .real(job.updatedAt.timeIntervalSince1970), .text(job.id.uuidString)
        )
        if job.status != .running { liveRuns[job.id] = nil }
        return job
    }
}

private extension JobStatus {
    func allows(_ action: JobAction) -> Bool {
        switch (self, action) {
        case (.queued, .pause), (.queued, .cancel),
             (.queued, .forceStart),
             (.running, .pause), (.running, .cancel),
             (.paused, .resume), (.paused, .cancel),
             (.failed, .retry),
             (.cancelled, .retry),
             (.verificationRequired, .retry), (.verificationRequired, .cancel):
            true
        default:
            false
        }
    }
}
