import Foundation

/// Part of the snapshot's protected, purgeable index. No second library,
/// network pointer, original location, provider or long-lived file lease.
struct CachedMusicInfo: Codable, Equatable, Sendable {
    let title: String?
    let artist: String?
    let duration: Double?
    let thumbnail: Data?
    // Scope-bound one-way fingerprint only. This cannot reopen a remote
    // object. Old indexes without it remain playable but do not justify
    // spending extra data on another copy.
    var sourceVersion: String? = nil

    // Keep enough room inside the 16 KiB entry limit for the name, scope,
    // replacement markers and JSON/base64 expansion. Never retain raw art.
    private static let pictureLimit = 8_000
    private static func label(_ value: String?) -> String? {
        guard let text = AudioTags.cleaned(value), text.utf8.count <= 320,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !text.hasPrefix("/"), !text.contains("://"), !text.contains("\\") else { return nil }
        return text
    }

    var isValid: Bool {
        Self.label(title) == title && Self.label(artist) == artist && (thumbnail?.count ?? 0) <= Self.pictureLimit
            && (sourceVersion.map { $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } } ?? true)
            && (duration.map { $0.isFinite && $0 > 0 && $0 < 1_000_000_000 } ?? true)
    }

    /// Called on the verification task, never at row appearance. Parsed header
    /// art includes tagged FLAC pictures not always exposed by AVFoundation.
    static func make(tags: AudioTags?, observed: SongMetadata?, duration: Double) -> Self {
        let title = label(tags?.title) ?? label(observed?.title)
        let artist = label(tags?.artist) ?? label(observed?.artist)
        let thumbnail = makeThumbnail(tags?.artwork) ?? makeThumbnail(observed?.artwork)
        return Self(title: title, artist: artist, duration: duration.isFinite && duration > 0 && duration < 1_000_000_000 ? duration : nil,
                    thumbnail: thumbnail)
    }

    func fillingThumbnail(from cover: Data) -> Self {
        guard thumbnail == nil, let small = Self.makeThumbnail(cover) else { return self }
        return Self(title: title, artist: artist, duration: duration, thumbnail: small, sourceVersion: sourceVersion)
    }

    private static func makeThumbnail(_ bytes: Data?) -> Data? {
        guard let bytes else { return nil }
        for edge in [160, 112, 80] {
            guard let data = MusicArtwork.thumbnail(bytes, pixels: edge) else { break }
            if data.count <= pictureLimit { return data }
        }
        return nil
    }
}
