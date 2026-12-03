import Foundation

/// Bounds how many segment workers fetch concurrently and permanently lowers the limit the
/// first time a CDN pushes back with `429 Too Many Requests` (or a WAF-style `403`).
///
/// Workers are spawned at the provider's *base* concurrency, but each worker must `acquire()`
/// a slot before it takes the next segment. When the limit drops, surplus workers retire on
/// their next `acquire()` and exactly one keeps draining the queue, so an over-eager fan-out
/// self-heals instead of failing the download.
///
/// Some providers (LuluStream) start at a single worker because their CDN rate-limits concurrent
/// segment fetches, but tolerate a small fan-out on some edges. For those, pass a `maxLimit`
/// above `initialLimit` together with `probeUpAfterSegments`: after that many successful
/// segments the limit is raised once (never above `maxLimit`). Any rate-limit signal drops the
/// limit back to `floor` permanently and cancels the remaining probe.
actor AdaptiveConcurrencyController {
    private var limit: Int
    private let floor: Int
    private let maxLimit: Int
    private let probeUpAfterSegments: Int?
    private var completedSegments = 0
    private var active = 0
    private(set) var didReduce = false
    private(set) var didProbeUp = false

    init(
        initialLimit: Int,
        maxLimit: Int? = nil,
        floor: Int = 1,
        probeUpAfterSegments: Int? = nil
    ) {
        self.floor = max(1, floor)
        let normalizedInitial = max(self.floor, initialLimit)
        self.limit = normalizedInitial
        self.maxLimit = max(normalizedInitial, maxLimit ?? normalizedInitial)
        self.probeUpAfterSegments = probeUpAfterSegments.map { max(1, $0) }
    }

    var currentLimit: Int { limit }

    var activeWorkers: Int { active }

    /// True while the controller still intends to try a higher limit. Workers that fail to
    /// acquire a slot can poll this instead of retiring immediately, so the probe can actually
    /// reach the extra worker once the limit rises.
    var isProbingUp: Bool {
        probeUpAfterSegments != nil && !didReduce && !didProbeUp && limit < maxLimit
    }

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

    /// Records one successfully downloaded segment. Raises the limit by one (up to `maxLimit`)
    /// exactly once after `probeUpAfterSegments` successes. Returns `true` when the limit rose
    /// so callers can log the transition once.
    @discardableResult
    func recordSuccess() -> Bool {
        guard let probeUpAfterSegments, !didReduce, !didProbeUp, limit < maxLimit else {
            return false
        }
        completedSegments += 1
        guard completedSegments >= probeUpAfterSegments else { return false }
        limit = min(maxLimit, limit + 1)
        didProbeUp = true
        return true
    }

    /// Permanently drop to the floor after a rate-limit signal. Returns `true` when the limit
    /// actually changed so callers can log the transition once. The `didReduce` flag is set even
    /// when the limit is already at the floor, which cancels any pending upward probe.
    @discardableResult
    func recordRateLimit() -> Bool {
        let changed = limit > floor
        if changed { limit = floor }
        didReduce = true
        return changed
    }
}
