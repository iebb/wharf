import CryptoKit
import Darwin
import Foundation
import ImageIO

/// Prepared player art and the unmodified original, never a provider locator,
/// a display label, or a derived sync. Validate the two fields independently.
struct CachedMusicCompanion: Sendable, Equatable {
    let cover: Data?
    let lyrics: String?
    let source: SyncedLyricsStore.Original.Source?

    private static let coverLimit = 512 * 1024
    private static let lyricLimit = 256 * 1024
    private let edge: Int
    private let timed: Bool
    var isEmpty: Bool { cover == nil && lyrics == nil }

    init(cover: Data?, lyrics: String?, source: SyncedLyricsStore.Original.Source?) {
        edge = Self.coverEdge(cover)
        self.cover = edge == 0 ? nil : cover
        if let lyrics, let source, (1...Self.lyricLimit).contains(lyrics.utf8.count), !lyrics.utf8.contains(0) {
            let parsed = LRCParser.lines(from: lyrics)
            if !parsed.lines.isEmpty {
                self.lyrics = lyrics
                self.source = source
                timed = parsed.isSynced
                return
            }
        }
        self.lyrics = nil
        self.source = nil
        timed = false
    }

    // Inspect just the header, without decoding pixels or retaining the original image.
    private static func coverEdge(_ data: Data?) -> Int {
        guard let data, (1...coverLimit).contains(data.count),
              let image = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetStatus(image) == .statusComplete, CGImageSourceGetCount(image) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, MusicArtwork.withinDimensionLimits(width: width, height: height) else { return 0 }
        return max(width, height)
    }

    fileprivate func merging(_ update: Self) -> Self {
        // A preview must not downgrade player art; prefer timed originals,
        // then local originals over an otherwise equivalent online fallback.
        let local = source == .embedded || source == .sidecar
        let remoteUpdate = update.source == .lrclib || update.source == .lyricsServer
        let keepLyrics = update.lyrics == nil || (timed && !update.timed) || (timed == update.timed && local && remoteUpdate)
        return Self(cover: edge > update.edge ? cover : update.cover,
                    lyrics: keepLyrics ? lyrics : update.lyrics, source: keepLyrics ? source : update.source)
    }

    // SHA-256 | cover length (big endian UInt32) | source UTF-8 + NUL | cover | original UTF-8.
    // No unbounded decoder, base64 expansion, filename or optional data in entry.json.
    static let fileSizes: ClosedRange<Int64> = 38...Int64(32 + 4 + 16 + 1 + coverLimit + lyricLimit)

    private static func digest(_ body: Data, for entry: OfflinePlaybackEntry) -> SHA256.Digest {
        var hash = SHA256()
        // All identity fields are fixed-format or restricted to ASCII tokens without NULs.
        hash.update(data: Data("music-v1\0\(entry.id.uuidString)\0\(entry.scope)\0\(entry.revision)\0\(entry.byteCount)\0\(body.count)\0".utf8))
        hash.update(data: body)
        return hash.finalize()
    }

    func encoded(for entry: OfflinePlaybackEntry) -> Data? {
        guard !isEmpty else { return nil }
        var body = withUnsafeBytes(of: UInt32(cover?.count ?? 0).bigEndian) { Data($0) }
        if let source { body.append(contentsOf: source.rawValue.utf8) }
        body.append(0)
        if let cover { body.append(cover) }
        if let lyrics { body.append(contentsOf: lyrics.utf8) }
        return Data(Self.digest(body, for: entry)) + body
    }

    fileprivate static func decode(_ data: Data, for entry: OfflinePlaybackEntry) -> Self? {
        guard fileSizes.contains(Int64(data.count)) else { return nil }
        let body = data.dropFirst(32)
        guard data.prefix(32).elementsEqual(digest(body, for: entry)) else { return nil }
        let count = body.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        let fields = body.dropFirst(4)
        guard let end = fields.prefix(17).firstIndex(of: 0), count <= coverLimit else { return nil }
        let source = SyncedLyricsStore.Original.Source(rawValue: String(decoding: fields[..<end], as: UTF8.self))
        let content = fields[(end + 1)...]
        guard count <= content.count, content.count - count <= lyricLimit,
              (source == nil) == (end == fields.startIndex), (source == nil) == (content.count == count) else { return nil }
        let result = Self(cover: count == 0 ? nil : Data(content.prefix(count)),
                          lyrics: String(validating: content.dropFirst(count), as: UTF8.self), source: source)
        guard !result.isEmpty, (result.cover?.count ?? 0) == count, result.source == source else { return nil }
        return result
    }
}

/// Pin the private UUID directory. No read follows a link, opens a FIFO in
/// blocking mode, or allocates from an unchecked size. A missing/damaged
/// companion is not a failure of the index or of the verified media.
struct CachedMusicCompanionFile: Sendable {
    static let name = "companion"
    let directory: URL
    private let parent: FileHandle

