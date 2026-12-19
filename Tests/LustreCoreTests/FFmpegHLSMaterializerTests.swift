import XCTest
@testable import LustreCore
@testable import LustreAgent

final class FFmpegHLSMaterializerTests: XCTestCase {
    func testArgumentsBuildSortedCRLFTerminatedHeaders() throws {
        let quality = ResolvedQuality(
            label: "720p",
            url: URL(string: "https://media.example/master.m3u8?token=signed")!,
            headers: ["User-Agent": "Fixture", "Referer": "https://embed.example/e/code"],
            resolutionMethod: "fixture",
            mediaKind: .hls
        )
        let partial = URL(fileURLWithPath: "/tmp/fixture.mp4.part")

        let arguments = try FFmpegHLSMaterializer.arguments(for: quality, partial: partial)

        let headersIndex = try XCTUnwrap(arguments.firstIndex(of: "-headers"))
        XCTAssertEqual(
            arguments[headersIndex + 1],
            "Referer: https://embed.example/e/code\r\nUser-Agent: Fixture\r\n"
        )
        XCTAssertEqual(arguments.suffix(2), ["mp4", partial.path])
        XCTAssertTrue(arguments.contains("-progress"))
        XCTAssertTrue(arguments.contains("-reconnect"))
        XCTAssertTrue(arguments.contains("-rw_timeout"))
        XCTAssertFalse(arguments.contains("+faststart"))

        // A VOD HLS manifest must not be treated as a live stream: `-reconnect_streamed 1`
        // reconnects forever at the manifest EOF and prevents segment downloads.
        let reconnectStreamedIndex = try XCTUnwrap(arguments.firstIndex(of: "-reconnect_streamed"))
        XCTAssertEqual(arguments[reconnectStreamedIndex + 1], "0")
    }

    func testVidaraAllowsObfuscatedSegmentsWithoutRelaxingOtherProviders() throws {
        let quality = ResolvedQuality(
            label: "720p",
            url: URL(string: "https://media.example/index_1280x720.m3u8")!,
            headers: ["Referer": "https://vidara.so/"],
            resolutionMethod: "Vidara API + HLS",
            mediaKind: .hls
        )
        let partial = URL(fileURLWithPath: "/tmp/fixture.mp4.part")

        let vidara = try FFmpegHLSMaterializer.arguments(for: quality, partial: partial, provider: .vidara)
        let allowedIndex = try XCTUnwrap(vidara.firstIndex(of: "-allowed_segment_extensions"))
        let allowedSegments = vidara[allowedIndex + 1].split(separator: ",")
        XCTAssertTrue(allowedSegments.contains("woff"))
        XCTAssertTrue(allowedSegments.contains("woff2"))
        let pickyIndex = try XCTUnwrap(vidara.firstIndex(of: "-extension_picky"))
        XCTAssertEqual(vidara[pickyIndex + 1], "0")

        let lulu = try FFmpegHLSMaterializer.arguments(for: quality, partial: partial, provider: .luluStream)
        XCTAssertFalse(lulu.contains("-allowed_segment_extensions"))
        XCTAssertFalse(lulu.contains("-extension_picky"))

        // Bare direct HLS links on the 97bf1 CDN use the same `.woff` MPEG-TS aliases.
        let direct = try FFmpegHLSMaterializer.arguments(for: quality, partial: partial, provider: .direct)
        let directAllowedIndex = try XCTUnwrap(direct.firstIndex(of: "-allowed_segment_extensions"))
        XCTAssertTrue(direct[directAllowedIndex + 1].split(separator: ",").contains("woff"))
        let directPickyIndex = try XCTUnwrap(direct.firstIndex(of: "-extension_picky"))
        XCTAssertEqual(direct[directPickyIndex + 1], "0")
    }

    func testVidaraDoesNotUseStreamReconnectForVODPlaylists() throws {
        let quality = ResolvedQuality(
            label: "720p",
            url: URL(string: "https://media.example/index_1280x720.m3u8")!,
            headers: ["Referer": "https://vidara.so/"],
            resolutionMethod: "Vidara API + HLS",
            mediaKind: .hls
        )

        let arguments = try FFmpegHLSMaterializer.arguments(
            for: quality,
            partial: URL(fileURLWithPath: "/tmp/fixture.mp4.part"),
            provider: .vidara
        )

        let reconnectStreamedIndex = try XCTUnwrap(arguments.firstIndex(of: "-reconnect_streamed"))
        XCTAssertEqual(arguments[reconnectStreamedIndex + 1], "0")
        XCTAssertTrue(arguments.contains("-reconnect"))
    }

    func testArgumentsRejectHeaderCRLFInjection() {
        let quality = ResolvedQuality(
            label: "HLS",
            url: URL(string: "https://media.example/master.m3u8")!,
            headers: ["Referer": "https://embed.example/\r\nX-Injected: yes"],
            resolutionMethod: "fixture",
            mediaKind: .hls
        )

        XCTAssertThrowsError(try FFmpegHLSMaterializer.arguments(
            for: quality,
            partial: URL(fileURLWithPath: "/tmp/fixture.part")
        ))
    }

    func testCancellationTerminatesProcessWithoutFFmpeg() async throws {
        let task = Task {
            try await FFmpegHLSMaterializer.runProcess(
                executable: URL(fileURLWithPath: "/usr/bin/yes"),
                arguments: [],
                timeout: 60
            )
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testStalledProcessIsTerminated() async throws {
        do {
            _ = try await FFmpegHLSMaterializer.runProcess(
                executable: URL(fileURLWithPath: "/bin/sh"),
                arguments: ["-c", "sleep 5"],
                timeout: 10,
                stallTimeout: 0.2,
                onProgress: { _ in }
            )
            XCTFail("Expected stalled transfer")
        } catch HLSMaterializationError.stalled {
        } catch {
            XCTFail("Expected stalled transfer, got \(error)")
        }
    }
}
