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
import Synchronization

// The parser and the saved original share the same immutable display lines.
// Only applying a sync needs a second array, with different seek times.
typealias LyricLine = SyncedLyricsStore.Line

extension SyncedLyricsStore.Line: Identifiable {
    var id: Int { sequence }

    init(sequence: Int, time: TimeInterval?, text: String) {
        self.init(sequence: sequence, text: text, time: time)
    }
}

private extension SyncedLyricsStore.Original.Source {
    var displayName: String {
        switch self {
        case .embedded: "Song file"
        case .sidecar: "Lyrics file"
        case .lrclib: "LRCLIB"
        case .lyricsServer: "Lyrics server"
        }
    }

    // Legacy callers pass a display label, including a localized song-file
    // label for cached playback. Never persist a free-form label as provenance.
    init(displayName: String) {
        switch displayName {
        case Self.sidecar.displayName: self = .sidecar
        case Self.lrclib.displayName: self = .lrclib
        case Self.lyricsServer.displayName: self = .lyricsServer
        default: self = .embedded
        }
    }
}

struct TrackLyrics: Equatable, Sendable {
    let source: String
    let lines: [LyricLine]
    let isSynced: Bool
    let original: SyncedLyricsStore.Original
    private(set) var savedSync: SyncedLyricsStore.Saved? = nil

    // Plain rows may be interspersed with timed ones after alignment. Index
    // only the cues, never reorder the reader or treat sequence IDs as offsets.
    private var cueIndices: [Int]?

    init(contents: String, source: String) {
        let parsed = LRCParser.lines(from: contents)
        self.source = source
        lines = parsed.lines
        isSynced = parsed.isSynced
        original = .init(source: .init(displayName: source), text: contents, lines: parsed.lines)
    }

    init(saved: SyncedLyricsStore.Saved) {
        self.init(original: saved.original, savedSync: saved)
    }

    var asOriginal: TrackLyrics {
        savedSync == nil ? self : TrackLyrics(original: original)
    }

    private init(original: SyncedLyricsStore.Original, savedSync: SyncedLyricsStore.Saved? = nil) {
        self.original = original
        self.savedSync = savedSync
        source = original.source.displayName
        if let savedSync, savedSync.useSyncedTiming {
            lines = zip(original.lines, savedSync.alignment.lines).map { line, timing in
                guard let timing else { return line }
                return LyricLine(sequence: line.sequence, time: timing.start, text: line.text)
            }
        } else {
            lines = original.lines
        }
        let display = lines
        let cues = display.indices.filter { display[$0].time != nil }.sorted {
            (display[$0].time ?? .infinity) < (display[$1].time ?? .infinity)
        }
        isSynced = !cues.isEmpty
        if isSynced, !cues.elementsEqual(display.indices) { cueIndices = cues }
    }

    /// The last timestamp at or before the actual playhead. An empty timed
    /// marker clears the text during a gap; there is no active line before
    /// the first timestamp. Repeated timestamps keep LRC source order.
    func activeLine(at elapsed: TimeInterval) -> LyricLine? {
        guard isSynced, elapsed.isFinite else { return nil }
        var start = 0
        var end = cueIndices?.count ?? lines.count
        while start < end {
            let middle = start + (end - start) / 2
            let index = cueIndices?[middle] ?? middle
            if (lines[index].time ?? .infinity) <= elapsed { start = middle + 1 }
            else { end = middle }
        }
        guard start > 0 else { return nil }
        let index = cueIndices?[start - 1] ?? (start - 1)
        // Aligned intervals are half-open. Don't revive an earlier cue in a
        // rest. Withheld rows keep only their original LRC cue, if any.
        if let savedSync, savedSync.useSyncedTiming,
           let timing = savedSync.alignment.lines[index], elapsed >= timing.end { return nil }
        return lines[index]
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
              let host = components.percentEncodedHost?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil else { return nil }
        components.scheme = scheme
        components.percentEncodedHost = host
        if components.port == 443 { components.port = nil }
        components.query = nil
        components.fragment = nil
        while components.percentEncodedPath.hasSuffix("/") {
            components.percentEncodedPath.removeLast()
        }
        return components.url
    }

    static func isDefaultEndpoint(_ serverURL: URL) -> Bool {
        endpoint("get", at: serverURL) == endpoint("get", at: defaultURL)
    }

