import CryptoKit
import Foundation
import Synchronization

/// What Wharf learned from a file's header, kept so it isn't read again.
struct MediaDetails: Codable, Equatable, Sendable {
    /// Date taken, when the photo says.
    var date: Date?
    var duration: Double?
    var title: String?
    var artist: String?
    var album: String?
    var albumArtist: String?
    var track: Int?
    var disc: Int?
    var year: Int?
    var hasThumbnail = false
    /// Present only for an unprotected app-local song, tied to the version
    /// checked by the folder reader. Legacy or partial metadata is not proof.
    var playlistVersion: LocalTransferVersion?

    /// A listing time can be rounded to the second. A cache hit is not a
    /// verified song if the actual file was replaced under the same key.
    func matchesLocalSong(_ file: FileRef, root: URL) -> Bool {
        playlistVersion == HistoryFile.version(file, root: root)
    }
    /// Only the date was read, for a folder's month headers; a cell still
    /// reads its own header. Optional so records cached earlier still decode.
    var dateOnly: Bool?
    /// A small remote photo with no preview of its own, waiting for a network
    /// that isn't expensive or constrained to be read whole for one.
    var previewPending: Bool?
}

struct MediaRecord: Sendable {
    var details: MediaDetails
    /// JPEG, already oriented and sized for a cell.
    var thumbnail: Data?
}

/// On-device cache of thumbnails, artwork and track details with a size cap.
/// Each file has a small details record and, if one was made, a JPEG. The
/// least recently used files go first once the cap is passed.
final class MediaDetailsCache: Sendable {
    static let shared = MediaDetailsCache(
        directory: FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("MediaDetails", isDirectory: true),
        capacity: 200 << 20
    )

    let directory: URL
    let capacity: Int64

    private struct Entry { var size: Int64; var used: Date }
    private struct State {
        var indexed = false
        var entries: [String: Entry] = [:]
        var total: Int64 = 0
    }
    private let state = Mutex(State())
    // Clear and the final Music write must not pass one another. Reading the
    // epoch from a row never waits on file I/O; nil means a clear is underway.
    private let musicWrites = Mutex(())
    private let epoch = Mutex<UUID?>(UUID())
    var musicGeneration: UUID? { epoch.withLock { $0 } }

    init(directory: URL, capacity: Int64) {
        self.directory = directory
        self.capacity = capacity
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Location, path, size and modification date: an edited file gets a new key.
    static func key(location: LocationRef, path: String, size: Int64?, modTime: String?) -> String {
        let raw = [FolderViewStore.folderKey(location, path: path), size.map(String.init) ?? "", modTime ?? ""].joined(separator: "\u{1F}")
        return SHA256.hash(data: Data(raw.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // Unbound references can still be compared, never admitted for I/O.
    private static let unbound = UUID()

    /// Music listing paths may be relative to the folder being listed. Use
    /// separate fields for the location, directory and exact file identity.
    /// Never reuse old ambiguous music records (including old root entries).
    static func musicKey(location: LocationRef, scope: MusicScope?, directory: String, name: String, size: Int64?, modTime: String?) -> String {
        let namespace: String
        switch location {
        // Older local records never checked playability or content protection.
        case .local: namespace = "wharf-local-music-v4"
        case .shareInbox: namespace = "wharf-music-v2"
        case .connection, .folder:
            namespace = "wharf-music-v3:" + (scope?.id ?? unbound).uuidString
        }
        let fields = [namespace, FolderViewStore.folderKey(location, path: ""),
                      directory, name, size.map(String.init) ?? "", modTime ?? ""]
        let key = fields.map { "\($0.utf8.count):\($0)" }.joined()
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func detailsURL(_ key: String) -> URL { directory.appendingPathComponent(key + ".json") }
    private func imageURL(_ key: String) -> URL { directory.appendingPathComponent(key + ".jpg") }

    func details(for key: String, touch shouldTouch: Bool = true) -> MediaDetails? {
        guard let data = try? Data(contentsOf: detailsURL(key)),
              let details = try? JSONDecoder().decode(MediaDetails.self, from: data) else { return nil }
        if shouldTouch { touch(key) }
        return details
    }

    func record(for key: String, touch: Bool = true) -> MediaRecord? {
        guard let generation = musicGeneration, let details = details(for: key, touch: touch) else { return nil }
        let thumbnail = details.hasThumbnail ? try? Data(contentsOf: imageURL(key)) : nil
        guard generation == musicGeneration else { return nil }
        return MediaRecord(details: details, thumbnail: thumbnail)
    }

    func storeMusic(_ record: MediaRecord, for key: String, ifCurrent: () -> Bool) {
        musicWrites.withLock { _ in
            if ifCurrent() { store(record, for: key) }
        }
    }

    func store(_ record: MediaRecord, for key: String) {
        var details = record.details
        details.hasThumbnail = record.thumbnail != nil
        guard let json = try? JSONEncoder().encode(details) else { return }
        index()
        var size = Int64(json.count)
        try? json.write(to: detailsURL(key), options: .atomic)
        if let thumbnail = record.thumbnail {
            try? thumbnail.write(to: imageURL(key), options: .atomic)
            size += Int64(thumbnail.count)
        } else {
            try? FileManager.default.removeItem(at: imageURL(key))
        }
        let evict: [String] = state.withLock { state in
            state.total -= state.entries[key]?.size ?? 0
            state.entries[key] = Entry(size: size, used: Date())
            state.total += size
            guard state.total > capacity else { return [] }
            // Trim to 90% so every store past the cap doesn't evict again.
            var victims: [String] = []
            for (candidate, entry) in state.entries.sorted(by: { $0.value.used < $1.value.used }) where state.total > capacity * 9 / 10 {
                guard candidate != key else { continue }
                victims.append(candidate)
                state.total -= entry.size
                state.entries[candidate] = nil
            }
            return victims
        }
        for victim in evict {
            try? FileManager.default.removeItem(at: detailsURL(victim))
            try? FileManager.default.removeItem(at: imageURL(victim))
        }
    }

    var totalBytes: Int64 {
        index()
        return state.withLock { $0.total }
    }

    func clear() {
        musicWrites.withLock { _ in
            epoch.withLock { $0 = nil }
            state.withLock { $0 = State(indexed: true) }
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            epoch.withLock { $0 = UUID() }
        }
        Task { @MainActor in MediaFolderStore.cacheCleared(self) }
    }

    /// Last use is the details file's modification date, so it survives a relaunch.
    private func touch(_ key: String) {
        let now = Date()
        state.withLock { $0.entries[key]?.used = now }
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: detailsURL(key).path)
    }

    /// Reads sizes and last-used dates once per launch.
    private func index() {
        guard !state.withLock({ $0.indexed }) else { return }
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        var entries: [String: Entry] = [:]
        for file in files {
            let values = try? file.resourceValues(forKeys: Set(keys))
            let key = file.deletingPathExtension().lastPathComponent
            var entry = entries[key] ?? Entry(size: 0, used: .distantPast)
            entry.size += Int64(values?.fileSize ?? 0)
            entry.used = max(entry.used, values?.contentModificationDate ?? .distantPast)
            entries[key] = entry
        }
        state.withLock { state in
            guard !state.indexed else { return }
            state.indexed = true
            for (key, entry) in entries where state.entries[key] == nil {
                state.entries[key] = entry
                state.total += entry.size
            }
        }
    }
}
