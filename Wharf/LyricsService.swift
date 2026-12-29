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

// The parser and saved original share immutable source occurrences. A reader
// can show additional text without creating another sync or recording.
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
    let original: SyncedLyricsStore.Original
    private(set) var savedSync: SyncedLyricsStore.Saved? = nil

    // Only the reader gets the additional plain words. The cover, Karaoke
    // and CutVerse get all explicit cues, including those after indentation.
    private var score: Rows
    private var reading: Rows?
    var forReader: TrackLyrics {
        guard let reading else { return self }
        var copy = self
        copy.score = reading
        copy.reading = nil
        return copy
    }

    var lines: [LyricLine] { score.lines }
    var isSynced: Bool { score.isSynced }
    var hasWordTiming: Bool { score.timings.contains { $0?.words.isEmpty == false } }

    func timing(at index: Int) -> SyncedLyricsStore.LineTiming? {
        score.timings.indices.contains(index) ? score.timings[index] : nil
    }

    /// An occurrence in the saved original, not its sequence ID. Inserted
    /// rows have no parent and cannot borrow a neighbour's alignment slot.
    func originalIndex(at index: Int) -> Int? {
        guard lines.indices.contains(index) else { return nil }
        if let parents = score.parents { return parents[index] }
        return index
    }

    var restoredCues: [Double] {
        guard let parents = score.parents else { return [] }
        return lines.indices.compactMap { parents[$0] == nil ? lines[$0].time : nil }
    }

    fileprivate struct Rows: Equatable, Sendable {
        let lines: [LyricLine]
        let timings: [SyncedLyricsStore.LineTiming?]
        let parents: [Int?]?
        let isSynced: Bool
        var cueIndices: [Int]?

        // Plain rows may be interspersed with timed ones after alignment. Index
        // only the cues, never reorder the reader or use sequence IDs as offsets.
        init(lines: [LyricLine], timings: [SyncedLyricsStore.LineTiming?], parents: [Int?]? = nil,
             sortedAndTimed: Bool = false) {
            self.lines = lines
            self.timings = timings
            self.parents = parents
            if sortedAndTimed { isSynced = true; return }
            let cues = lines.indices.filter { lines[$0].time != nil }.sorted {
                (lines[$0].time ?? .infinity) < (lines[$1].time ?? .infinity)
            }
            isSynced = !cues.isEmpty
            if isSynced, !cues.elementsEqual(lines.indices) { cueIndices = cues }
        }

        func applying(_ alignment: [SyncedLyricsStore.LineTiming?]) -> Rows {
            // A withheld slot keeps its original line cue but no word clock.
            let clock = parents?.map { parent in parent.flatMap { alignment[$0] } } ?? alignment
            let selected = zip(lines, clock).map { line, timing in
                guard let timing else { return line }
                return LyricLine(sequence: line.sequence, time: timing.start, text: line.text)
            }
            return Rows(lines: selected, timings: clock, parents: parents)
        }
    }

    init(contents: String, source: String) {
        let parsed = LRCParser.parse(contents)
        self.source = source
        score = parsed.score
        reading = parsed.reading
        original = .init(source: .init(displayName: source), text: contents, lines: parsed.original)
    }

    init?(companion: CachedMusicCompanion?) {
        guard let text = companion?.lyrics, let source = companion?.source else { return nil }
        self.init(contents: text, source: source.displayName)
        guard !lines.isEmpty else { return nil }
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
        // A verified offline save can be the only copy. Recover additional
        // rows only when every source occurrence still round-trips exactly.
        let aligned = savedSync?.useSyncedTiming == true
        let parsed = LRCParser.parse(original.text, includingWords: !aligned)
        if parsed.original == original.lines {
            score = parsed.score
            reading = parsed.reading
        } else {
            score = Rows(lines: original.lines, timings: [])
        }
        if let savedSync, aligned, savedSync.alignment.lines.count == original.lines.count {
            score = score.applying(savedSync.alignment.lines)
            reading = reading?.applying(savedSync.alignment.lines)
        }
    }

    /// The last timestamp at or before the actual playhead. An empty timed
    /// marker clears the text during a gap; there is no active line before
    /// the first timestamp. Repeated timestamps keep LRC source order.
    func activeLine(at elapsed: TimeInterval) -> LyricLine? {
        guard isSynced, elapsed.isFinite else { return nil }
        var start = 0
        let cueIndices = score.cueIndices
        var end = cueIndices?.count ?? lines.count
        while start < end {
            let middle = start + (end - start) / 2
            let index = cueIndices?[middle] ?? middle
            if (lines[index].time ?? .infinity) <= elapsed { start = middle + 1 }
            else { end = middle }
        }
        guard start > 0 else { return nil }
        let index = cueIndices?[start - 1] ?? (start - 1)
        // Both clocks are half-open. Don't revive an earlier cue in a rest.
        if let timing = timing(at: index), elapsed >= timing.end { return nil }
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
        // Canonical occurrence list for source matching and reading boundaries.
        let score = parse(value, includingWords: false, legacy: true).score
        return (score.lines, score.isSynced)
    }

    fileprivate static func parse(_ value: String, includingWords: Bool = true, legacy: Bool = false)
        -> (original: [LyricLine], score: TrackLyrics.Rows, reading: TrackLyrics.Rows?) {
        let rawLines = value.replacingOccurrences(of: "\u{FEFF}", with: "").components(separatedBy: .newlines)
        let offset = rawLines.compactMap(metadataOffset).last ?? 0
        var timed: [(time: TimeInterval, order: Int, text: String, shift: Double, segments: [Segment])] = []
        var after = [Int: [Int]]()
        var indented = Set<Int>()
        // A short input can repeat a long inline phrase thousands of times.
        var remaining = 16_384

        for (order, raw) in rawLines.enumerated() {
            var remainder = legacy ? raw[...] : raw.drop(while: \.isWhitespace)
            var timestamps: [TimeInterval] = []
            while remainder.first == "[", let close = remainder.firstIndex(of: "]") {
                let token = remainder[remainder.index(after: remainder.startIndex)..<close]
                guard let timestamp = timestamp(String(token)), timestamp.isFinite, (timestamp + offset).isFinite else { break }
                timestamps.append(timestamp)
                remainder = remainder[remainder.index(after: close)...]
            }

            guard let origin = timestamps.first else {
                // Source neighbours, not word equality or estimated onsets. A
                // translation following repeated tags is still a single row.
                if !legacy, !remainder.isEmpty, remainder.first != "[" {
                    after[timed.last?.order ?? -1, default: []].append(order)
                }
                continue
            }
            if raw.first?.isWhitespace == true { indented.insert(order) }
            let body = String(remainder)
            let stripped = stripEnhancedTimestamps(body)
            let text = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
            var segments: [Segment] = []
            if includingWords, remaining > 0, body.utf16.count != stripped.utf16.count {
                let parsed = inlineSegments(in: body, stripped: stripped, text: text, origin: origin)
                if parsed.count <= remaining / timestamps.count {
                    segments = parsed
                    remaining -= parsed.count * timestamps.count
                }
            }
            // Rebase before applying the offset or clamping a negative onset.
            for timestamp in timestamps {
                timed.append((max(0, timestamp + offset), order, text, timestamp - origin, segments))
            }
        }

        if timed.contains(where: { !$0.text.isEmpty }) {
            timed.sort {
                if $0.time != $1.time { return $0.time < $1.time }
                return $0.order < $1.order
            }
            // Keep the exact saved occurrence list, even if an older parser
            // omitted a real cue after leading spaces. Removing those newly
            // recognized rows restores the old sorted order, including ties.
            let prior = indented.isEmpty ? nil : parse(value, includingWords: false, legacy: true).original
            var sourceIndices = [Int?]()
            var nextParent = 0
            var timings: [SyncedLyricsStore.LineTiming?] = []
            let lines = timed.enumerated().map { index, row in
                if !row.segments.isEmpty {
                    let next = index + 1 < timed.count ? timed[index + 1].time : nil
                    if let timing = timing(row.segments, start: row.time, shift: row.shift, offset: offset, next: next) {
                        if timings.isEmpty { timings = Array(repeating: nil, count: timed.count) }
                        timings[index] = timing
                    }
                }
                guard let prior else { return LyricLine(sequence: index, time: row.time, text: row.text) }
                guard prior.first?.time != nil, !indented.contains(row.order) else {
                    sourceIndices.append(nil)
                    return LyricLine(sequence: prior.count + index, time: row.time, text: row.text)
                }
                let parent = nextParent
                sourceIndices.append(parent)
                nextParent += 1
                return prior[parent]
            }
            let original = prior ?? lines
            let score = TrackLyrics.Rows(lines: lines, timings: timings, parents: prior == nil ? nil : sourceIndices,
                                         sortedAndTimed: true)
            guard !after.isEmpty else { return (original, score, nil) }

            var display = [LyricLine]()
            var parents = [Int?]()
            var clock = [SyncedLyricsStore.LineTiming?]()
            func insertPlain(afterOrder order: Int) {
                guard let orders = after.removeValue(forKey: order) else { return }
                for offset in orders {
                    let text = stripEnhancedTimestamps(rawLines[offset]).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty, text.first != "[", text.first != "<" else { continue }
                    // Preserve a distinct identity even for identical translations.
                    display.append(.init(sequence: -offset - 1, time: nil, text: text))
                    parents.append(nil)
                    if !timings.isEmpty { clock.append(nil) }
                }
            }
            insertPlain(afterOrder: -1)
            for (index, row) in timed.enumerated() {
                display.append(lines[index])
                parents.append(prior == nil ? index : sourceIndices[index])
                if !timings.isEmpty { clock.append(timings[index]) }
                insertPlain(afterOrder: row.order)
            }
            guard display.count != lines.count else { return (original, score, nil) }
            return (original, score, TrackLyrics.Rows(lines: display, timings: clock, parents: parents))
        }

        if !indented.isEmpty { return parse(value, includingWords: includingWords, legacy: true) }
        // Empty markers alone aren't lyrics, but they must not hide local
        // plain words and accidentally invite an online fallback.
        let markers = Set(timed.map(\.order))
        let plain = rawLines.enumerated().compactMap { order, raw -> String? in
            guard !markers.contains(order) else { return nil }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !isMetadataLine(trimmed) else { return nil }
            let text = stripEnhancedTimestamps(trimmed)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        let lines = plain.enumerated().map { LyricLine(sequence: $0.offset, time: nil, text: $0.element) }
        return (lines, TrackLyrics.Rows(lines: lines, timings: []), nil)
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

    private static let enhanced = try? NSRegularExpression(pattern: #"<(\d{1,3}:\d{1,2}(?:\.\d{1,3})?)>"#)

    private static func stripEnhancedTimestamps(_ value: String) -> String {
        guard value.contains("<"), let enhanced else { return value }
        return enhanced.stringByReplacingMatches(in: value, range: NSRange(location: 0, length: value.utf16.count),
                                                 withTemplate: "")
    }

    // A tag closes the preceding span and opens the next. An empty span is
    // a rest; a final span without its own end needs the next real line cue.
    private struct Segment {
        let range: NSRange?
        let end: TimeInterval?
    }

    private static func inlineSegments(in body: String, stripped: String, text: String, origin: Double) -> [Segment] {
        guard let enhanced, !text.isEmpty, !text.contains("<"), !text.contains(">") else { return [] }
        let raw = body as NSString
        let length = text.utf16.count
        let visible = CharacterSet.whitespacesAndNewlines.inverted
        var removed = (stripped as NSString).rangeOfCharacter(from: visible).location
        guard removed != NSNotFound else { return [] }
        var segments = [Segment]()
        var annotations = LyricAnnotation.parse(text)[...]
        var cursor = text.startIndex
        var location = 0

        // Walk the *clean* line once. A cut inside a grapheme or authored ruby
        // invalidates the clock. Never search by word value or insert a space.
        func append(through limit: Int, end: Double?) -> Bool {
            var range: NSRange?
            while location < limit {
                let ink: NSRange
                if let ruby = annotations.first, ruby.source.location == location {
                    ink = ruby.base
                    location = NSMaxRange(ruby.source)
                    cursor = text.utf16.index(cursor, offsetBy: ruby.source.length)
                    annotations.removeFirst()
                } else {
                    let character = text[cursor]
                    ink = NSRange(location: location, length: character.utf16.count)
                    location = NSMaxRange(ink)
                    text.formIndex(after: &cursor)
                    if character.isWhitespace || character.isPunctuation { continue }
                }
                range = range.map { NSUnionRange($0, ink) } ?? ink
            }
            guard location == limit else { return false }
            if range != nil || end != nil { segments.append(Segment(range: range, end: end)) }
            return true
        }

        var previous = origin
        let matches = enhanced.matches(in: body, range: NSRange(location: 0, length: raw.length))
        for (index, match) in matches.enumerated() {
            let limit = min(length, max(0, match.range.location - removed))
            removed += match.range.length
            guard let time = timestamp(raw.substring(with: match.range(at: 1))) else { return [] }
            if index == 0, time == origin, limit == 0 { continue }
            guard time > previous, append(through: limit, end: time) else { return [] }
            previous = time
        }
        guard append(through: length, end: nil) else { return [] }
        return segments
    }

    private static func timing(_ segments: [Segment], start: Double, shift: Double, offset: Double, next: Double?)
        -> SyncedLyricsStore.LineTiming? {
        func adjusted(_ mark: Double) -> Double {
            // Repeating or offsetting decimal stamps can move an end a few
            // rounding steps past a seek or the identical next-line boundary.
            let shifted = max(0, mark + shift + offset)
            let tolerance = 4 * max(mark.ulp, shift.ulp, offset.ulp)
            if let next, abs(shifted - next) <= tolerance { return next }
            let millis = (shifted * 1_000).rounded() / 1_000
            return abs(shifted - millis) <= tolerance ? millis : shifted
        }
        var cursor = start
        var words = [SyncedLyricsStore.Word]()
        for segment in segments {
            guard let end = segment.end.map(adjusted) ?? next,
                  end.isFinite, end >= cursor, end <= (next ?? .infinity) else { return nil }
            if let range = segment.range {
                guard end > cursor else { return nil }
                words.append(.init(location: range.location, length: range.length, start: cursor, end: end))
            }
            cursor = end
        }
        guard !words.isEmpty else { return nil }
        return .init(start: start, end: cursor, words: words)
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

    private static let durationTolerance: TimeInterval = 8

    @concurrent
    private func parse(exact: Response? = nil, candidates: [Response] = [], metadata: LyricsMetadata, serverURL: URL) async -> Result {
        if let exact {
            // A mismatched 200 is terminal, not a 404 that permits a search.
            guard !clearlyMismatched(exact, metadata: metadata) else { return .unavailable }
            return result(exact, serverURL: serverURL)
        }
        let ranked = candidates.filter {
            comparable($0.trackName) == comparable(metadata.title)
                && (metadata.artist.isEmpty || comparable($0.artistName) == comparable(metadata.artist))
                && (metadata.duration <= 0 || abs($0.duration - metadata.duration) <= Self.durationTolerance)
        }.sorted {
            let left = abs($0.duration - metadata.duration)
            let right = abs($1.duration - metadata.duration)
            if left != right { return left < right }
            return $0.syncedLyrics?.isEmpty == false && $1.syncedLyrics?.isEmpty != false
        }
        guard let match = ranked.first else { return .unavailable }
        return result(match, serverURL: serverURL)
    }

    // A different edition label, artist credit or runtime alone isn't enough
    // to overrule /get. Require two independent conflicts; missing tags don't vote.
    private func clearlyMismatched(_ response: Response, metadata: LyricsMetadata) -> Bool {
        // A featured credit can move between the two fields. Don't count it twice.
        func primaryName(_ value: String) -> String {
            guard let credit = value.range(of: #"[\s(\[](?:feat(?:uring)?|ft)\.?\s"#,
                                           options: [.caseInsensitive, .regularExpression]) else { return comparable(value) }
            return comparable(String(value[..<credit.lowerBound]))
        }
        func namesDiffer(_ requested: String, _ returned: String) -> Bool {
            let lhs = primaryName(requested), rhs = primaryName(returned)
            return !lhs.isEmpty && !rhs.isEmpty && lhs != rhs
        }
        let titleDiffers = namesDiffer(metadata.title, response.trackName)
        let artistDiffers = namesDiffer(metadata.artist, response.artistName)
        if titleDiffers && artistDiffers { return true }
        return (titleDiffers || artistDiffers) && metadata.duration.isFinite && metadata.duration > 0
            && response.duration > 0 && abs(response.duration - metadata.duration) > Self.durationTolerance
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
