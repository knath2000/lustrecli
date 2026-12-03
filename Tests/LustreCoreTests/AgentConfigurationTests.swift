import Foundation
import LustreCore
import XCTest

final class AgentConfigurationTests: XCTestCase {
    func testDefaultsHaveParallelRangeDisabled() {
        let configuration = AgentConfiguration.default
        XCTAssertFalse(configuration.downloadParallelRangeEnabled)
        XCTAssertEqual(configuration.downloadMaxStreamsPerJob, 8)
        XCTAssertEqual(configuration.downloadResumeTTLHours, 72)
        XCTAssertFalse(configuration.downloadBenchEnabled)
        XCTAssertEqual(configuration.downloadMaxConnectionsPerHost, 16)
        XCTAssertTrue(configuration.hlsAdaptiveConcurrencyEnabled)
        XCTAssertTrue(configuration.hlsLuluProbeUpEnabled)
        XCTAssertEqual(configuration.hlsLuluMaxWorkers, 2)
        XCTAssertEqual(configuration.hlsSegmentWorkers, 0)
        XCTAssertFalse(configuration.hlsVidaraURLSessionEnabled)
        XCTAssertFalse(configuration.hlsPmvhavenURLSessionEnabled)
        XCTAssertEqual(configuration.downloadYtDlpFragments, 8)
    }

    func testNewKeysAreClamped() {
        XCTAssertEqual(AgentConfiguration(hlsLuluMaxWorkers: 0).hlsLuluMaxWorkers, 1)
        XCTAssertEqual(AgentConfiguration(hlsLuluMaxWorkers: 99).hlsLuluMaxWorkers, 4)
        XCTAssertEqual(AgentConfiguration(hlsSegmentWorkers: -1).hlsSegmentWorkers, 0)
        XCTAssertEqual(AgentConfiguration(hlsSegmentWorkers: 99).hlsSegmentWorkers, 8)
        XCTAssertEqual(AgentConfiguration(downloadYtDlpFragments: 0).downloadYtDlpFragments, 1)
        XCTAssertEqual(AgentConfiguration(downloadYtDlpFragments: 99).downloadYtDlpFragments, 16)
    }

    func testMaxConnectionsPerHostClamped() {
        XCTAssertEqual(AgentConfiguration(downloadMaxConnectionsPerHost: -4).downloadMaxConnectionsPerHost, 0)
        XCTAssertEqual(AgentConfiguration(downloadMaxConnectionsPerHost: 999).downloadMaxConnectionsPerHost, 64)
    }

    func testLegacyConfigWithoutNewKeysKeepsParallelRangeEnabled() throws {
        // Regression guard: an existing agent_config.json predating the newer keys must keep its
        // parallel-range setting instead of failing to decode and resetting to `.default`.
        let legacy = """
        {
          "downloadBenchEnabled" : false,
          "downloadMaxStreamsPerJob" : 4,
          "downloadParallelRangeEnabled" : true,
          "downloadResumeTTLHours" : 72
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(AgentConfiguration.self, from: legacy)
        XCTAssertTrue(decoded.downloadParallelRangeEnabled)
        XCTAssertEqual(decoded.downloadMaxStreamsPerJob, 4)
        XCTAssertEqual(decoded.downloadMaxConnectionsPerHost, 16)
        XCTAssertTrue(decoded.hlsAdaptiveConcurrencyEnabled)
        XCTAssertTrue(decoded.hlsLuluProbeUpEnabled)
        XCTAssertEqual(decoded.hlsLuluMaxWorkers, 2)
        XCTAssertEqual(decoded.hlsSegmentWorkers, 0)
        XCTAssertFalse(decoded.hlsVidaraURLSessionEnabled)
        XCTAssertFalse(decoded.hlsPmvhavenURLSessionEnabled)
        XCTAssertEqual(decoded.downloadYtDlpFragments, 8)
    }

    func testMaxStreamsClampedToEight() {
        let configuration = AgentConfiguration(downloadMaxStreamsPerJob: 32)
        XCTAssertEqual(configuration.downloadMaxStreamsPerJob, 8)
    }

    func testResumeTTLFlooredAtOneHour() {
        let configuration = AgentConfiguration(downloadResumeTTLHours: 0)
        XCTAssertEqual(configuration.downloadResumeTTLHours, 1)
    }

    func testRoundTripsThroughJSON() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "agent-config-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: directory) }
        let configuration = AgentConfiguration(
            downloadParallelRangeEnabled: true,
            downloadMaxStreamsPerJob: 4,
            downloadResumeTTLHours: 12,
            downloadBenchEnabled: true
        )
        try configuration.write(to: directory)
        let loaded = AgentConfiguration.load(from: directory)
        XCTAssertEqual(loaded.downloadParallelRangeEnabled, true)
        XCTAssertEqual(loaded.downloadMaxStreamsPerJob, 4)
        XCTAssertEqual(loaded.downloadResumeTTLHours, 12)
        XCTAssertEqual(loaded.downloadBenchEnabled, true)
    }

    func testLoadReturnsDefaultWhenFileMissing() {
        let missing = FileManager.default.temporaryDirectory.appending(path: "agent-config-missing-\(UUID().uuidString).json")
        let loaded = AgentConfiguration.load(from: missing)
        XCTAssertEqual(loaded, .default)
    }
}