    static func displayHost(at serverURL: URL) -> String {
        let host = serverURL.host(percentEncoded: true) ?? ""
        let bracketed = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return serverURL.port.map { "\(bracketed):\($0)" } ?? bracketed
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
    enum Result: Equatable, Sendable { case lyrics(TrackLyrics), instrumental, unavailable }
    private struct Response: Decodable, Sendable {
        var trackName: String
        var artistName: String
        var duration: Double
        var instrumental: Bool
        var plainLyrics: String?
        var syncedLyrics: String?
    }

    private let startRequest: LyricsTransport
    private let waitBeforeFallback: @MainActor @Sendable () async throws -> Void

    @MainActor
    init(
        startRequest: @escaping LyricsTransport = LyricsURLSessionTransport.start,
        waitBeforeFallback: @escaping @MainActor @Sendable () async throws -> Void = {
            try await Task.sleep(for: .milliseconds(250))
        }
    ) {
        self.startRequest = startRequest
        self.waitBeforeFallback = waitBeforeFallback
    }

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

    @MainActor
    func lyrics(for metadata: LyricsMetadata, preferences: LyricsPreferences, snapshot: LyricsPreferences.Snapshot) async throws -> Result {
        guard preferences.allowsLookup(snapshot) else { throw CancellationError() }
        let serverURL = snapshot.serverURL
        let exact = try Self.request(metadata: metadata, serverURL: serverURL)
        if let value: Response = try await fetch(exact, preferences: preferences, snapshot: snapshot) {
            let parsed = await parse(exact: value, metadata: metadata, serverURL: serverURL)
            try checkLookup(preferences, snapshot: snapshot)
            return parsed
        }
        try Task.checkCancellation()
        try await waitBeforeFallback()
        let search = try Self.request(metadata: metadata, serverURL: serverURL, search: true)
        let candidates: [Response] = try await fetch(search, preferences: preferences, snapshot: snapshot) ?? []
        let parsed = await parse(candidates: candidates, metadata: metadata, serverURL: serverURL)
        try checkLookup(preferences, snapshot: snapshot)
        return parsed
    }

    @concurrent
    private func parse(exact: Response? = nil, candidates: [Response] = [], metadata: LyricsMetadata, serverURL: URL) async -> Result {
        if let exact { return result(exact, serverURL: serverURL) }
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
        return result(match, serverURL: serverURL)
    }

    private func comparable(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private func result(_ response: Response, serverURL: URL) -> Result {
        if response.instrumental { return .instrumental }
        for text in [response.syncedLyrics, response.plainLyrics].compactMap({ $0 }) {
            let lyrics = TrackLyrics(contents: text, source: LyricsServerConfiguration.isDefaultEndpoint(serverURL) ? "LRCLIB" : "Lyrics server")
            if !lyrics.lines.isEmpty { return .lyrics(lyrics) }
        }
        return .unavailable
    }

    @MainActor
    private func checkLookup(_ preferences: LyricsPreferences, snapshot: LyricsPreferences.Snapshot) throws {
        try Task.checkCancellation()
        guard preferences.allowsLookup(snapshot) else { throw CancellationError() }
    }

    @MainActor
    private func fetch<Value: Decodable & Sendable>(_ request: URLRequest, preferences: LyricsPreferences, snapshot: LyricsPreferences.Snapshot) async throws -> Value? {
        try checkLookup(preferences, snapshot: snapshot)
        let endpoint = LyricsServerConfiguration.endpoint("get", at: snapshot.serverURL)
        try LyricsRequestGate.shared.check(endpoint)
        let id = UUID()
        defer { preferences.finishRequest(id) }
        let response: LyricsHTTPResponse
        do {
            response = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    // The last check, actual request launch and revocation registration
                    // share the preferences actor. There is no suspension between them.
                    guard !Task.isCancelled, preferences.allowsLookup(snapshot) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    let cancel = startRequest(request) { continuation.resume(with: $0) }
                    preferences.trackRequest(id, cancel: cancel)
                }
            } onCancel: {
                Task { @MainActor in preferences.cancelRequest(id) }
            }
        } catch {
            try checkLookup(preferences, snapshot: snapshot)
            throw error
        }
        try checkLookup(preferences, snapshot: snapshot)
        if response.statusCode == 429 || response.statusCode == 503 {
            LyricsRequestGate.shared.block(endpoint, retryAfter: response.retryAfter)
        }
        if response.statusCode == 404 { return nil }
        guard (200..<300).contains(response.statusCode) else { throw URLError(.badServerResponse) }
        let decoded: Value = try await decode(response.data)
        try checkLookup(preferences, snapshot: snapshot)
        return decoded
    }

