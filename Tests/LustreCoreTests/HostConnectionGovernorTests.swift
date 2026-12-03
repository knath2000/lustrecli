import XCTest
@testable import LustreAgent

final class HostConnectionGovernorTests: XCTestCase {
    func testDisabledGovernorNeverBlocks() async {
        let governor = HostConnectionGovernor(limit: 0)
        for _ in 0..<50 { await governor.acquire(host: "cdn.example") }
        let active = await governor.activeCount(host: "cdn.example")
        XCTAssertEqual(active, 0)
        await governor.release(host: "cdn.example")
    }

    func testAcquiresUpToTheLimitThenQueues() async throws {
        let governor = HostConnectionGovernor(limit: 2)
        await governor.acquire(host: "cdn.example")
        await governor.acquire(host: "cdn.example")
        let saturated = await governor.activeCount(host: "cdn.example")
        XCTAssertEqual(saturated, 2)

        let flag = Flag()
        let waiter = Task {
            await governor.acquire(host: "cdn.example")
            await flag.set()
        }
        try await Task.sleep(for: .milliseconds(50))
        let blocked = await flag.isSet()
        XCTAssertFalse(blocked, "third acquire should suspend while the limit is saturated")

        await governor.release(host: "cdn.example")
        await waiter.value
        let resumed = await flag.isSet()
        let active = await governor.activeCount(host: "cdn.example")
        XCTAssertTrue(resumed)
        XCTAssertEqual(active, 2)
    }

    func testPerHostBudgetsAreIndependent() async {
        let governor = HostConnectionGovernor(limit: 1)
        await governor.acquire(host: "a.example")
        await governor.acquire(host: "b.example")
        let a = await governor.activeCount(host: "a.example")
        let b = await governor.activeCount(host: "b.example")
        XCTAssertEqual(a, 1)
        XCTAssertEqual(b, 1)
    }

    func testSettingLimitToZeroReleasesWaiters() async throws {
        let governor = HostConnectionGovernor(limit: 1)
        await governor.acquire(host: "cdn.example")
        let flag = Flag()
        let waiter = Task {
            await governor.acquire(host: "cdn.example")
            await flag.set()
        }
        try await Task.sleep(for: .milliseconds(50))
        await governor.setLimit(0)
        await waiter.value
        let resumed = await flag.isSet()
        XCTAssertTrue(resumed)
    }
}

private actor Flag {
    private var value = false
    func set() { value = true }
    func isSet() -> Bool { value }
}
