import Foundation

/// Bounds how many segment workers fetch concurrently and permanently lowers the limit the
/// first time a CDN pushes back with `429 Too Many Requests` (or a WAF-style `403`).
///
/// Workers are spawned at the provider's *base* concurrency, but each worker must `acquire()`
/// a slot before it takes the next segment. When the limit drops, surplus workers retire on
/// their next `acquire()` and exactly one keeps draining the queue, so an over-eager fan-out
/// self-heals instead of failing the download. The limit never rises again during a job.
actor AdaptiveConcurrencyController {
    private var limit: Int
    private let floor: Int
    private var active = 0
    private(set) var didReduce = false

    init(initialLimit: Int, floor: Int = 1) {
        self.floor = max(1, floor)
        self.limit = max(self.floor, initialLimit)
    }

    var currentLimit: Int { limit }

    var activeWorkers: Int { active }

    /// Non-blocking: returns `false` when the limit is already saturated, which retires a
    /// surplus worker. Callers must `release()` for every successful `acquire()`.
    func acquire() -> Bool {
        guard active < limit else { return false }
        active += 1
        return true
    }

    func release() {
        if active > 0 { active -= 1 }
    }

    /// Permanently drop to the floor after a rate-limit signal. Returns `true` when the limit
    /// actually changed so callers can log the transition once.
    @discardableResult
    func recordRateLimit() -> Bool {
        guard limit > floor else { return false }
        limit = floor
        didReduce = true
        return true
    }
}
