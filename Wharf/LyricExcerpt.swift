import Foundation

struct LyricExcerpt: Equatable, Sendable {
    let current: String?
    let next: String?
    /// The next change, including a marker that clears the current lyric.
    let nextBoundary: TimeInterval?

    init?(lyrics: TrackLyrics, elapsed: TimeInterval) {
        guard lyrics.isSynced, elapsed.isFinite else { return nil }
        let lines = lyrics.lines

        // Bracket the playhead on the selected clock. A partial alignment can
        // move a cue across other rows. The last row wins each timestamp tie.
        var latest: (index: Int, time: TimeInterval)?
        var upcoming: (index: Int, time: TimeInterval)?
        for index in lines.indices {
            guard let time = lines[index].time, time.isFinite else { continue }
            if time <= elapsed {
                if time >= (latest?.time ?? -.infinity) { latest = (index, time) }
            } else if time <= (upcoming?.time ?? .infinity) {
                upcoming = (index, time)
            }
        }

        func text(at index: Int) -> String? { lines[index].text.isEmpty ? nil : lines[index].text }
        let end = latest.flatMap { lyrics.timing(at: $0.index)?.end } ?? .infinity
        current = elapsed < end ? latest.flatMap { text(at: $0.index) } : nil
        // A word-timed release before the next start clears the display just
        // like a blank cue. After the release, only a future start can follow.
        if elapsed < end, end < (upcoming?.time ?? .infinity) {
            nextBoundary = end
            next = nil
        } else {
            nextBoundary = upcoming?.time
            next = upcoming.flatMap { text(at: $0.index) }
        }

        // A gap is eligible only if some timed text wins its timestamp.
        guard current != nil || next != nil || lines.contains(where: { line in
            guard let time = line.time, !line.text.isEmpty else { return false }
            return lyrics.activeLine(at: time)?.id == line.id
        }) else { return nil }
    }

    /// Only for external display. Keep the original text in the excerpt.
    static func activityText(_ text: String?) -> String? {
        guard let text, text.utf8.count <= 32 * 1_024 else { return nil }
        var line = ""
        var space = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                space = !line.isEmpty
                continue
            }
            // Strip controls (including bidi overrides) but preserve joiners
            // used in scripts and emoji, and emoji flag tag sequences.
            if CharacterSet.controlCharacters.contains(scalar), !scalar.properties.isJoinControl,
               !(0xE0020...0xE007F).contains(scalar.value) { continue }
            if space { line.append(" "); space = false }
            line.unicodeScalars.append(scalar)
        }
        guard !line.isEmpty, line.range(of: privateData, options: .regularExpression) == nil else { return nil }

        // Count the enclosing JSON quotes and escaped quotes, slashes and
        // backslashes. Keep a whole-grapheme cut point with room for “…”.
        var remaining = 600 - 2
        var cut = line.startIndex
        for index in line.indices {
            let end = line.index(after: index)
            for byte in line[index..<end].utf8 {
                remaining -= (byte == 0x22 || byte == 0x2F || byte == 0x5C) ? 2 : 1
            }
            if remaining < 0 { return String(line[..<cut]) + "…" }
            if remaining >= "…".utf8.count { cut = end }
        }
        return line
    }

    // Check the entire cleaned line before truncation: paths and schemes,
    // mail and domains, IPs and host:port pairs, credentials and opaque tokens.
    private static let privateData = #"""
    (?ix)
      :// | [/\\][^\s/\\"']
    | \S@\S | [\p{L}\p{N}]\.\p{L}{2,} | \.(?:m4[abprv]|mp[234]|3g[2p])\b
    | \b(?:\d{1,3}\.){3}\d{1,3}\b | (?:[a-f0-9]{1,4}:){3} | [a-f0-9]:: | ::[a-f0-9]
    | \blocalhost\b | \b[\p{L}_][\w-]{0,62}:\d{1,5}\b
    | (?:token|key|secret|password|passwd|pwd|auth(?:orization)?|sig(?:nature)?|session(?:id)?|server|host)\s*["']?\s*[:=]\s*\S
    | \b(?:bearer|access[_-]?token|api[_-]?key)\s+\S
    | \b(?:sk[-_]|gh[pousr]_|github_pat_|xox[baprs]-)[\w-]+
    | \b(?=[a-z_-]{0,63}\d)[a-z0-9_-]{24,}
    """#
}
