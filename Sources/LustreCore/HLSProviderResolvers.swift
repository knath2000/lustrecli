import Foundation

extension StaticProviderResolver {
    func resolveVidara(url: URL) async throws -> ProviderResolution {
        guard let code = fileCode(url, prefixes: ["v", "e", "d"]) else { throw ProviderResolverError.invalidURL }
        let api = URL(string: "https://vidara.so/api/stream")!
        let headers = providerHeaders(referer: "https://vidara.so/")
        var apiHeaders = headers
        apiHeaders["Content-Type"] = "application/json"
        let body = try JSONSerialization.data(withJSONObject: ["filecode": code, "device": "web"], options: [.sortedKeys])
        let response = try await checkedRequest(ProviderHTTPRequest(url: api, method: "POST", headers: apiHeaders, body: body))
        guard isExactHost(response.finalURL.host, domains: ["vidara.so"]),
              let data = response.body.data(using: .utf8),
              let info = try? JSONDecoder().decode(VidaraInfo.self, from: data),
              let stream = info.streamingURL.flatMap(URL.init(string:)),
              stream.scheme?.lowercased() == "https",
              URLSafetyPolicy.isAllowed(stream) else { throw ProviderResolverError.noMediaFound }
        let qualities = try await hlsQualities(master: stream, headers: headers, method: "Vidara API + HLS")
        return ProviderResolution(
            sourcePageURL: url, provider: .vidara, title: info.title,
            thumbnailURL: info.thumbnail.flatMap(URL.init(string:)), qualities: qualities,
            trace: ["Resolved Vidara filecode through its JSON API.", "Parsed \(qualities.count) HLS quality option\(qualities.count == 1 ? "" : "s")."]
        )
    }

