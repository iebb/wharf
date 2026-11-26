// Adapted from Telisten 78b7506 (LyricsService.swift), Copyright (c) 2026 Kitta Ltd.
/*
BSD 3-Clause License

Copyright (c) 2026, Kitta Ltd
All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are met:

1. Redistributions of source code must retain the above copyright notice, this
   list of conditions and the following disclaimer.

2. Redistributions in binary form must reproduce the above copyright notice,
   this list of conditions and the following disclaimer in the documentation
   and/or other materials provided with the distribution.

3. Neither the name of the copyright holder nor the names of its
   contributors may be used to endorse or promote products derived from
   this software without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
*/
import Foundation

struct LyricLine: Identifiable, Equatable, Sendable {
    var id: Int { sequence }
    var sequence: Int
    var time: TimeInterval?
    var text: String
}

struct TrackLyrics: Equatable, Sendable {
    var source: String
    var lines: [LyricLine]
    var isSynced: Bool

    init(contents: String, source: String) {
        let parsed = LRCParser.lines(from: contents)
        self.source = source
        lines = parsed.lines
        isSynced = parsed.isSynced
    }
}

enum LyricsLoadState: Equatable {
    case idle, loading, loaded(TrackLyrics), unavailable, instrumental, failed
}

/// The only values accepted by the public lyrics provider. Deliberately has no
/// FileRef, engine specification, stream URL, account, or location reference.
struct LyricsMetadata: Equatable, Sendable {
    var title: String
    var artist: String
    var album: String
    var duration: Double

    static func safeTag(_ text: String) -> String {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Embedded metadata only, with obvious addresses/paths refused. Never
        // replace missing metadata with a filename, chat or account label.
        guard value.count <= 512, !value.contains("://"),
              !value.hasPrefix("/"), !value.hasPrefix("\\"),
              !value.hasPrefix("~"), !value.contains("\\"),
              !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return "" }
        return value
    }
}

enum LRCParser {
    static func lines(from value: String) -> (lines: [LyricLine], isSynced: Bool) {
        let rawLines = value.replacingOccurrences(of: "\u{FEFF}", with: "").components(separatedBy: .newlines)
        let offset = rawLines.compactMap(metadataOffset).last ?? 0
        var timed: [(time: TimeInterval, order: Int, text: String)] = []

        for (order, raw) in rawLines.enumerated() {
            var remainder = raw[...]
            var timestamps: [TimeInterval] = []
            while remainder.first == "[", let close = remainder.firstIndex(of: "]") {
                let token = remainder[remainder.index(after: remainder.startIndex)..<close]
                guard let timestamp = timestamp(String(token)), timestamp.isFinite, (timestamp + offset).isFinite else { break }
                timestamps.append(max(0, timestamp + offset))
                remainder = remainder[remainder.index(after: close)...]
            }

            let text = stripEnhancedTimestamps(String(remainder))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !timestamps.isEmpty else { continue }
            timed.append(contentsOf: timestamps.map { ($0, order, text) })
        }

        if !timed.isEmpty {
            guard timed.contains(where: { !$0.text.isEmpty }) else { return ([], false) }
            let sorted = timed.sorted {
                if $0.time != $1.time { return $0.time < $1.time }
                return $0.order < $1.order
            }
            return (
                sorted.enumerated().map {
                    LyricLine(sequence: $0.offset, time: $0.element.time, text: $0.element.text)
                },
                true
            )
        }

        let plain = rawLines.compactMap { raw -> String? in
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !isMetadataLine(trimmed) else { return nil }
            let text = stripEnhancedTimestamps(trimmed)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        return (
            plain.enumerated().map { LyricLine(sequence: $0.offset, time: nil, text: $0.element) },
            false
        )
    }

    private static func timestamp(_ token: String) -> TimeInterval? {
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count == 2,
           let minutes = Double(parts[0]),
           let seconds = Double(parts[1]),
           minutes.isFinite, minutes >= 0, seconds.isFinite, (0..<60).contains(seconds) {
            return minutes * 60 + seconds
        }
        if parts.count == 3,
           let hours = Double(parts[0]),
           let minutes = Double(parts[1]),
           let seconds = Double(parts[2]),
           hours.isFinite, hours >= 0, (0..<60).contains(minutes), minutes.isFinite, minutes >= 0, seconds.isFinite, (0..<60).contains(seconds) {
            return hours * 3_600 + minutes * 60 + seconds
        }
        return nil
    }

    private static func metadataOffset(_ raw: String) -> TimeInterval? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard value.hasPrefix("[offset:"), value.hasSuffix("]") else { return nil }
        let start = value.index(value.startIndex, offsetBy: 8)
        guard let milliseconds = Double(value[start..<value.index(before: value.endIndex)]), milliseconds.isFinite else { return nil }
        return milliseconds / 1_000
    }

