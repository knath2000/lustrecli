import Foundation
import CommonCrypto
import LustreCore
import Darwin

/// Downloads HLS playlists, keys, and segments with `URLSession`, decrypts AES-128 segments in
/// process, then concatenates/remuxes with ffmpeg on local files only.
///
/// This mirrors the app's `HLSDownloader` LuluStream path. Some provider CDNs (notably LuluStream's
/// `*.tnmr.org`) accept Apple's URLSession TLS/HTTP fingerprint but reject ffmpeg's with
/// `403 Forbidden`, and rate-limit concurrent segment requests (`429`). LuluStream therefore stays
/// sequential; StreamCash uses a small bounded segment fan-out. ffmpeg never touches the network
/// for these providers.
enum URLSessionHLSMaterializer {
    private struct Segment: Sendable {
        let url: URL
        let keyIndex: Int?
        let ivHex: String?
        let sequence: Int
    }

    private static func log(_ message: String) { fputs("URLSessionHLS: \(message)\n", stderr) }

    /// LuluStream's `*.tnmr.org` CDN returns 429 for concurrent segment fetches, so it starts
    /// sequential. StreamCash tolerates a small fan-out and benefits from it. The global
    /// `hls.segmentWorkers` override replaces the provider default when non-zero.
    private static func baseConcurrency(for resolution: ProviderResolution, configuration: AgentConfiguration) -> Int {
        if configuration.hlsSegmentWorkers > 0 {
            return configuration.hlsSegmentWorkers
        }
        switch resolution.provider {
        case .streamCash:
            return 3
        case .luluStream:
            return 1
        case .eporner:
            return 3
        default:
            return 2
        }
    }

    /// LuluStream can opt into a single upward probe (1 -> `hls.luluMaxWorkers`). Every other
    /// provider uses its base as the maximum and relies on the down-only adaptive controller.
    private static func maxConcurrency(for resolution: ProviderResolution, base: Int, configuration: AgentConfiguration) -> Int {
        guard resolution.provider == .luluStream, configuration.hlsLuluProbeUpEnabled else {
            return base
        }
        return max(base, configuration.hlsLuluMaxWorkers)
    }

