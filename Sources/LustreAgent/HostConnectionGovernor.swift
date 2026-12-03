import Foundation

/// Process-wide cap on simultaneous connections to a single host.
///
/// Multiple concurrent jobs each fan out their own range workers (and HLS segment workers), so
/// without a shared budget the agent can open dozens of sockets to one CDN and trigger soft
/// bans. A limit of `0` disables the governor, preserving the legacy unbounded behavior.
///
/// The governor is an actor because every acquire/release happens off the main actor and the
/// per-host counters must be updated atomically. Waiters are resumed FIFO when a slot frees up.
actor HostConnectionGovernor {
    static let shared = HostConnectionGovernor()

    private var limit = 0
    private var activeByHost: [String: Int] = [:]
    private var waitersByHost: [String: [CheckedContinuation<Void, Never>]] = [:]

    init(limit: Int = 0) {
        self.limit = max(0, limit)
    }

    var isEnabled: Bool { limit > 0 }

    var currentLimit: Int { limit }

    /// Updates the cap. Setting a positive value flushes any queued waiters; setting `0`
    /// disables the governor and releases everyone rather than stranding suspended callers.
    func setLimit(_ newLimit: Int) {
        let normalized = max(0, newLimit)
        guard normalized != limit else { return }
        limit = normalized
        if limit == 0 {
            for waiters in waitersByHost.values {
                for waiter in waiters { waiter.resume() }
            }
            waitersByHost.removeAll()
            activeByHost.removeAll()
        } else {
            flushWaiters()
        }
    }

    func acquire(host: String) async {
        guard limit > 0 else { return }
        if (activeByHost[host] ?? 0) < limit {
            activeByHost[host, default: 0] += 1
            return
        }
        await withCheckedContinuation { continuation in
            waitersByHost[host, default: []].append(continuation)
        }
    }

    func release(host: String) {
        guard limit > 0 else { return }
        let active = activeByHost[host] ?? 0
        if active > 1 {
            activeByHost[host] = active - 1
        } else {
            activeByHost[host] = nil
        }
        flushWaiters()
    }

    func activeCount(host: String) -> Int {
        activeByHost[host] ?? 0
    }

    private func flushWaiters() {
        guard limit > 0 else { return }
        for host in waitersByHost.keys {
            var waiters = waitersByHost[host] ?? []
            while !waiters.isEmpty, (activeByHost[host] ?? 0) < limit {
                activeByHost[host, default: 0] += 1
                waiters.removeFirst().resume()
            }
            waitersByHost[host] = waiters.isEmpty ? nil : waiters
        }
    }
}