    init?(in directory: URL) {
        var path = directory.path(percentEncoded: false)
        guard directory.isFileURL, directory.host?.isEmpty != false, path.hasPrefix("/"), !path.utf8.contains(0),
              !path.split(separator: "/").contains(".."), UUID(uuidString: directory.lastPathComponent) != nil else { return nil }
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        let fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              Self.named(fd, directory.lastPathComponent) else { return nil }
        self.directory = directory
        parent = handle
    }

    private static func named(_ fd: Int32, _ name: String) -> Bool {
        var path = [UInt8](repeating: 0, count: Int(PATH_MAX))
        guard path.withUnsafeMutableBytes({ Darwin.fcntl(fd, F_GETPATH, $0.baseAddress!) }) == 0,
              let leaf = path.prefix(while: { $0 != 0 }).split(separator: UInt8(ascii: "/")).last else { return false }
        return leaf.elementsEqual(name.utf8)
    }

    private func read(_ name: String, version: LocalTransferVersion, limit: Int64) throws -> Data {
        guard (1...limit).contains(version.size) else { throw OfflinePlaybackStoreError.invalidPayload }
        let fd = WharfOpenLocalChild(parent.fileDescriptor, name, O_RDONLY | O_NONBLOCK)
        guard fd >= 0 else { throw OfflinePlaybackStoreError.notCached }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        func matches() -> Bool {
            var info = stat()
            return fstat(fd, &info) == 0 && info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) && info.st_nlink == 1
                && info.st_uid == geteuid() && DownloadDestination.version(of: info) == version
        }
        guard matches(), Self.named(fd, name), let bytes = try handle.read(upToCount: Int(version.size) + 1),
              bytes.count == version.size, matches() else { throw OfflinePlaybackStoreError.notCached }
        return bytes
    }

    @concurrent func load(_ version: LocalTransferVersion, for entry: OfflinePlaybackEntry) async throws -> CachedMusicCompanion? {
        try Task.checkCancellation()
        let data = try read(Self.name, version: version, limit: CachedMusicCompanion.fileSizes.upperBound)
        return CachedMusicCompanion.decode(data, for: entry)
    }

    struct Merge: Sendable {
        let bytes: Data?
        let filledInfo: CachedMusicInfo?
    }

    @concurrent func merging(_ update: CachedMusicCompanion, for entry: OfflinePlaybackEntry,
                             index: LocalTransferVersion, previous: LocalTransferVersion?) async throws -> Merge? {
        try Task.checkCancellation()
        let data = try read("entry.json", version: index, limit: 16_384)
        let saved = try JSONDecoder().decode(OfflinePlaybackEntry.self, from: data)
        guard saved == entry else { return nil }
        let old: CachedMusicCompanion?
        if let previous { old = try await load(previous, for: entry) } else { old = nil }
        try Task.checkCancellation()
        let merged = old?.merging(update) ?? update
        // Always use the winning cover. Even an identical second delivery can
        // repair a missing row preview without rewriting the player record.
        var filledInfo: CachedMusicInfo?
        if saved.musicInfo?.thumbnail == nil, let cover = merged.cover {
            let info = saved.musicInfo ?? CachedMusicInfo(title: nil, artist: nil, duration: nil, thumbnail: nil)
            let filled = info.fillingThumbnail(from: cover)
            if filled.thumbnail != nil, filled.isValid { filledInfo = filled }
        }
        return Merge(bytes: old == merged ? nil : merged.encoded(for: entry), filledInfo: filledInfo)
    }

    func install(_ bytes: Data, replacing previous: LocalTransferVersion?) throws {
        try publish(bytes, as: Self.name, replacing: previous)
    }

    func replaceIndex(_ bytes: Data, replacing previous: LocalTransferVersion) throws {
        try publish(bytes, as: "entry.json", replacing: previous)
    }

    /// Exclusive private staging, then one descriptor-relative rename. No
    /// failure truncates the previous record or overwrites another cache file.
    private func publish(_ bytes: Data, as destination: String, replacing previous: LocalTransferVersion?) throws {
        let dir = parent.fileDescriptor
        let name = "." + UUID().uuidString
        let fd = WharfCreateCapture(dir, name)
        guard fd >= 0 else { throw OfflinePlaybackStoreError.storageUnavailable }
        defer { _ = unlinkat(dir, name, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                              ofItemAtPath: directory.appendingPathComponent(name).path)
        try handle.write(contentsOf: bytes)
        var staged = stat(), current = stat()
        guard fstat(fd, &staged) == 0, staged.st_size == bytes.count, staged.st_nlink == 1,
              fstatat(dir, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              DownloadDestination.version(of: current) == DownloadDestination.version(of: staged) else {
            throw OfflinePlaybackStoreError.storageUnavailable
        }
        try handle.close()
        if let previous {
            guard fstatat(dir, destination, &current, AT_SYMLINK_NOFOLLOW) == 0, current.st_nlink == 1,
                  DownloadDestination.version(of: current) == previous else { throw OfflinePlaybackStoreError.notCached }
        }
        guard renameatx_np(dir, name, dir, destination, previous == nil ? UInt32(RENAME_EXCL) : 0) == 0 else {
            throw OfflinePlaybackStoreError.storageUnavailable
        }
    }
}
