import Foundation

/// Display only. The caller verifies the listing and any active playback
/// belong to this rendition. Never give inferred fields to lyrics or storage.
struct TelegramTrackPresentation {
    let title: String
    let artist: String?
    let duration: Double?
    let taggedTitle: String?

    init(item: EngineItem, active: EngineAudioMetadata? = nil) {
        self.init(filename: item.name, listing: item.audio, active: active)
    }

    init(filename: String, listing: EngineAudioMetadata?, active: EngineAudioMetadata? = nil, extra: AudioTags = AudioTags()) {
        let stem = MusicTitle.display(metadata: nil, filename: filename)
        let pair = Self.filenamePair(filename, stem: stem)
        // A stem repeated as a tag may just be the file label. An embedded
        // artist distinct from the presumed prefix disambiguates a real title
        // such as “Signals - Live” without turning “Signals” into an artist.
        func resolvedTitle(_ value: String?, embeddedArtist: String? = nil) -> String? {
            guard let text = Self.songTitle(value, filename: filename) else { return nil }
            if text == stem && (pair != nil || stem.contains("_")) {
                guard let performer = Self.performer(embeddedArtist),
                      pair?.artist.caseInsensitiveCompare(performer) != .orderedSame else { return nil }
            }
            return text
        }
        let performer = Self.performer(active?.artist) ?? Self.performer(extra.artist)
        taggedTitle = resolvedTitle(listing?.title)
            ?? resolvedTitle(active?.title, embeddedArtist: performer)
            ?? resolvedTitle(extra.title, embeddedArtist: performer)
        title = taggedTitle ?? pair?.title ?? stem
        artist = Self.performer(listing?.artist) ?? performer ?? pair?.artist
        duration = Self.validDuration(listing?.duration) ?? Self.validDuration(active?.duration)
    }

    static func songTitle(_ tag: String?, filename: String) -> String? {
        guard let text = AudioTags.cleaned(tag), text.caseInsensitiveCompare(filename) != .orderedSame else { return nil }
        return text
    }

    static func performer(_ tag: String?) -> String? {
        guard let name = AudioTags.cleaned(tag), name.caseInsensitiveCompare("Telegram") != .orderedSame else { return nil }
        return name
    }

    private static func filenamePair(_ filename: String, stem: String) -> (artist: String, title: String)? {
        // One spaced separator only. Keep commas, scripts and internal hyphens
        // intact. Numeric prefixes/suffixes can be track or duplicate file IDs.
        guard filename != stem, !stem.contains("/"), !stem.contains("\\"),
              stem.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              !stem.contains(" – "), !stem.contains(" — ") else { return nil }
        let parts = stem.components(separatedBy: " - ")
        guard parts.count == 2, let artist = performer(parts[0]), let title = AudioTags.cleaned(parts[1]),
              artist.first?.isNumber != true, artist.contains(where: \.isLetter), title.contains(where: \.isLetter),
              !artist.hasSuffix("-"), !title.hasPrefix("-") else { return nil }
        return (artist, title)
    }

    static func validDuration(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }

    var subtitle: String? {
        let fields = [artist, MediaText.duration(duration)].compactMap { $0 }
        return fields.isEmpty ? nil : fields.joined(separator: " · ")
    }
}