    private static func isMetadataLine(_ value: String) -> Bool {
        guard value.hasPrefix("["), let close = value.firstIndex(of: "]") else { return false }
        let token = value[value.index(after: value.startIndex)..<close].lowercased()
        return ["ar:", "al:", "ti:", "au:", "by:", "re:", "ve:", "length:", "offset:"].contains {
            token.hasPrefix($0)
        }
    }

    private static func stripEnhancedTimestamps(_ value: String) -> String {
        value.replacingOccurrences(
            of: #"<\d{1,3}:\d{1,2}(?:\.\d{1,3})?>"#,
            with: "",
            options: .regularExpression
        )
    }
}

enum LyricsServerConfiguration {
    static let defaultAddress = "https://lrclib.net"
    static let defaultURL = URL(string: defaultAddress)!

    static func normalizedURL(from address: String) -> URL? {
        var value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if !value.contains("://") { value = "https://\(value)" }

        guard var components = URLComponents(string: value),
              let scheme = components.scheme?.lowercased(),
              scheme == "https",
              components.host?.isEmpty == false,
              components.user == nil, components.password == nil else { return nil }
        components.scheme = scheme
        components.query = nil
        components.fragment = nil
        while components.path.count > 1, components.path.hasSuffix("/") {
            components.path.removeLast()
        }
        return components.url
    }

    static func endpoint(_ name: String, at serverURL: URL) -> URL {
        let apiURL = serverURL.lastPathComponent.lowercased() == "api"
            ? serverURL
            : serverURL.appending(path: "api", directoryHint: .isDirectory)
        return apiURL.appending(path: name)
    }
}

/// LRCLIB's documented /api/get and /api/search API, using Telisten's HTTPS
/// server normalization, request timeout, LRC parsing and matching approach.
/// Filename/title swapping and keyword fallbacks are intentionally omitted:
/// Wharf only submits embedded song metadata, never filesystem or account data.
struct LRCLIBProvider: Sendable {
    enum Result: Sendable { case lyrics(TrackLyrics), instrumental, unavailable }
    private struct Response: Decodable {
        var trackName: String
        var artistName: String
        var duration: Double
        var instrumental: Bool
        var plainLyrics: String?
        var syncedLyrics: String?
    }

    let serverURL: URL