    func resolveLulu(url: URL) async throws -> ProviderResolution {
        guard let code = luluFileCode(url) else { throw ProviderResolverError.invalidURL }
        var lastError: Error = ProviderResolverError.noMediaFound
        for host in Self.luluStreamPageHosts(from: url) {
            do {
                return try await resolveLulu(code: code, host: host)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ProviderResolverError {
                // A browser challenge on one host is authoritative for the provider.
                if case .cloudflareChallenge = error { throw error }
                lastError = error
            } catch {
                // Network/DNS failure (e.g. a retired legacy host) — try the next host.
                lastError = error
            }
        }
        throw lastError
    }

    private func resolveLulu(code: String, host: String) async throws -> ProviderResolution {
        let base = "https://\(host)"
        let wrapper = URL(string: "\(base)/d/\(code)")!
        let embed = URL(string: "\(base)/e/\(code)")!
        let wrapperPage = try await checkedRequest(ProviderHTTPRequest(url: wrapper, headers: providerHeaders(referer: base)))
        guard StaticProviderResolver.isLuluStreamHost(wrapperPage.finalURL.host) else {
            throw ProviderResolverError.invalidURL
        }
        let embedPage = try await checkedRequest(ProviderHTTPRequest(url: embed, headers: providerHeaders(referer: base)))
        guard StaticProviderResolver.isLuluStreamHost(embedPage.finalURL.host),
              let raw = luluM3U8(embedPage.body),
              let master = URL(string: raw, relativeTo: embedPage.finalURL)?.absoluteURL,
              master.scheme?.lowercased() == "https",
              URLSafetyPolicy.isAllowed(master) else { throw ProviderResolverError.noMediaFound }
        // The LuluStream CDN rejects requests that carry an `Accept-Language` header (verified:
        // the variant playlist and segments return HTTP 403 for both ffmpeg and curl when it is
        // present, and 200 when it is absent). Keep the media request to the browser UA + referer
        // (+ accept) only, matching the app's native extractor.
        let mediaHeaders = [
            "User-Agent": NetworkConstants.chromeUserAgent,
            "Referer": embedPage.finalURL.absoluteString,
            "Accept": "*/*"
        ]
        let qualities = try await hlsQualities(master: master, headers: mediaHeaders, method: "Lulu packed player + HLS")
        return ProviderResolution(
            sourcePageURL: embed, provider: .luluStream,
            title: luluTitle(wrapperPage.body),
            thumbnailURL: luluThumbnail(wrapperPage.body).flatMap(URL.init(string:)),
            qualities: qualities,
            trace: ["Resolved Lulu wrapper metadata and embed player.", "Parsed \(qualities.count) HLS quality option\(qualities.count == 1 ? "" : "s")."]
        )
    }

    /// LuluStream serves a static `<title>Loading...</title>` and sets the real title from
    /// JavaScript, so prefer a `document.title = "..."` assignment (decoding `\uXXXX` escapes).
    private func luluTitle(_ html: String) -> String {
        if let assigned = htmlValue(#"document\.title\s*=\s*["'](.+?)["']\s*;"#, html), !assigned.isEmpty {
            return luluCleanTitle(assigned)
        }
        if let raw = htmlValue(#"<title[^>]*>(.*?)</title>"#, html),
           !raw.isEmpty, raw.lowercased() != "loading..." {
            return luluCleanTitle(raw)
        }
        return "LuluStream Video"
    }

    private func luluCleanTitle(_ value: String) -> String {
        var title = luluDecodeUnicodeEscapes(value).trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" - Lulustream.mp4", " - Lulustream", ".mp4"]
        where title.lowercased().hasSuffix(suffix.lowercased()) {
            title = String(title.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            break
        }
        return title.isEmpty ? "LuluStream Video" : title
    }

    private func luluDecodeUnicodeEscapes(_ value: String) -> String {
        guard value.contains("\\u") else { return value }
        guard let regex = try? NSRegularExpression(pattern: #"\\u([0-9a-fA-F]{4})"#) else { return value }
        var result = value
        let matches = regex.matches(in: value, range: NSRange(value.startIndex..., in: value))
        for match in matches.reversed() {
            guard let full = Range(match.range, in: result),
                  let hex = Range(match.range(at: 1), in: result),
                  let code = UInt32(result[hex], radix: 16),
                  let scalar = Unicode.Scalar(code) else { continue }
            result.replaceSubrange(full, with: String(Character(scalar)))
        }
        return result
    }

    /// LuluStream pages rarely expose `og:image`; fall back to their CDN thumbnail.
    private func luluThumbnail(_ html: String) -> String? {
        let patterns = [
            #"<meta[^>]+property=["']og:image["'][^>]+content=["']([^"']+)["']"#,
            #"<meta[^>]+content=["']([^"']+)["'][^>]+property=["']og:image["']"#,
            #"(https?://img\.(?:lulustream\.co|lulucdn\.com)/[^"'\s<]+\.jpg)"#
        ]
        for pattern in patterns {
            if let value = htmlValue(pattern, html), !value.isEmpty { return value }
        }
        return nil
    }

    func resolveStreamCash(url: URL) async throws -> ProviderResolution {
        let pageHeaders = [
            "User-Agent": NetworkConstants.chromeUserAgent,
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
        ]
        let page = try await checkedRequest(ProviderHTTPRequest(url: url, headers: pageHeaders))
        guard isExactHost(page.finalURL.host, domains: ["streamcash.to"]) else {
            throw ProviderResolverError.invalidURL
        }
        guard let encoded = htmlValue(#"__PCr\s*=\s*['"]([^'"]+)['"]"#, page.body),
              let data = Self.decodeStreamCashBase64(encoded),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let source = object["src"] as? String,
              let master = URL(string: source, relativeTo: page.finalURL)?.absoluteURL,
              master.scheme?.lowercased() == "https",
              URLSafetyPolicy.isAllowed(master) else {
            throw ProviderResolverError.noMediaFound
        }
        // StreamCash serves the playlist/segments without a referer; keep UA + referer anyway.
        let headers = [
            "User-Agent": NetworkConstants.chromeUserAgent,
            "Referer": url.absoluteString,
            "Accept": "*/*"
        ]
        let qualities: [ResolvedQuality]
        if master.pathExtension.lowercased() == "m3u8" {
            qualities = try await hlsQualities(master: master, headers: headers, method: "StreamCash player config + HLS")
        } else {
            qualities = [ResolvedQuality(label: "Video", url: master, headers: headers, resolutionMethod: "StreamCash player config", mediaKind: .direct)]
        }
        let title = htmlValue(#"<title[^>]*>(.*?)</title>"#, page.body)?
            .replacingOccurrences(of: #"\s+(?:[|—-]\s*)?StreamCash.*$"#, with: "", options: [.regularExpression, .caseInsensitive])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return ProviderResolution(
            sourcePageURL: url, provider: .streamCash,
            title: (title?.isEmpty == false) ? title : "StreamCash Video",
            thumbnailURL: htmlValue(#"<meta[^>]+property=["']og:image["'][^>]+content=["']([^"']+)["']"#, page.body).flatMap(URL.init(string:)),
            qualities: qualities,
            trace: ["Resolved StreamCash player config.", "Parsed \(qualities.count) HLS quality option\(qualities.count == 1 ? "" : "s")."]
        )
    }

    static func decodeStreamCashBase64(_ value: String) -> Data? {
        var normalized = value
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder != 0 { normalized += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: normalized)
    }

    private func hlsQualities(master: URL, headers: [String: String], method: String) async throws -> [ResolvedQuality] {
        let page = try await checkedRequest(ProviderHTTPRequest(url: master, headers: headers))
        guard page.finalURL.scheme?.lowercased() == "https" else { throw ProviderResolverError.invalidURL }
        var values: [(Int, ResolvedQuality)] = []
        let lines = page.body.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        for index in lines.indices where lines[index].hasPrefix("#EXT-X-STREAM-INF") {
            guard index + 1 < lines.count,
                  let url = URL(string: lines[index + 1], relativeTo: page.finalURL)?.absoluteURL,
                  url.scheme?.lowercased() == "https", URLSafetyPolicy.isAllowed(url) else { continue }
            let height = htmlValue(#"RESOLUTION=\d+x(\d+)"#, lines[index]).flatMap(Int.init) ?? 0
            values.append((height, ResolvedQuality(
                label: height > 0 ? "\(height)p" : "stream", url: url, headers: headers,
                resolutionMethod: method, mediaKind: .hls
            )))
        }
        var seen = Set<URL>()
        let sorted = values.sorted { $0.0 > $1.0 }.compactMap { seen.insert($0.1.url).inserted ? $0.1 : nil }
        if !sorted.isEmpty { return sorted }
        return [ResolvedQuality(label: "master", url: page.finalURL, headers: headers, resolutionMethod: method, mediaKind: .hls)]
    }

    private func providerHeaders(referer: String) -> [String: String] {
        ["User-Agent": NetworkConstants.chromeUserAgent, "Referer": referer, "Accept": "*/*", "Accept-Language": "en-US,en;q=0.9"]
    }

    private func fileCode(_ url: URL, prefixes: Set<String>) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard parts.count == 2, prefixes.contains(parts[0]), safeCode(parts[1]) else { return nil }
        return parts[1]
    }

    private func luluFileCode(_ url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        let candidate: String?
        if parts.count >= 2, ["d", "e", "w"].contains(parts[parts.count - 2]) {
            candidate = parts.last
        } else {
            candidate = parts.last?.split(separator: ".").first.map(String.init)
        }
        guard let candidate, safeCode(candidate) else { return nil }
        return candidate
    }

    private func safeCode(_ value: String) -> Bool {
        !value.isEmpty && value.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
    }

    private func luluM3U8(_ html: String) -> String? {
        if let direct = htmlValue(#"["'](https://[^"'\\\s]+\.m3u8[^"'\\\s]*)["']"#, html) { return direct }
        guard let packed = extractPackedBlock(html) else { return nil }
        return unpackPacker(packed).flatMap { htmlValue(#"["'](https://[^"'\\\s]+\.m3u8[^"'\\\s]*)["']"#, $0) }
    }

    private func extractPackedBlock(_ html: String) -> String? {
        // Pages can contain unrelated `eval(...)` calls before the player config (LuluStream
        // injects `eval('debugger;')`), so anchor on the p.a.c.k.e.r `eval(function` signature.
        guard let start = html.range(of: "eval(function") ?? html.range(of: "eval(") else { return nil }
        let open = html.index(start.lowerBound, offsetBy: 4)
        var depth = 1
        var quote: Character?
        var escaped = false
        var index = html.index(after: open)
        while index < html.endIndex {
            let character = html[index]
            if escaped {
                escaped = false
            } else if character == "\\" && quote != nil {
                escaped = true
            } else if character == "'" || character == "\"" {
                quote = quote == nil ? character : (quote == character ? nil : quote)
            } else if quote == nil && character == "(" {
                depth += 1
            } else if quote == nil && character == ")" {
                depth -= 1
                if depth == 0 { return String(html[html.index(after: open)..<index]) }
            }
            index = html.index(after: index)
        }
        return nil
    }

    private func unpackPacker(_ packed: String) -> String? {
        let value = packed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let function = value.range(of: "function") else { return nil }
        var depth = 0
        var foundOpeningBrace = false
        var quote: Character?
        var escaped = false
        var index = function.lowerBound
        while index < value.endIndex {
            let character = value[index]
            if escaped {
                escaped = false
            } else if character == "\\" && quote != nil {
                escaped = true
            } else if character == "'" || character == "\"" {
                quote = quote == nil ? character : (quote == character ? nil : quote)
            } else if quote == nil && character == "{" {
                foundOpeningBrace = true
                depth += 1
            } else if quote == nil && character == "}" {
                depth -= 1
                if foundOpeningBrace && depth == 0 {
                    return parsePackerArgs(String(value[value.index(after: index)...]))
                }
            }
            index = value.index(after: index)
        }
        return nil
    }

    private func parsePackerArgs(_ arguments: String) -> String? {
        guard let open = arguments.firstIndex(of: "(") else { return nil }
        var depth = 1
        var quote: Character?
        var escaped = false
        var index = arguments.index(after: open)
        var content = ""
        while index < arguments.endIndex && depth > 0 {
            let character = arguments[index]
            if escaped {
                escaped = false
            } else if character == "\\" && quote != nil {
                escaped = true
            } else if character == "'" || character == "\"" {
                quote = quote == nil ? character : (quote == character ? nil : quote)
            } else if quote == nil && character == "(" {
                depth += 1
            } else if quote == nil && character == ")" {
                depth -= 1
            }
            if depth > 0 { content.append(character) }
            index = arguments.index(after: index)
        }

        let parts = splitArgs(content)
        guard parts.count >= 4,
              let payload = javascriptString(parts[0]),
              let base = Int(parts[1].trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "'\"")))),
              let count = Int(parts[2].trimmingCharacters(in: .whitespacesAndNewlines)),
              let dictionary = javascriptString(String(parts[3].prefix(upTo: parts[3].range(of: ".split")?.lowerBound ?? parts[3].endIndex))) else {
            return nil
        }
        return decode(payload: payload, base: base, count: count, dictionary: dictionary)
    }

    private func splitArgs(_ value: String) -> [String] {
        var parts: [String] = []
        var current = ""
        var depth = 0
        var quote: Character?
        var escaped = false
        for character in value {
            if escaped {
                escaped = false
            } else if character == "\\" && quote != nil {
                escaped = true
            } else if character == "'" || character == "\"" {
                quote = quote == nil ? character : (quote == character ? nil : quote)
            } else if quote == nil && character == "(" {
                depth += 1
            } else if quote == nil && character == ")" {
                depth -= 1
            } else if quote == nil && depth == 0 && character == "," {
                parts.append(current)
                current = ""
                continue
            }
            current.append(character)
        }
        if !current.isEmpty { parts.append(current) }
        return parts
    }

    private func javascriptString(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let quote = trimmed.first, quote == "'" || quote == "\"" else { return nil }
        var result = ""
        var escaped = false
        for character in trimmed.dropFirst() {
            if escaped {
                switch character {
                case "n": result.append("\n")
                case "r": result.append("\r")
                case "t": result.append("\t")
                default: result.append(character)
                }
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == quote {
                return result
            } else {
                result.append(character)
            }
        }
        return nil
    }

    private func decode(payload: String, base: Int, count: Int, dictionary: String) -> String? {
        guard (2...62).contains(base), count >= 0 else { return nil }
        let keys = dictionary.components(separatedBy: "|")
        var output = payload
        guard count > 0 else { return output }
        for index in stride(from: count - 1, through: 0, by: -1)
        where index < keys.count && !keys[index].isEmpty {
            let token = NSRegularExpression.escapedPattern(for: baseEncode(index, base: base))
            output = output.replacingOccurrences(
                of: #"\b\#(token)\b"#,
                with: keys[index],
                options: .regularExpression
            )
        }
        return output
    }

    private func baseEncode(_ value: Int, base: Int) -> String {
        let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
        guard value >= base else { return String(alphabet[value]) }
        return baseEncode(value / base, base: base) + String(alphabet[value % base])
    }

    private func htmlValue(_ pattern: String, _ value: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
              let range = Range(match.range(at: 1), in: value) else { return nil }
        return String(value[range]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct VidaraInfo: Decodable {
    let streamingURL: String?
    let title: String?
    let thumbnail: String?

    enum CodingKeys: String, CodingKey {
        case streamingURL = "streaming_url"
        case title, thumbnail
    }
}