    @concurrent
    private func decode<Value: Decodable & Sendable>(_ data: Data) async throws -> Value {
        try Task.checkCancellation()
        return try JSONDecoder().decode(Value.self, from: data)
    }
}

struct LyricsHTTPResponse: Sendable {
    let statusCode: Int
    var retryAfter: String? = nil
    var data = Data()
}

/// Synchronously starts one request and returns its cancellation operation.
/// The transport must complete exactly once, including after cancellation.
typealias LyricsTransport = @MainActor @Sendable (
    URLRequest, @escaping @Sendable (Result<LyricsHTTPResponse, any Error>) -> Void
) -> (@MainActor () -> Void)

private final class LyricsURLSessionTransport: NSObject, URLSessionDataDelegate, Sendable {
    private struct State {
        var response: HTTPURLResponse?
        var data = Data()
        var tooLarge = false
    }

    private let state = Mutex(State())
    private let completion: @Sendable (Result<LyricsHTTPResponse, any Error>) -> Void

    private init(completion: @escaping @Sendable (Result<LyricsHTTPResponse, any Error>) -> Void) {
        self.completion = completion
    }

    @MainActor
    static func start(_ request: URLRequest, completion: @escaping @Sendable (Result<LyricsHTTPResponse, any Error>) -> Void) -> @MainActor () -> Void {
        #if DEBUG && targetEnvironment(simulator)
        if DebugOfflineLyricsSample.launch != nil { preconditionFailure("Unexpected offline lyric lookup") }
        if DebugDownloadLyricsSample.launch != nil { preconditionFailure("Unexpected lyric lookup") }
        #endif
        // No app cookies, stored credentials or shared cache accompany a lookup.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let delegate = LyricsURLSessionTransport(completion: completion)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        session.dataTask(with: request).resume()
        return { session.invalidateAndCancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        // Even a redirect on the same hostname may change port or API path.
        // None is needed by this client; don't allow any second outbound hop.
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        state.withLock { $0.response = http }
        completionHandler(http.map { (200..<300).contains($0.statusCode) } == true ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let tooLarge = state.withLock { state in
            // Bound successful responses, including from a custom server.
            if data.count > 2 * 1_024 * 1_024 - state.data.count { state.tooLarge = true }
            if !state.tooLarge { state.data.append(data) }
            return state.tooLarge
        }
        if tooLarge { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        defer { session.finishTasksAndInvalidate() }
        let result: Result<LyricsHTTPResponse, any Error> = state.withLock { state in
            if state.tooLarge { return .failure(URLError(.dataLengthExceedsMaximum)) }
            if let response = state.response {
                // A non-success status intentionally cancels the body, not the status.
                if (200..<300).contains(response.statusCode), let error { return .failure(error) }
                return .success(LyricsHTTPResponse(
                    statusCode: response.statusCode,
                    retryAfter: response.value(forHTTPHeaderField: "Retry-After"),
                    data: state.data
                ))
            }
            return .failure(error ?? URLError(.badServerResponse))
        }
        completion(result)
    }
}

/// Honor Retry-After on this API endpoint even if the person taps Try Again.
/// Share the preferences actor so a stale response cannot install backoff.
@MainActor
private final class LyricsRequestGate {
    static let shared = LyricsRequestGate()
    private var blockedUntil: [URL: Date] = [:]

    func check(_ endpoint: URL) throws {
        if let until = blockedUntil[endpoint], Date() < until { throw URLError(.resourceUnavailable) }
    }

    func block(_ endpoint: URL, retryAfter: String?) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let seconds = retryAfter.flatMap(Double.init)
            ?? retryAfter.flatMap { formatter.date(from: $0)?.timeIntervalSinceNow } ?? 60
        let delay = max(1, seconds) * Double.random(in: 1.0...1.3)
        let until = Date().addingTimeInterval(delay)
        blockedUntil[endpoint] = max(blockedUntil[endpoint] ?? .distantPast, until)
    }
}