    static func materialize(
        resolution: ProviderResolution,
        quality: ResolvedQuality,
        directory: URL,
        onProgress: @escaping @Sendable (DownloadProgress) async -> Void
    ) async throws -> URL {
        guard quality.mediaKind == .hls, URLSafetyPolicy.isAllowed(quality.url) else {
            throw HLSMaterializationError.invalidURL
        }
        let executable = try FFmpegHLSMaterializer.ffmpegExecutable()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let work = directory.appendingPathComponent(".lustre-hls-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let headers = quality.headers.filter { !$0.key.isEmpty && !$0.value.isEmpty }

        // (1) Fetch the media playlist (resolving a master playlist if needed).
        let (variantURL, variantText) = try await resolveVariant(quality.url, headers: headers)
        log("playlist bytes=\(variantText.utf8.count) base=\(variantURL.absoluteString.prefix(70))")

        // (2) Parse segments + keys.
        let parsed = try parsePlaylist(variantText, base: variantURL)
        guard !parsed.segments.isEmpty else { throw HLSMaterializationError.failed }
        let configuration = AgentConfiguration.load()
        let baseWorkers = baseConcurrency(for: resolution, configuration: configuration)
        let maxWorkers = maxConcurrency(for: resolution, base: baseWorkers, configuration: configuration)
        let probeUp = maxWorkers > baseWorkers
        log("segments=\(parsed.segments.count) keys=\(parsed.keyURLs.count) encrypted=\(parsed.isEncrypted) workers=\(baseWorkers)\(probeUp ? " probeUpTo=\(maxWorkers)" : "")")

        // (3) Download keys.
        var keys: [Data] = []
        for (index, keyURL) in parsed.keyURLs.enumerated() {
            let data = try await fetch(keyURL, headers: headers, kind: "HLS key", minimumBytes: 16)
            keys.append(data)
            log("downloaded key \(index) (\(data.count) bytes)")
        }
        let segmentKeys = keys

        // (4) Download and decrypt segments with bounded concurrency. Workers start at the
        // provider's base fan-out but the adaptive controller drops to a single worker the first
        // time the CDN rate-limits us (429/403), so an over-eager fan-out self-heals instead of
        // failing the download. LuluStream starts at 1 and may probe a second worker once; a
        // 429/403 permanently cancels that probe. The shared host governor keeps the aggregate
        // socket count across jobs within `downloadMaxConnectionsPerHost`.
        let totalSegments = parsed.segments.count
        let started = Date()
        let queue = SegmentQueue(count: totalSegments)
        let progress = SegmentProgressBox(startedAt: started)
        let adaptiveEnabled = configuration.hlsAdaptiveConcurrencyEnabled
        await HostConnectionGovernor.shared.setLimit(configuration.downloadMaxConnectionsPerHost)
        let controller = AdaptiveConcurrencyController(
            initialLimit: baseWorkers,
            maxLimit: maxWorkers,
            probeUpAfterSegments: probeUp ? 3 : nil
        )
        let spawnWorkers = adaptiveEnabled ? maxWorkers : baseWorkers
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<min(spawnWorkers, totalSegments) {
                group.addTask {
                    while true {
                        if adaptiveEnabled {
                            guard await controller.acquire() else {
                                // While an upward probe is still pending, keep this surplus
                                // worker parked instead of retiring so it can take the extra
                                // slot when the controller raises the limit.
                                if await controller.isProbingUp, queue.hasRemaining {
                                    try? await Task.sleep(nanoseconds: 50_000_000)
                                    continue
                                }
                                break
                            }
                        }
                        guard let index = queue.next() else {
                            if adaptiveEnabled { await controller.release() }
                            break
                        }
                        let rateLimit: @Sendable () async -> Void = {
                            guard adaptiveEnabled, await controller.recordRateLimit() else { return }
                            let limit = await controller.currentLimit
                            log("CDN rate limited (429/403); reducing HLS workers to \(limit)")
                        }
                        do {
                            let bytes = try await downloadSegment(
                                index: index,
                                segment: parsed.segments[index],
                                parsed: parsed,
                                segmentKeys: segmentKeys,
                                headers: headers,
                                work: work,
                                onRateLimit: adaptiveEnabled ? rateLimit : nil
                            )
                            let snapshot = progress.complete(bytes: Int64(bytes))
                            let completed = Double(snapshot.completed)
                            let downloaded = snapshot.bytes
                            let elapsed = max(Date().timeIntervalSince(started), 0.001)
                            let rate = Double(downloaded) / elapsed
                            let estimatedTotal = max(downloaded, Int64((Double(downloaded) / completed) * Double(totalSegments)))
                            let eta = rate > 0 ? Int((Double(max(0, estimatedTotal - downloaded)) / rate).rounded()) : nil
                            await onProgress(DownloadProgress(
                                bytesWritten: downloaded,
                                totalBytes: estimatedTotal,
                                phase: .materializing,
                                totalIsEstimated: true,
                                bytesPerSecond: rate,
                                etaSeconds: eta
                            ))
                            if adaptiveEnabled, await controller.recordSuccess() {
                                let limit = await controller.currentLimit
                                log("probe up to \(limit) HLS workers after \(snapshot.completed) successful segment\(snapshot.completed == 1 ? "" : "s")")
                            }
                            if index % 25 == 0 { log("segment \(index + 1)/\(totalSegments) (\(bytes) bytes)") }
                        } catch {
                            if adaptiveEnabled { await controller.release() }
                            throw error
                        }
                        if adaptiveEnabled { await controller.release() }
                    }
                }
            }
            try await group.waitForAll()
        }
        let downloaded = progress.snapshot().bytes
        log("downloaded \(totalSegments) segments (\(downloaded) bytes)")

        // (5) Concatenate/remux with ffmpeg on local files only.
        let segmentPaths = (0..<totalSegments).map {
            work.appendingPathComponent(String(format: "seg_%05d.ts", $0))
        }
        if parsed.isEncrypted {
            await onProgress(DownloadProgress(bytesWritten: downloaded, phase: .postProcessing, totalIsEstimated: true))
        }
        let concatFile = work.appendingPathComponent("concat.txt")
        let concatList = segmentPaths.map { "file '\($0.path)'" }.joined(separator: "\n")
        try concatList.write(to: concatFile, atomically: true, encoding: .utf8)

        let filename = FFmpegHLSMaterializer.sanitizedFilename(
            resolution.title ?? quality.url.deletingPathExtension().lastPathComponent
        )
        let destination = FFmpegHLSMaterializer.uniqueURL(
            directory.appendingPathComponent(filename).appendingPathExtension("mp4")
        )
        let partial = destination.appendingPathExtension("part")
        defer {
            if !FileManager.default.fileExists(atPath: destination.path) {
                try? FileManager.default.removeItem(at: partial)
            }
        }
        log("concatenating \(segmentPaths.count) segments")
        let status = try await FFmpegHLSMaterializer.runProcess(
            executable: executable,
            arguments: [
                "-nostdin", "-hide_banner", "-loglevel", "error",
                "-f", "concat", "-safe", "0",
                "-i", concatFile.path,
                "-c", "copy", "-movflags", "+faststart", "-f", "mp4", partial.path
            ]
        )
        log("ffmpeg status=\(status)")
        guard status == 0,
              (try? partial.resourceValues(forKeys: [.fileSizeKey]).fileSize).map({ $0 > 0 }) == true else {
            throw HLSMaterializationError.failed
        }
        try FileManager.default.moveItem(at: partial, to: destination)
        let size = Int64(try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        await onProgress(DownloadProgress(bytesWritten: size, totalBytes: size))
        return destination
    }

    // MARK: - Playlist

    private static func resolveVariant(_ url: URL, headers: [String: String]) async throws -> (URL, String) {
        let data = try await fetch(url, headers: headers, kind: "HLS playlist")
        guard let text = String(data: data, encoding: .utf8) else { throw HLSMaterializationError.failed }
        guard text.contains("#EXT-X-STREAM-INF") else { return (url, text) }

        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        var best: (height: Int, url: URL)?
        for (index, line) in lines.enumerated() where line.hasPrefix("#EXT-X-STREAM-INF") {
            guard index + 1 < lines.count, !lines[index + 1].hasPrefix("#"),
                  let variant = URL(string: lines[index + 1], relativeTo: url)?.absoluteURL,
                  URLSafetyPolicy.isAllowed(variant) else { continue }
            let height = number(pattern: #"RESOLUTION=\d+x(\d+)"#, in: line) ?? 0
            if best == nil || height > best!.height { best = (height, variant) }
        }
        guard let variant = best?.url else { return (url, text) }
        let variantData = try await fetch(variant, headers: headers, kind: "HLS playlist")
        guard let variantText = String(data: variantData, encoding: .utf8) else { throw HLSMaterializationError.failed }
        return (variant, variantText)
    }

    private struct ParsedPlaylist: Sendable {
        let segments: [Segment]
        let keyURLs: [URL]
        let isEncrypted: Bool
    }

    private static func parsePlaylist(_ text: String, base: URL) throws -> ParsedPlaylist {
        var segments: [Segment] = []
        var keyURLs: [URL] = []
        var keyIndexByURL: [String: Int] = [:]
        var currentKey: Int?
        var currentIV: String?
        var mediaSequence = 0
        var ordinal = 0
        var encrypted = false

        for rawLine in text.split(whereSeparator: \.isNewline).map(String.init) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if line.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                mediaSequence = Int(line.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count)) ?? 0
            } else if line.hasPrefix("#EXT-X-KEY:") {
                // METHOD is an unquoted enum (e.g. METHOD=AES-128); URI/IV are quoted.
                if line.range(of: #"METHOD\s*=\s*NONE"#, options: [.regularExpression, .caseInsensitive]) != nil {
                    currentKey = nil
                    currentIV = nil
                    continue
                }
                guard let uri = attribute("URI", in: line),
                      let keyURL = URL(string: uri, relativeTo: base)?.absoluteURL,
                      URLSafetyPolicy.isAllowed(keyURL) else {
                    throw HLSMaterializationError.failed
                }
                encrypted = true
                if let existing = keyIndexByURL[keyURL.absoluteString] {
                    currentKey = existing
                } else {
                    let index = keyURLs.count
                    keyURLs.append(keyURL)
                    keyIndexByURL[keyURL.absoluteString] = index
                    currentKey = index
                }
                currentIV = attribute("IV", in: line)
            } else if line.hasPrefix("#") {
                continue
            } else {
                guard let url = URL(string: line, relativeTo: base)?.absoluteURL,
                      URLSafetyPolicy.isAllowed(url) else {
                    throw HLSMaterializationError.invalidURL
                }
                segments.append(Segment(
                    url: url,
                    keyIndex: currentKey,
                    ivHex: currentIV,
                    sequence: mediaSequence + ordinal
                ))
                ordinal += 1
            }
        }
        return ParsedPlaylist(segments: segments, keyURLs: keyURLs, isEncrypted: encrypted)
    }

    private static func attribute(_ name: String, in line: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: name + #"\s*=\s*"([^"]*)""#, options: .caseInsensitive),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line) else { return nil }
        return String(line[range])
    }

    private static func number(pattern: String, in text: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return Int(text[range])
    }

    // MARK: - Networking

    /// Fetches, optionally decrypts, and writes a single segment. The host governor is held only
    /// around the network fetch so slower local decryption does not consume a connection slot.
    private static func downloadSegment(
        index: Int,
        segment: Segment,
        parsed: ParsedPlaylist,
        segmentKeys: [Data],
        headers: [String: String],
        work: URL,
        onRateLimit: (@Sendable () async -> Void)?
    ) async throws -> Int {
        let host = segment.url.host ?? ""
        await HostConnectionGovernor.shared.acquire(host: host)
        let encrypted: Data
        do {
            encrypted = try await fetch(
                segment.url,
                headers: headers,
                kind: "HLS segment",
                minimumBytes: 1024,
                disallowHTML: true,
                onRateLimit: onRateLimit
            )
        } catch {
            await HostConnectionGovernor.shared.release(host: host)
            throw error
        }
        await HostConnectionGovernor.shared.release(host: host)

        let finalData: Data
        if parsed.isEncrypted {
            guard let keyIndex = segment.keyIndex, keyIndex < segmentKeys.count else {
                throw HLSMaterializationError.failed
            }
            let iv = try ivData(segment.ivHex, sequence: segment.sequence)
            finalData = try decryptAES128CBC(data: encrypted, key: segmentKeys[keyIndex], iv: iv)
        } else {
            finalData = encrypted
        }
        let path = work.appendingPathComponent(String(format: "seg_%05d.ts", index))
        try finalData.write(to: path, options: .atomic)
        return finalData.count
    }

    private static func fetch(
        _ url: URL,
        headers: [String: String],
        kind: String,
        minimumBytes: Int? = nil,
        disallowHTML: Bool = false,
        onRateLimit: (@Sendable () async -> Void)? = nil
    ) async throws -> Data {
        var lastError: Error?
        for attempt in 1...6 {
            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = 60
                for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw HLSMaterializationError.failed }
                // 403 is retryable only for segment fetches (`onRateLimit != nil`) because a WAF
                // rejection under concurrency looks like 403; playlists/keys keep their old
                // immediate-failure behavior.
                let forbiddenUnderLoad = http.statusCode == 403 && onRateLimit != nil
                if http.statusCode == 429 || http.statusCode == 408 || forbiddenUnderLoad || (500...599).contains(http.statusCode) {
                    if http.statusCode == 429 || forbiddenUnderLoad { await onRateLimit?() }
                    let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                    let delay = min(max(retryAfter ?? Double(attempt) * 1.5, 0.5), 30)
                    log("\(kind) \(url.lastPathComponent) HTTP \(http.statusCode); retry in \(String(format: "%.1f", delay))s")
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    lastError = HLSMaterializationError.failed
                    continue
                }
                guard (200...299).contains(http.statusCode) else {
                    log("\(kind) failed \(url.absoluteString.prefix(70)) status=\(http.statusCode)")
                    throw HLSMaterializationError.failed
                }
                if disallowHTML,
                   let contentType = http.value(forHTTPHeaderField: "Content-Type")?.lowercased(),
                   contentType.contains("text/html") {
                    throw HLSMaterializationError.failed
                }
                if let minimumBytes, data.count < minimumBytes {
                    throw HLSMaterializationError.failed
                }
                return data
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if attempt < 6 { try? await Task.sleep(nanoseconds: UInt64(attempt) * 500_000_000) }
            }
        }
        throw lastError ?? HLSMaterializationError.failed
    }

    // MARK: - AES-128

    private static func ivData(_ ivHex: String?, sequence: Int) throws -> Data {
        if let ivHex, !ivHex.isEmpty {
            let stripped = ivHex.hasPrefix("0x") ? String(ivHex.dropFirst(2)) : ivHex
            guard stripped.count <= 32, stripped.count % 2 == 0 else { throw HLSMaterializationError.failed }
            var bytes = Data()
            var index = stripped.startIndex
            while index < stripped.endIndex {
                let next = stripped.index(index, offsetBy: 2)
                guard let byte = UInt8(stripped[index..<next], radix: 16) else { throw HLSMaterializationError.failed }
                bytes.append(byte)
                index = next
            }
            if bytes.count < 16 { bytes.insert(contentsOf: Array(repeating: 0, count: 16 - bytes.count), at: 0) }
            return bytes
        }
        var seq = UInt64(sequence)
        var iv = Data(count: 16)
        for i in 0..<8 {
            iv[15 - i] = UInt8(seq & 0xff)
            seq >>= 8
        }
        return iv
    }

    private static func decryptAES128CBC(data: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128, iv.count == kCCBlockSizeAES128 else {
            throw HLSMaterializationError.failed
        }
        var out = Data(count: data.count + kCCBlockSizeAES128)
        let capacity = out.count
        var length: size_t = 0
        let status = out.withUnsafeMutableBytes { outBytes in
            data.withUnsafeBytes { dataBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(0),
                            keyBytes.baseAddress,
                            kCCKeySizeAES128,
                            ivBytes.baseAddress,
                            dataBytes.baseAddress,
                            data.count,
                            outBytes.baseAddress,
                            capacity,
                            &length
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw HLSMaterializationError.failed }
        out.removeSubrange(length..<out.count)
        return out
    }
}

private final class SegmentQueue: @unchecked Sendable {
    private let lock = NSLock()
    private let count: Int
    private var nextIndex = 0

    init(count: Int) {
        self.count = count
    }

    func next() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        guard nextIndex < count else { return nil }
        let value = nextIndex
        nextIndex += 1
        return value
    }

    var hasRemaining: Bool {
        lock.lock()
        defer { lock.unlock() }
        return nextIndex < count
    }
}

private final class SegmentProgressBox: @unchecked Sendable {
    struct Snapshot {
        let bytes: Int64
        let completed: Int
    }

    private let lock = NSLock()
    private var bytes: Int64 = 0
    private var completed = 0
    let startedAt: Date

    init(startedAt: Date) {
        self.startedAt = startedAt
    }

    func complete(bytes newBytes: Int64) -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        bytes += newBytes
        completed += 1
        return Snapshot(bytes: bytes, completed: completed)
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(bytes: bytes, completed: completed)
    }
}