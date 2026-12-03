import XCTest
@testable import LustreAgent
@testable import LustreCore

final class AdaptiveConcurrencyControllerTests: XCTestCase {
    func testAcquireSaturatesAtInitialLimit() async {
        let controller = AdaptiveConcurrencyController(initialLimit: 3)
        let initial = await controller.currentLimit
        XCTAssertEqual(initial, 3)
        let first = await controller.acquire()
        let second = await controller.acquire()
        let third = await controller.acquire()
        let fourth = await controller.acquire()
        XCTAssertTrue(first)
        XCTAssertTrue(second)
        XCTAssertTrue(third)
        XCTAssertFalse(fourth, "fourth acquire must be refused")
        await controller.release()
        let reacquired = await controller.acquire()
        XCTAssertTrue(reacquired)
    }

    func testRateLimitDropsToFloorOnce() async {
        let controller = AdaptiveConcurrencyController(initialLimit: 3)
        let firstDrop = await controller.recordRateLimit()
        let limitAfterDrop = await controller.currentLimit
        let secondDrop = await controller.recordRateLimit()
        let didReduce = await controller.didReduce
        XCTAssertTrue(firstDrop)
        XCTAssertEqual(limitAfterDrop, 1)
        XCTAssertFalse(secondDrop, "floor is only crossed once")
        XCTAssertTrue(didReduce)
    }

    func testFloorIsNeverBelowOne() async {
        let controller = AdaptiveConcurrencyController(initialLimit: 0)
        let limit = await controller.currentLimit
        let first = await controller.acquire()
        let second = await controller.acquire()
        XCTAssertEqual(limit, 1)
        XCTAssertTrue(first)
        XCTAssertFalse(second)
    }

    func testLimitDoesNotRiseAfterRateLimit() async {
        let controller = AdaptiveConcurrencyController(initialLimit: 4)
        _ = await controller.recordRateLimit()
        _ = await controller.recordRateLimit()
        let limit = await controller.currentLimit
        XCTAssertEqual(limit, 1)
    }

    func testProbeRaisesOnceAfterConfiguredSuccesses() async {
        let controller = AdaptiveConcurrencyController(
            initialLimit: 1,
            maxLimit: 2,
            probeUpAfterSegments: 3
        )
        for _ in 0..<2 {
            let raised = await controller.recordSuccess()
            XCTAssertFalse(raised, "must wait for the configured success count")
        }
        let raised = await controller.recordSuccess()
        let limit = await controller.currentLimit
        let probed = await controller.didProbeUp
        XCTAssertTrue(raised)
        XCTAssertEqual(limit, 2)
        XCTAssertTrue(probed)
        let again = await controller.recordSuccess()
        let finalLimit = await controller.currentLimit
        XCTAssertFalse(again, "probe only raises once per job")
        XCTAssertEqual(finalLimit, 2)
    }

    func testProbeNeverExceedsMaxLimit() async {
        let controller = AdaptiveConcurrencyController(
            initialLimit: 1,
            maxLimit: 2,
            probeUpAfterSegments: 1
        )
        _ = await controller.recordSuccess()
        _ = await controller.recordSuccess()
        _ = await controller.recordSuccess()
        let limit = await controller.currentLimit
        XCTAssertEqual(limit, 2)
    }

    func testRateLimitPermanentlyCancelsPendingProbe() async {
        let controller = AdaptiveConcurrencyController(
            initialLimit: 1,
            maxLimit: 3,
            probeUpAfterSegments: 2
        )
        let probingBefore = await controller.isProbingUp
        _ = await controller.recordSuccess()
        _ = await controller.recordRateLimit()
        let probingAfter = await controller.isProbingUp
        let raised = await controller.recordSuccess()
        let limit = await controller.currentLimit
        XCTAssertTrue(probingBefore)
        XCTAssertFalse(probingAfter)
        XCTAssertFalse(raised)
        XCTAssertEqual(limit, 1)
    }
}