    static func request(metadata: LyricsMetadata, serverURL: URL, search: Bool = false) throws -> URLRequest {
        guard let normalized = LyricsServerConfiguration.normalizedURL(from: serverURL.absoluteString),
              !LyricsMetadata.safeTag(metadata.title).isEmpty else {
            throw URLError(.badURL)
        }
        var components = URLComponents(url: LyricsServerConfiguration.endpoint(search ? "search" : "get", at: normalized), resolvingAgainstBaseURL: false)!
        // An explicit allowlist: nothing from a FileRef or EngineSpec can reach
        // this request. /search doesn't support album or duration parameters.
        var fields = [URLQueryItem(name: "track_name", value: LyricsMetadata.safeTag(metadata.title)),
                      URLQueryItem(name: "artist_name", value: LyricsMetadata.safeTag(metadata.artist))]
        if !search {
            fields.append(URLQueryItem(name: "album_name", value: LyricsMetadata.safeTag(metadata.album)))
            if metadata.duration.isFinite, (1...3_600).contains(metadata.duration) {
                fields.append(URLQueryItem(name: "duration", value: String(Int(metadata.duration.rounded()))))
            }
        }
        components.queryItems = fields
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("Wharf/1.0 (https://github.com/iebb/wharf)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    func lyrics(for metadata: LyricsMetadata) async throws -> Result {
        // Ephemeral, cookieless requests carry no existing web credentials.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration, delegate: LyricsRedirectPolicy(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let exact = try Self.request(metadata: metadata, serverURL: serverURL)
        if let value: Response = try await fetch(exact, session: session) {
            return result(value)
        }
        try Task.checkCancellation()
        try await Task.sleep(for: .milliseconds(250))
        let search = try Self.request(metadata: metadata, serverURL: serverURL, search: true)
        let candidates: [Response] = try await fetch(search, session: session) ?? []
        let ranked = candidates.filter {
            comparable($0.trackName) == comparable(metadata.title)
                && (metadata.artist.isEmpty || comparable($0.artistName) == comparable(metadata.artist))
                && (metadata.duration <= 0 || abs($0.duration - metadata.duration) <= 8)
        }.sorted {
            let left = abs($0.duration - metadata.duration)
            let right = abs($1.duration - metadata.duration)
            if left != right { return left < right }
            return $0.syncedLyrics?.isEmpty == false && $1.syncedLyrics?.isEmpty != false
        }
        guard let match = ranked.first else { return .unavailable }
        return result(match)
    }

    private func comparable(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private func result(_ response: Response) -> Result {
        if response.instrumental { return .instrumental }
        for text in [response.syncedLyrics, response.plainLyrics].compactMap({ $0 }) {
            let lyrics = TrackLyrics(contents: text, source: serverURL.host == "lrclib.net" ? "LRCLIB" : "Lyrics server")
            if !lyrics.lines.isEmpty { return .lyrics(lyrics) }
        }
        return .unavailable
    }

    private func fetch<Value: Decodable>(_ request: URLRequest, session: URLSession) async throws -> Value? {
        try Task.checkCancellation()
        try await LyricsRequestGate.shared.check(request.url?.host ?? "")
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if response.statusCode == 429 || response.statusCode == 503 {
            await LyricsRequestGate.shared.block(request.url?.host ?? "", retryAfter: response.value(forHTTPHeaderField: "Retry-After"))
        }
        if response.statusCode == 404 { return nil }
        guard (200..<300).contains(response.statusCode) else { throw URLError(.badServerResponse) }
        var data = Data()
        // Lyrics responses are small; bound even a custom server's response.
        for try await byte in bytes {
            guard data.count < 2 * 1_024 * 1_024 else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        try Task.checkCancellation()
        return try JSONDecoder().decode(Value.self, from: data)
    }
}

private final class LyricsRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Keep metadata at the selected HTTPS server; reject credential-bearing,
        // downgraded and cross-host redirects rather than forwarding it elsewhere.
        let allowed = request.url?.scheme == "https"
            && request.url?.host == task.originalRequest?.url?.host
            && request.url?.user == nil && request.url?.password == nil
        completionHandler(allowed ? request : nil)
    }
}

/// Honor a server's Retry-After even if the person taps Try Again immediately.
private actor LyricsRequestGate {
    static let shared = LyricsRequestGate()
    private var blockedUntil: [String: Date] = [:]

    func check(_ host: String) throws {
        if let until = blockedUntil[host], Date() < until { throw URLError(.resourceUnavailable) }
    }

    func block(_ host: String, retryAfter: String?) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let seconds = retryAfter.flatMap(Double.init)
            ?? retryAfter.flatMap { formatter.date(from: $0)?.timeIntervalSinceNow } ?? 60
        let delay = max(1, seconds) * Double.random(in: 1.0...1.3)
        let until = Date().addingTimeInterval(delay)
        blockedUntil[host] = max(blockedUntil[host] ?? .distantPast, until)
    }
}
