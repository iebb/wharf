import CryptoKit
import Foundation

/// One writer per app. The caller owns local access; this store never resolves a
/// provider, requests a download, opens a security scope or writes to the source.
actor SyncedLyricsStore {
    enum Failure: Error, Equatable { case invalidSource, invalidLyrics, invalidAlignment, stale, corrupt, capacity }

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
        guard let bytes = try file.read(upToCount: Self.recordLimit + 1), bytes.count <= Self.recordLimit,
              bytes.count > 32 else { throw Failure.corrupt }
        let payload = bytes.dropFirst(32)
        guard bytes.prefix(32).elementsEqual(SHA256.hash(data: payload)),
              let saved = try? JSONDecoder().decode(Saved.self, from: payload),
              saved.key == key, saved.version.valid, saved.producer.valid else { throw Failure.corrupt }
        guard saved.format == Self.format else { return nil }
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

    private func token(_ field: String) throws -> String {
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

    /// Only an explicit ｜base《kana》 licenses skipping a reading. Parenthetical
    /// kana after a word may instead be an ad-lib: keep that entire line original.
    private func rubySpans(in text: String) throws -> [Ruby] {
        func isKana(_ character: Character) -> Bool {
            guard character.isLetter, let scalar = character.unicodeScalars.first else { return false }
            switch scalar.value {
            case 0x3041...0x309F, 0x30A1...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F: return true
            default: return false
            }
        }
        var spans = [Ruby]()
        var i = text.startIndex
        while i < text.endIndex {
            let next = text.index(after: i)
            if text[i] == "｜", let open = text[next...].firstIndex(where: { !$0.isLetter && !$0.isNumber }), text[open] == "《" {
                let reading = text.index(after: open)
                guard next < open, let close = text[reading...].firstIndex(of: "》"), reading < close,
                      text[reading..<close].allSatisfy(isKana) else { throw Failure.invalidAlignment }
                let end = text.index(after: close)
                spans.append(Ruby(whole: i..<end, base: next..<open))
                i = end
                continue
            }
            if "（(《".contains(text[i]), i > text.startIndex, text[text.index(before: i)].isLetter,
               next < text.endIndex, isKana(text[next]) { throw Failure.invalidAlignment }
            i = next
        }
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
        let manager = FileManager.default
        guard manager.fileExists(atPath: directory.path) else { return false }
        guard try manager.attributesOfItem(atPath: directory.path)[.type] as? FileAttributeType == .typeDirectory
        else { throw Failure.corrupt }
        return true
    }

    private func exists(_ url: URL) throws -> Bool {
        let manager = FileManager.default
        guard try hasDirectory(), manager.fileExists(atPath: url.path) else { return false }
        guard try manager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular
        else { throw Failure.corrupt }
        return true
    }

    private func write(_ saved: Saved, for recording: Recording) throws {
        let payload = try JSONEncoder().encode(saved)
        let data = Data(SHA256.hash(data: payload)) + payload
        guard data.count <= Self.recordLimit, data.count <= byteLimit else { throw Failure.capacity }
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

        // Never silently evict another saved lyric. Allow a retry to replace
        // its own corrupt entry; leave a previous good one intact on failure.
        let entries = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey])
        guard entries.count < 4_096 || replacing else { throw Failure.capacity }
        var remaining = byteLimit - data.count
        for entry in entries where entry.lastPathComponent != saved.key {
            guard let size = try entry.resourceValues(forKeys: [.fileSizeKey]).fileSize, (0...remaining).contains(size)
            else { throw Failure.capacity }
            remaining -= size
        }
        try recording.verify()
        try Task.checkCancellation()
        #if os(iOS)
        try data.write(to: destination, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: destination, options: .atomic)
        #endif
    }
}
