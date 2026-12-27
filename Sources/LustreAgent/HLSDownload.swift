import Foundation
import LustreCore

/// Turns an HLS stream into one local file, choosing the network engine each provider accepts.
enum HLSDownload {
    enum Engine: String {
        case urlSession = "URLSession"
        case ffmpeg
    }

    static func materialize(
        resolution: ProviderResolution,
        quality: ResolvedQuality,
        directory: URL,
        onProgress: @escaping @Sendable (DownloadProgress) async -> Void
    ) async throws -> URL {
        try await firstSuccess(of: engines(for: resolution.provider, configuration: .load())) { engine in
            fputs("HLS materializer: \(resolution.provider.rawValue) via \(engine.rawValue)\n", stderr)
            return switch engine {
            case .urlSession:
                try await URLSessionHLSMaterializer.materialize(resolution: resolution, quality: quality, directory: directory, onProgress: onProgress)
            case .ffmpeg:
                try await FFmpegHLSMaterializer.materialize(resolution: resolution, quality: quality, directory: directory, onProgress: onProgress)
            }
        }
    }

    /// The engines to try, in order.
    static func engines(for provider: ProviderKind, configuration: AgentConfiguration) -> [Engine] {
        switch provider {
        // LuluStream's CDN answers ffmpeg's TLS/HTTP fingerprint with 403 but accepts URLSession.
        case .luluStream, .streamCash, .eporner: [.urlSession]
        case .vidara where configuration.hlsVidaraURLSessionEnabled,
             .pmvHaven where configuration.hlsPmvhavenURLSessionEnabled: [.urlSession, .ffmpeg, .urlSession]
        default: [.ffmpeg, .urlSession]
        }
    }

    /// Runs engines until one succeeds. Cancelling stops at once instead of trying the next engine.
    static func firstSuccess(of engines: [Engine], _ run: (Engine) async throws -> URL) async throws -> URL {
        var failure: any Error = HLSMaterializationError.failed
        for engine in engines {
            do {
                return try await run(engine)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                fputs("HLS materializer: \(engine.rawValue) failed (\(error.localizedDescription))\n", stderr)
                failure = error
            }
        }
        throw failure
    }
}
