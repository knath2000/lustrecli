import Foundation

public struct AgentConfiguration: Codable, Equatable, Sendable {
    public var downloadParallelRangeEnabled: Bool
    public var downloadMaxStreamsPerJob: Int
    public var downloadResumeTTLHours: Int
    public var downloadBenchEnabled: Bool
    /// Process-wide cap on simultaneous connections to a single media host. Zero disables
    /// the governor entirely (legacy behavior); a positive value is enforced by
    /// `HostConnectionGovernor` across every concurrent job and HLS worker.
    public var downloadMaxConnectionsPerHost: Int
    /// When true, HLS segment workers start at the provider's base concurrency and drop to a
    /// single worker the first time the CDN answers with 429/403. When false the worker count
    /// stays fixed (legacy behavior).
    public var hlsAdaptiveConcurrencyEnabled: Bool
    /// When true, LuluStream's HLS path starts at one worker and probes a second worker after a
    /// few successful segments. A 429/403 permanently falls back to one worker for that job.
    public var hlsLuluProbeUpEnabled: Bool
    /// Maximum worker count for LuluStream's upward probe (clamped to 1...4).
    public var hlsLuluMaxWorkers: Int
    /// Global HLS worker override. Zero keeps each provider's built-in default; a positive value
    /// replaces the base worker count for every URLSession HLS provider.
    public var hlsSegmentWorkers: Int
    /// Route Vidara HLS through the URLSession segment worker path instead of ffmpeg. Defaults
    /// off until a live A/B verifies the `.woff2` segment naming works on the current CDN.
    public var hlsVidaraURLSessionEnabled: Bool
    /// Route PMVHaven HLS through the URLSession segment worker path instead of ffmpeg.
    public var hlsPmvhavenURLSessionEnabled: Bool
    /// Fragment concurrency for generic yt-dlp materialization (clamped to 1...16).
    public var downloadYtDlpFragments: Int

    public init(
        downloadParallelRangeEnabled: Bool = false,
        downloadMaxStreamsPerJob: Int = 8,
        downloadResumeTTLHours: Int = 72,
        downloadBenchEnabled: Bool = false,
        downloadMaxConnectionsPerHost: Int = 16,
        hlsAdaptiveConcurrencyEnabled: Bool = true,
        hlsLuluProbeUpEnabled: Bool = true,
        hlsLuluMaxWorkers: Int = 2,
        hlsSegmentWorkers: Int = 0,
        hlsVidaraURLSessionEnabled: Bool = false,
        hlsPmvhavenURLSessionEnabled: Bool = false,
        downloadYtDlpFragments: Int = 8
    ) {
        self.downloadParallelRangeEnabled = downloadParallelRangeEnabled
        self.downloadMaxStreamsPerJob = max(1, min(downloadMaxStreamsPerJob, 8))
        self.downloadResumeTTLHours = max(1, min(downloadResumeTTLHours, 24 * 30))
        self.downloadBenchEnabled = downloadBenchEnabled
        self.downloadMaxConnectionsPerHost = max(0, min(downloadMaxConnectionsPerHost, 64))
        self.hlsAdaptiveConcurrencyEnabled = hlsAdaptiveConcurrencyEnabled
        self.hlsLuluProbeUpEnabled = hlsLuluProbeUpEnabled
        self.hlsLuluMaxWorkers = max(1, min(hlsLuluMaxWorkers, 4))
        self.hlsSegmentWorkers = max(0, min(hlsSegmentWorkers, 8))
        self.hlsVidaraURLSessionEnabled = hlsVidaraURLSessionEnabled
        self.hlsPmvhavenURLSessionEnabled = hlsPmvhavenURLSessionEnabled
        self.downloadYtDlpFragments = max(1, min(downloadYtDlpFragments, 16))
    }

    public static let `default` = AgentConfiguration()

    public static let fileURL = AgentPaths.agentConfiguration

    // Decoded field-by-field with `decodeIfPresent` so existing `agent_config.json` files that
    // predate the newer keys keep loading instead of resetting to `.default` (which would flip
    // `downloadParallelRangeEnabled` back off).
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            downloadParallelRangeEnabled: try container.decodeIfPresent(Bool.self, forKey: .downloadParallelRangeEnabled) ?? false,
            downloadMaxStreamsPerJob: try container.decodeIfPresent(Int.self, forKey: .downloadMaxStreamsPerJob) ?? 8,
            downloadResumeTTLHours: try container.decodeIfPresent(Int.self, forKey: .downloadResumeTTLHours) ?? 72,
            downloadBenchEnabled: try container.decodeIfPresent(Bool.self, forKey: .downloadBenchEnabled) ?? false,
            downloadMaxConnectionsPerHost: try container.decodeIfPresent(Int.self, forKey: .downloadMaxConnectionsPerHost) ?? 16,
            hlsAdaptiveConcurrencyEnabled: try container.decodeIfPresent(Bool.self, forKey: .hlsAdaptiveConcurrencyEnabled) ?? true,
            hlsLuluProbeUpEnabled: try container.decodeIfPresent(Bool.self, forKey: .hlsLuluProbeUpEnabled) ?? true,
            hlsLuluMaxWorkers: try container.decodeIfPresent(Int.self, forKey: .hlsLuluMaxWorkers) ?? 2,
            hlsSegmentWorkers: try container.decodeIfPresent(Int.self, forKey: .hlsSegmentWorkers) ?? 0,
            hlsVidaraURLSessionEnabled: try container.decodeIfPresent(Bool.self, forKey: .hlsVidaraURLSessionEnabled) ?? false,
            hlsPmvhavenURLSessionEnabled: try container.decodeIfPresent(Bool.self, forKey: .hlsPmvhavenURLSessionEnabled) ?? false,
            downloadYtDlpFragments: try container.decodeIfPresent(Int.self, forKey: .downloadYtDlpFragments) ?? 8
        )
    }

    public func write(to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try AgentPaths.prepare()
        try data.write(to: url, options: .atomic)
    }

    public static func load(from url: URL = AgentPaths.agentConfiguration) -> AgentConfiguration {
        guard let data = try? Data(contentsOf: url) else { return .default }
        return (try? JSONDecoder().decode(AgentConfiguration.self, from: data)) ?? .default
    }

    public func merged(with override: AgentConfiguration?) -> AgentConfiguration {
        guard let override else { return self }
        return AgentConfiguration(
            downloadParallelRangeEnabled: override.downloadParallelRangeEnabled,
            downloadMaxStreamsPerJob: override.downloadMaxStreamsPerJob,
            downloadResumeTTLHours: override.downloadResumeTTLHours,
            downloadBenchEnabled: override.downloadBenchEnabled,
            downloadMaxConnectionsPerHost: override.downloadMaxConnectionsPerHost,
            hlsAdaptiveConcurrencyEnabled: override.hlsAdaptiveConcurrencyEnabled,
            hlsLuluProbeUpEnabled: override.hlsLuluProbeUpEnabled,
            hlsLuluMaxWorkers: override.hlsLuluMaxWorkers,
            hlsSegmentWorkers: override.hlsSegmentWorkers,
            hlsVidaraURLSessionEnabled: override.hlsVidaraURLSessionEnabled,
            hlsPmvhavenURLSessionEnabled: override.hlsPmvhavenURLSessionEnabled,
            downloadYtDlpFragments: override.downloadYtDlpFragments
        )
    }
}
