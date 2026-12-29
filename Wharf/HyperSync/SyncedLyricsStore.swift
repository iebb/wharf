import CryptoKit
import Darwin
import Foundation

/// One writer per app. The caller owns local access; this store never resolves a
/// provider, requests a download, opens a security scope or writes to the source.
actor SyncedLyricsStore {
    enum Failure: Error, Equatable { case invalidSource, invalidLyrics, invalidAlignment, stale, corrupt, unsupportedFormat, capacity }

    /// Map HistoryFile.version exactly. Alternatively use the digest of *all*
    /// authorized local bytes under a retained lease, never sampled audio.
    enum Version: Codable, Sendable, Equatable {
        case local(device: Int32, inode: UInt64, size: Int64, changedSeconds: Int64,
                   changedNanoseconds: Int64, modifiedSeconds: Int64, modifiedNanoseconds: Int64)
        case complete(size: Int64, sha256: Data)

        var valid: Bool {
            switch self {
            case let .local(_, inode, size, _, cns, _, mns):
                return inode > 0 && size > 0 && (0..<1_000_000_000).contains(cns) && (0..<1_000_000_000).contains(mns)
            case let .complete(size, digest): return size > 0 && digest.count == 32
            }
        }
    }

    struct Recording: Sendable {
        let scope: String      // Stable owner/access generation, not a display label.
        let id: String         // Exact persistent item ID within scope, not the queue UUID.
        let version: Version
        // Fresh local check only. Return nil for partial, unavailable or revoked media.
        let currentVersion: @Sendable () throws -> Version?

        fileprivate func verify() throws {
            guard version.valid else { throw Failure.invalidSource }
            guard try currentVersion() == version else { throw Failure.stale }
        }
    }

    struct Producer: Codable, Sendable, Equatable {
        let modelVersion: String // Public build identifier, not a package URL.
        let algorithmVersion: Int

        fileprivate var valid: Bool {
            (1...128).contains(modelVersion.utf8.count) && algorithmVersion > 0 && modelVersion.allSatisfy {
                $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0))
            }
        }
    }

    struct Line: Codable, Sendable, Equatable {
        let sequence: Int
        let text: String
        let time: Double?      // Original LRC time in seconds, including empty gap markers.

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.sequence == rhs.sequence && lhs.time == rhs.time && lhs.text.utf8.elementsEqual(rhs.text.utf8)
        }
    }

    struct Original: Codable, Sendable, Equatable {
        enum Source: String, Codable, Sendable { case embedded, sidecar, lrclib, lyricsServer }
        let source: Source
        let text: String       // Unmodified source including tags, whitespace and line breaks.
        let lines: [Line]     // Display order, including repeated occurrences.

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.source == rhs.source && lhs.text.utf8.elementsEqual(rhs.text.utf8) && lhs.lines == rhs.lines
        }
    }

    struct Word: Codable, Sendable, Equatable {
        let location, length: Int // UTF-16 in the corresponding original display line.
        let start, end: Double
    }

    struct LineTiming: Codable, Sendable, Equatable {
        let start, end: Double
        let words: [Word]
    }

    struct Alignment: Codable, Sendable, Equatable {
        let duration: Double   // Actual decoded seconds. All intervals are half-open.
        let lines: [LineTiming?] // Exactly one slot per original line; nil explicitly keeps original.
    }

    struct Highlight: Sendable, Equatable {
        let sequence: Int
        let word: Word
    }

    struct Saved: Codable, Sendable, Equatable {
        let format: Int
        let producer: Producer
        fileprivate let key: String
        fileprivate let version: Version
        let original: Original
        let alignment: Alignment
        fileprivate(set) var useSyncedTiming: Bool

        /// A translation and vocal at one cue remain a single untouched
        /// group. They are never candidates for a new word clock, but do not
        /// veto unrelated rows. This is shared by the menu and atomic save.
        func repairableSlots(restoredCues: [Double] = []) -> Set<Int> {
            guard original.lines.count == alignment.lines.count else { return [] }
            var previous = -Double.infinity
            var reserved = Set(restoredCues)
            for row in original.lines {
                guard let t = row.time else { continue }
                guard t >= previous else { return [] }
                if t == previous { reserved.insert(t) }
                previous = t
            }
            var slots = Set<Int>()
            for (i, row) in original.lines.enumerated() {
                guard alignment.lines[i] == nil, let t = row.time, t < alignment.duration,
                      !reserved.contains(t), SyncedLyricsStore.isLyricRow(row.text) else { continue }
                slots.insert(i)
            }
            return slots
        }

        /// Stateless on seek. A skipped line retains its original cues but
        /// never invents a word time or keeps the last word lit over a gap.
        func highlight(at seconds: Double) -> Highlight? {
            guard useSyncedTiming, seconds.isFinite, seconds >= 0, seconds < alignment.duration else { return nil }
            for (source, timing) in zip(original.lines, alignment.lines) {
                guard let timing else { continue }
                if seconds < timing.start { break }
                if seconds >= timing.end { continue }
                return timing.words.first { $0.start <= seconds && seconds < $0.end }
                    .map { Highlight(sequence: source.sequence, word: $0) }
            }
            return nil
        }
    }

    static let localScope = "wharf-local-v1"
    private static let format = 1
    private static let recordLimit = 2 * 1_024 * 1_024
    private let directory: URL
    private let byteLimit: Int
    private var pending: [String: (ticket: UUID, version: Version)] = [:]

    init(applicationSupport: URL = .applicationSupportDirectory, byteLimit: Int = 128 * 1_024 * 1_024) {
        directory = applicationSupport.appendingPathComponent("WharfSyncedLyrics", isDirectory: true)
        self.byteLimit = max(0, byteLimit)
    }

    /// Return only after durable publication. After inference, return the fresh
    /// original, or nil if the source, authorization or active request went away.
    @discardableResult
    func synchronize(_ recording: Recording, original: Original, producer: Producer,
                     currentOriginal: @Sendable () async -> Original?,
                     align: @Sendable () async throws -> Alignment) async throws -> Saved {
        try Task.checkCancellation()
        let key = try key(for: recording)
        guard producer.valid else { throw Failure.invalidSource }
        guard pending.count < 8 || pending[key] != nil else { throw Failure.capacity }
        try validate(original)
        try recording.verify()
        let ticket = UUID()
        pending[key] = (ticket, recording.version)
        defer { if pending[key]?.ticket == ticket { pending[key] = nil } }
        let result = try await align()
        try Task.checkCancellation()
        guard pending[key]?.ticket == ticket else { throw Failure.stale }
        try validate(result, for: original)
        let current = await currentOriginal()
        try Task.checkCancellation()
        guard pending[key]?.ticket == ticket, current == original else { throw Failure.stale }
        let saved = Saved(format: Self.format, producer: producer, key: key, version: recording.version,
                          original: original, alignment: result, useSyncedTiming: true)
        try write(saved, for: recording)
        return saved
    }

    /// Compare and replace the entire enabled v1 save. A valid result that
    /// does not strictly extend its clock leaves the record untouched.
    func improve(_ recording: Recording, expected: Saved, producer: Producer, result: Alignment,
                 currentOriginal: @Sendable () async -> Original?) async throws -> Saved? {
        try Task.checkCancellation()
        let key = try key(for: recording)
        guard producer.valid, producer.algorithmVersion == 2 else { throw Failure.invalidSource }
        guard expected.useSyncedTiming, expected.producer.algorithmVersion == 1,
              expected.producer.modelVersion == producer.modelVersion, expected.key == key,
              expected.version == recording.version else { throw Failure.stale }
        guard pending.count < 8 || pending[key] != nil else { throw Failure.capacity }
        try recording.verify()
        guard try read(key) == expected else { throw Failure.stale }
        guard result.duration == expected.alignment.duration else { throw Failure.invalidAlignment }
        try validate(result, for: expected.original)
        let better = addsTiming(result, to: expected)
        try Task.checkCancellation()

        let ticket = UUID()
        pending[key] = (ticket, recording.version)
        defer { if pending[key]?.ticket == ticket { pending[key] = nil } }
        let current = await currentOriginal()
        try Task.checkCancellation()
        guard pending[key]?.ticket == ticket, current == expected.original else { throw Failure.stale }
        // A removal, preference change or another save need not change the audio.
        // No suspension between comparing the full record and atomic publication.
        try recording.verify()
        try Task.checkCancellation()
        guard better else {
            guard try read(key) == expected else { throw Failure.stale }
            return nil
        }
        let saved = Saved(format: expected.format, producer: producer, key: key, version: recording.version,
                          original: expected.original, alignment: result, useSyncedTiming: true)
        try write(saved, for: recording, replacing: expected)
        return saved
    }

    /// Both alignments have already passed structural validation. Compare by
    /// occurrence, not spelling or sequence ID. A nil slot keeps its original
    /// cue (even a blank); a half-open highlight may end but not start there.
    private func addsTiming(_ result: Alignment, to expected: Saved) -> Bool {
        var added = false
        let eligible = expected.repairableSlots()
        guard !eligible.isEmpty else { return false }
        var unresolved = -Double.infinity, end = 0.0
        for (i, line) in expected.original.lines.enumerated() {
            let old = expected.alignment.lines[i]
            if let old, result.lines[i] != old { return false }
            if let timing = result.lines[i] {
                guard timing.start > unresolved else { return false }
                end = timing.end
                if old == nil {
                    guard eligible.contains(i) else { return false }
                    added = true
                }
            } else if let cue = line.time {
                guard end <= cue else { return false }
                unresolved = cue
            }
        }
        return added
    }

    nonisolated static func isLyricRow(_ text: String) -> Bool {
        guard text.contains(where: { $0.isLetter || $0.isNumber }) else { return false }
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch (line.first, line.last) {
        case ("[", "]"), ("【", "】"), ("［", "］"), (_, ":"), (_, "："): return false
        default: break
        }
        let credit = #/(?i)(?:lyrics|music|arranged|produced|composed|written|mixed|mastered)\s+by\b|(?:artist|title|lyrics|music|作詞|作词|作曲|編曲|编曲|歌|작사|작곡|편곡)\s*[:：]/#
        let section = #/(?i)[(（]?\s*(?:verse|chorus|bridge|intro|outro|pre[- ]?chorus|hook|interlude|solo|instrumental|間奏|间奏|前奏|尾奏|副歌|主歌|桥段)(?:\s*\d+)?\s*[)）]?/#
        return line.prefixMatch(of: credit) == nil && line.wholeMatch(of: section) == nil
    }

    /// Pass the current lyric revision when available. With no lyric source
    /// offline, the verified recording can reopen its private saved original.
    func load(_ recording: Recording, matching original: Original? = nil) throws -> Saved? {
        try Task.checkCancellation()
        let key = try key(for: recording)
        try recording.verify()
        guard let saved = try read(key), saved.version == recording.version else { return nil }
        if let original, original != saved.original { return nil }
        try recording.verify()
        try Task.checkCancellation()
        return saved
    }

    private func read(_ key: String) throws -> Saved? {
        let url = directory.appendingPathComponent(key)
        guard try exists(url) else { return nil }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        return try read(key, from: file)
    }

    private func read(_ key: String, from file: FileHandle) throws -> Saved? {
        guard let bytes = try file.read(upToCount: Self.recordLimit + 1), bytes.count <= Self.recordLimit,
              bytes.count > 32 else { throw Failure.corrupt }
        let payload = bytes.dropFirst(32)
        guard bytes.prefix(32).elementsEqual(SHA256.hash(data: payload)),
              let saved = try? JSONDecoder().decode(Saved.self, from: payload),
              saved.key == key, saved.version.valid, saved.producer.valid else { throw Failure.corrupt }
        guard saved.format == Self.format else { throw Failure.unsupportedFormat }
        do {
            try validate(saved.original)
            try validate(saved.alignment, for: saved.original)
        } catch { throw Failure.corrupt }
        return saved
    }

    @discardableResult
    func setUseSyncedTiming(_ enabled: Bool, for recording: Recording, matching original: Original) throws -> Saved {
        guard var saved = try load(recording, matching: original) else { throw Failure.stale }
        pending[saved.key] = nil
        saved.useSyncedTiming = enabled
        try write(saved, for: recording)
        return saved
    }

    /// A removed source can no longer be opened. Fence only that version's
    /// work and never let its delayed removal erase a newer replacement.
    func remove(_ recording: Recording) throws {
        try Task.checkCancellation()
        let key = try key(for: recording)
        guard recording.version.valid else { throw Failure.invalidSource }
        if pending[key]?.version == recording.version { pending[key] = nil }
        let url = directory.appendingPathComponent(key)
        guard try exists(url) else { return }
        do {
            guard try read(key)?.version == recording.version else { throw Failure.stale }
        } catch Failure.corrupt { /* Explicit deletion can also clean a damaged record. */ }
        try Task.checkCancellation()
        try FileManager.default.removeItem(at: url)
    }

    /// Only for a confirmed, single-file mutation in the app's own local root.
    /// Keep this receipt in memory only for the lifetime of the engine operation.
    /// No reverse index, persisted paths or inference from missing files.
    struct LocalChange: Sendable {
        fileprivate let key: String
        let version: Version
        fileprivate let url: URL
        fileprivate let source, parent, record: FileHandle
        fileprivate let rename: (key: String, url: URL)?
    }

    private static func version(_ file: stat) -> Version {
        .local(device: file.st_dev, inode: file.st_ino, size: file.st_size,
               changedSeconds: Int64(file.st_ctimespec.tv_sec), changedNanoseconds: Int64(file.st_ctimespec.tv_nsec),
               modifiedSeconds: Int64(file.st_mtimespec.tv_sec), modifiedNanoseconds: Int64(file.st_mtimespec.tv_nsec))
    }

    // A successful lookup can also match the OLD spelling on a case-insensitive
    // volume. Check the actual leaf on the open descriptor without listing siblings.
    private static func hasName(_ file: FileHandle, _ name: String) -> Bool {
        var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX))
        guard bytes.withUnsafeMutableBytes({ Darwin.fcntl(file.fileDescriptor, F_GETPATH, $0.baseAddress!) }) == 0,
              let leaf = bytes.prefix(while: { $0 != 0 }).split(separator: UInt8(ascii: "/")).last else { return false }
        return leaf.elementsEqual(name.utf8)
    }

    private static func pin(_ url: URL, directory: Bool = false) -> FileHandle? {
        var path = url.path(percentEncoded: false)
        guard url.isFileURL, url.host?.isEmpty != false, path.hasPrefix("/"), !path.utf8.contains(0),
              !path.split(separator: "/").contains("..") else { return nil }
        // Spell Apple's trusted container prefix directly; never resolve a link
        // in the library, including the root itself or any ancestor of the file.
        if path.hasPrefix("/var/") || path.hasPrefix("/tmp/") { path = "/private" + path }
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY | (directory ? O_DIRECTORY : 0))
        guard fd >= 0 else { return nil }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// No suspension between the caller's authorization check and dispatch.
    /// An ordinary unsynced file costs just a lookup of its opaque record.
    nonisolated func prepareLocalChange(root: URL, path: String, renamedTo: String? = nil) -> LocalChange? {
        guard !Task.isCancelled, (1...1024).contains(path.utf8.count) else { return nil }
        // Validate separators at the byte boundary used by Darwin, not as graphemes.
        let parts = path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        guard !path.utf8.contains(0), !path.utf8.contains(UInt8(ascii: "\\")),
              parts.allSatisfy({ !$0.isEmpty && $0.first != UInt8(ascii: ".") }),
              let leaf = parts.last, let key = try? token(Self.localScope) + "." + token(path),
              let record = Self.pin(directory.appending(path: key, directoryHint: .notDirectory)) else { return nil }
        let name = String(decoding: leaf, as: UTF8.self)
        let url = root.appending(path: path, directoryHint: .notDirectory)
        var rename: (key: String, url: URL)?
        if let renamedTo {
            let newPath = String(decoding: path.utf8.dropLast(leaf.count), as: UTF8.self) + renamedTo
            guard !renamedTo.isEmpty, renamedTo.utf8.first != UInt8(ascii: "."), !renamedTo.utf8.contains(0),
                  !renamedTo.utf8.contains(UInt8(ascii: "/")), !renamedTo.utf8.contains(UInt8(ascii: "\\")),
                  !renamedTo.utf8.elementsEqual(leaf), newPath.utf8.count <= 1024,
                  let newKey = try? token(Self.localScope) + "." + token(newPath) else { return nil }
            rename = (newKey, root.appending(path: newPath, directoryHint: .notDirectory))
        }
        var file = stat(), entry = stat()
        guard let parent = Self.pin(url.deletingLastPathComponent(), directory: true), let source = Self.pin(url),
              Darwin.fstat(source.fileDescriptor, &file) == 0, file.st_nlink == 1, file.st_size > 0,
              file.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              Darwin.fstatat(parent.fileDescriptor, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              entry.st_dev == file.st_dev, entry.st_ino == file.st_ino, Self.hasName(source, name) else { return nil }
        return LocalChange(key: key, version: Self.version(file), url: url, source: source, parent: parent, record: record, rename: rename)
    }

    /// Reopen under the authorized root AND check the pinned sibling directory.
    private func sibling(_ change: LocalChange, at url: URL) -> stat? {
        var file = stat(), entry = stat()
        let name = url.lastPathComponent
        guard let target = Self.pin(url), Self.hasName(target, name),
              Darwin.fstat(target.fileDescriptor, &file) == 0, file.st_nlink == 1,
              file.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              Darwin.fstatat(change.parent.fileDescriptor, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
              entry.st_nlink == 1, Self.version(entry) == Self.version(file) else { return nil }
        return file
    }

    /// Rename and unlink can change ctime but not the device, inode, length or mtime.
    private func unchanged(_ file: stat, since change: LocalChange) -> Bool {
        guard case let .local(device, inode, size, _, _, seconds, nanos) = change.version else { return false }
        return file.st_dev == device && file.st_ino == inode && file.st_size == size &&
            Int64(file.st_mtimespec.tv_sec) == seconds && Int64(file.st_mtimespec.tv_nsec) == nanos
    }

    private func renamedVersion(_ change: LocalChange, at url: URL) -> Version? {
        guard let file = sibling(change, at: url), unchanged(file, since: change) else { return nil }
        return Self.version(file)
    }

    /// Publish exclusively, then reopen and verify before retiring the old key.
    /// On any interruption prefer two copies to losing the user's only save.
    private func migrate(_ saved: Saved, change: LocalChange, key: String, url: URL, shelf: FileHandle) throws -> Bool {
        guard pending[key] == nil, let version = renamedVersion(change, at: url) else { return false }
        let moved = Saved(format: saved.format, producer: saved.producer, key: key, version: version,
                          original: saved.original, alignment: saved.alignment, useSyncedTiming: saved.useSyncedTiming)
        let bytes = try encode(moved)
        try checkCapacity(bytes.count, key: change.key, replacing: true)
        let stage = "." + UUID().uuidString
        let staging = directory.appending(path: stage, directoryHint: .notDirectory)
        let fd = shelf.fileDescriptor
        try publish(bytes, to: staging)
        defer { _ = Darwin.unlinkat(fd, stage, 0) }
        guard let staged = Self.pin(staging), Darwin.fsync(staged.fileDescriptor) == 0,
              !Task.isCancelled, renamedVersion(change, at: url) == version,
              renameatx_np(fd, stage, fd, key, UInt32(RENAME_EXCL)) == 0, Darwin.fsync(fd) == 0,
              let published = Self.pin(directory.appending(path: key, directoryHint: .notDirectory)),
              try read(key, from: published) == moved else { return false }
        return renamedVersion(change, at: url) == version
    }

    /// Only after engine success. Delete/replacement needs proof of unlink;
    /// rename must carry the entire save and never falls back to deletion.
    func finishLocalChange(_ change: LocalChange, replacementSize: Int64? = nil) {
        var source = stat(), record = stat()
        let parent = change.parent.fileDescriptor
        func stillPublished(in shelf: FileHandle) -> Bool {
            var entry = stat()
            return Darwin.fstatat(shelf.fileDescriptor, change.key, &entry, AT_SYMLINK_NOFOLLOW) == 0 &&
                entry.st_dev == record.st_dev && entry.st_ino == record.st_ino
        }
        // Order the local directory mutation before disposal on the same volume.
        guard !Task.isCancelled, Darwin.fstat(change.record.fileDescriptor, &record) == 0, record.st_nlink == 1,
              record.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              let shelf = Self.pin(directory, directory: true), stillPublished(in: shelf),
              let saved = try? read(change.key, from: change.record), saved.version == change.version,
              Darwin.fsync(parent) == 0, Darwin.fstat(change.source.fileDescriptor, &source) == 0,
              record.st_dev == source.st_dev else { return }
        if let rename = change.rename {
            guard source.st_nlink == 1,
                  (try? migrate(saved, change: change, key: rename.key, url: rename.url, shelf: shelf)) == true else { return }
        } else {
            guard source.st_nlink == 0 else { return }
            if let replacementSize {
                guard unchanged(source, since: change), sibling(change, at: change.url)?.st_size == replacementSize else { return }
            }
        }
        guard stillPublished(in: shelf), !Task.isCancelled else { return }
        if pending[change.key]?.version == change.version { pending[change.key] = nil }
        _ = Darwin.unlinkat(shelf.fileDescriptor, change.key, 0)
    }

    /// For source/account removal. Revoked generations must never be reused.
    func removeAll(in scope: String) throws {
        let prefix = try token(scope) + "."
        pending = pending.filter { !$0.key.hasPrefix(prefix) }
        guard try hasDirectory() else { return }
        let manager = FileManager.default
        for url in try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where url.lastPathComponent.hasPrefix(prefix) && url.lastPathComponent.count == prefix.count + 64 {
            if try exists(url) { try manager.removeItem(at: url) }
        }
    }

    private func key(for recording: Recording) throws -> String {
        try token(recording.scope) + "." + token(recording.id)
    }

    private nonisolated func token(_ field: String) throws -> String {
        guard (1...8_192).contains(field.utf8.count), !field.allSatisfy(\.isWhitespace) else { throw Failure.invalidSource }
        return SHA256.hash(data: Data(field.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func validate(_ original: Original) throws {
        guard (1...262_144).contains(original.text.utf8.count), (1...2_048).contains(original.lines.count),
              !original.text.allSatisfy(\.isWhitespace), Set(original.lines.map(\.sequence)).count == original.lines.count
        else { throw Failure.invalidLyrics }
        var remaining = 262_144
        for line in original.lines {
            let count = line.text.utf8.count
            guard count <= min(8_192, remaining), line.time?.isFinite != false, (line.time ?? 0) >= 0
            else { throw Failure.invalidLyrics }
            remaining -= count
        }
    }

    private struct Ruby {
        let whole: Range<String.Index>
        let base: Range<String.Index>
    }

    /// Only authored, timing-compatible notation can collapse to a single
    /// source word. Display suggestions must never change a saved alignment.
    private func rubySpans(in text: String) throws -> [Ruby] {
        var spans = [Ruby]()
        var cursor = text.startIndex
        func checkGap(to end: String.Index) throws {
            // Match the tokenizer's abstention for ambiguous parentheses or
            // incomplete ruby, even if a proposed word covers the entire gap.
            guard cursor <= end, !text[cursor..<end].unicodeScalars.contains(where: {
                "()（）《》".unicodeScalars.contains($0)
            }) else { throw Failure.invalidAlignment }
        }
        for annotation in LyricAnnotation.parse(text) {
            guard annotation.supportsTiming, let whole = Range(annotation.source, in: text),
                  let base = Range(annotation.base, in: text) else { throw Failure.invalidAlignment }
            try checkGap(to: whole.lowerBound)
            spans.append(Ruby(whole: whole, base: base))
            cursor = whole.upperBound
        }
        try checkGap(to: text.endIndex)
        return spans
    }

    private func validate(_ alignment: Alignment, for original: Original) throws {
        guard alignment.duration.isFinite, alignment.duration > 0, alignment.lines.count == original.lines.count
        else { throw Failure.invalidAlignment }
        var wordCount = 0
        var previousEnd = 0.0
        for (source, timing) in zip(original.lines, alignment.lines) {
            guard let timing else { continue }
            guard timing.start >= previousEnd, timing.start < timing.end, timing.end <= alignment.duration,
                  !timing.words.isEmpty, timing.words.count <= 16_384 - wordCount else { throw Failure.invalidAlignment }
            wordCount += timing.words.count
            previousEnd = timing.end
            // Only whole graphemes are legal boundaries. Do not search for a
            // word by value: both words and entire lines may repeat.
            let text = source.text
            var boundary = [Int: String.Index]()
            var offset = 0
            for index in text.indices {
                boundary[offset] = index
                offset += text[index].utf16.count
            }
            boundary[offset] = text.endIndex
            var rubies = try rubySpans(in: text)[...]
            var cursor = text.startIndex
            var time = timing.start
            for word in timing.words {
                guard word.start >= time, word.start < word.end, word.end <= timing.end,
                      word.length > 0, word.location >= 0, word.location <= offset - word.length,
                      let from = boundary[word.location], let to = boundary[word.location + word.length],
                      from >= cursor, !text[from..<to].allSatisfy(\.isWhitespace) else { throw Failure.invalidAlignment }
                var covered = from..<to
                if let ruby = rubies.first, to > ruby.whole.lowerBound {
                    guard covered == ruby.base else { throw Failure.invalidAlignment }
                    // Consume the annotation once, but leave the stored word's
                    // raw UTF-16 range on the base and only the base.
                    covered = ruby.whole
                    rubies.removeFirst()
                }
                guard covered.lowerBound >= cursor,
                      !text[cursor..<covered.lowerBound].contains(where: { $0.isLetter || $0.isNumber })
                else { throw Failure.invalidAlignment }
                cursor = covered.upperBound
                time = word.end
            }
            guard rubies.isEmpty, !text[cursor...].contains(where: { $0.isLetter || $0.isNumber })
            else { throw Failure.invalidAlignment }
        }
        guard wordCount > 0 else { throw Failure.invalidAlignment }
    }

    private func hasDirectory() throws -> Bool {
        guard directory.isFileURL, (directory.host ?? "").isEmpty else { throw Failure.invalidSource }
        return try exists(directory, type: .typeDirectory)
    }

    private func exists(_ url: URL) throws -> Bool {
        try hasDirectory() && exists(url, type: .typeRegular)
    }

    // fileExists can also return false for an inaccessible entry. Only a
    // confirmed absence permits the ordinary no-save lookup path.
    private func exists(_ url: URL, type: FileAttributeType) throws -> Bool {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == type else { throw Failure.corrupt }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    private func encode(_ saved: Saved) throws -> Data {
        let payload = try JSONEncoder().encode(saved)
        let data = Data(SHA256.hash(data: payload)) + payload
        guard data.count <= Self.recordLimit, data.count <= byteLimit else { throw Failure.capacity }
        return data
    }

    private func write(_ saved: Saved, for recording: Recording, replacing expected: Saved? = nil) throws {
        let data = try encode(saved)
        let manager = FileManager.default
        var root = directory
        if try !hasDirectory() {
            try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        let destination = root.appendingPathComponent(saved.key)
        let replacing = try exists(destination)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        var privacy = URLResourceValues()
        privacy.isExcludedFromBackup = true
        try root.setResourceValues(privacy)

        try checkCapacity(data.count, key: saved.key, replacing: replacing)
        try recording.verify()
        // Capacity inspection and source verification can perform substantial
        // I/O. A repair is allowed to publish only over its exact baseline.
        if let expected, try read(saved.key) != expected { throw Failure.stale }
        try publish(data, to: destination)
    }

    private func checkCapacity(_ count: Int, key: String, replacing: Bool) throws {
        // Never silently evict another saved lyric. Allow a retry to replace
        // its own corrupt entry; leave a previous good one intact on failure.
        let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        guard entries.count < 4_096 || replacing else { throw Failure.capacity }
        var remaining = byteLimit - count
        for entry in entries where entry.lastPathComponent != key {
            guard let size = try entry.resourceValues(forKeys: [.fileSizeKey]).fileSize, (0...remaining).contains(size)
            else { throw Failure.capacity }
            remaining -= size
        }
    }

    private func publish(_ data: Data, to destination: URL) throws {
        try Task.checkCancellation()
        #if os(iOS)
        try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: destination, options: .atomic)
        #endif
    }
}
