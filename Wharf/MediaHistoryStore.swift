import AVFoundation
import Darwin
import Foundation
import Observation
import UIKit

enum MediaHistoryError: LocalizedError, Equatable {
    case changed, unavailable

    var errorDescription: String? {
        switch self {
        case .changed: String(localized: "This file has changed. Open it again from its folder.")
        case .unavailable: String(localized: "This file is no longer available. It may have been moved or deleted.")
        }
    }
}

/// Only the app's own Files tree. An engine spec of kind "local" can
/// also be an external security-scoped folder or a temporary share inbox.
enum HistoryFile {
    static func kind(_ file: FileRef) -> MediaKind? {
        guard file.location == .local, file.handle == nil, DownloadDestination.isComponent(file.name),
              file.directory.isEmpty || DownloadDestination.isRelativePath(file.directory),
              file.path.utf8.count <= 1024, !file.path.split(separator: "/").contains(where: { $0.hasPrefix(".") })
        else { return nil }
        let ext = (file.name as NSString).pathExtension.lowercased()
        if ViewerRouter.audioExtensions.contains(ext) { return .music }
        if ViewerRouter.videoExtensions.contains(ext) { return .videos }
        return nil
    }

    /// Walk relative to the open parent, not a resolved string prefix. Do
    /// not follow links at the root, an intermediate component or the leaf.
    /// Use the descriptor's device/inode, nanosecond ctime *and* mtime and
    /// length, never the listing's approximate timestamp or a movie hash.
    static func version(_ file: FileRef, root: URL) -> LocalTransferVersion? {
        guard kind(file) != nil, root.isFileURL else { return nil }
        let flags = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
        var directory = Darwin.open(root.path, flags | O_DIRECTORY)
        guard directory >= 0 else { return nil }
        defer { Darwin.close(directory) }
        for component in file.directory.split(separator: "/") {
            let next = WharfOpenLocalChild(directory, String(component), flags | O_DIRECTORY)
            guard next >= 0 else { return nil }
            Darwin.close(directory)
            directory = next
        }
        let descriptor = WharfOpenLocalChild(directory, file.name, flags)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
              info.st_size > 0, info.st_nlink == 1 else { return nil }
        return DownloadDestination.version(of: info)
    }
}

/// The disk format has no way to represent a provider, handle, absolute
/// playback URL or credential. A different version gets a different row ID.
struct MediaHistoryEntry: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let kind: MediaKind
    private let directory: String
    private let name: String
    private let modTime: String?
    let version: LocalTransferVersion
    let title: String
    let artist: String?
    fileprivate(set) var elapsed: Double
    let duration: Double?
    private let seekable: Bool

    var file: FileRef {
        FileRef(location: .local, directory: directory, name: name, size: version.size, modTime: modTime, id: id)
    }

    /// A folder listing may be absent, or have a rounded modification date.
    /// Key this local sleeve to a played row and its exact file version instead.
    var sleeveKey: String {
        let stamp = version.identity
        return PlayedMusicPolicy.fingerprint(["history-sleeve-v1", id.uuidString, file.path,
            String(stamp.device), String(stamp.inode), String(stamp.changedSeconds), String(stamp.changedNanoseconds),
            String(version.size), String(version.modifiedSeconds), String(version.modifiedNanoseconds)])
    }

    var resumeAt: Double? {
        guard kind == .videos, seekable, let duration, duration.isFinite,
              elapsed >= 10, elapsed < duration * 0.95 else { return nil }
        return elapsed
    }

    fileprivate init(id: UUID, file: FileRef, kind: MediaKind, version: LocalTransferVersion,
                     title: String, artist: String?, duration: Double?, seekable: Bool) {
        self.id = id
        self.kind = kind
        directory = file.directory
        name = file.name
        modTime = file.modTime.flatMap { $0.utf8.count <= 128 ? $0 : nil }
        self.version = version
        self.title = !title.isEmpty && title.utf8.count <= 1024 ? title : file.name
        self.artist = artist.flatMap { $0.utf8.count <= 1024 ? $0 : nil }
        elapsed = 0
        self.duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.seekable = seekable
    }

    fileprivate func samePath(as file: FileRef) -> Bool {
        directory.utf8.elementsEqual(file.directory.utf8) && name.utf8.elementsEqual(file.name.utf8)
    }

    fileprivate func issue(root: URL) -> MediaHistoryError? {
        guard kind == HistoryFile.kind(file), title.utf8.count <= 1024, (artist?.utf8.count ?? 0) <= 1024,
              (modTime?.utf8.count ?? 0) <= 128, elapsed.isFinite, elapsed >= 0,
              duration.map({ $0.isFinite && $0 > 0 && elapsed <= $0 }) ?? true,
              let found = HistoryFile.version(file, root: root) else { return .unavailable }
        return found == version ? nil : .changed
    }
}

@MainActor
@Observable
final class MediaHistoryStore {
    nonisolated static let limit = 20 // per kind
    private(set) var entries: [MediaHistoryEntry] = []
    private(set) var isRestoring = true

    /// Pending from the start of a load, but never visible until the same
    /// item is ready and actually playing. Removal invalidates the session,
    /// not just its last snapshot. Only a new load can start recording again.
    private struct Session {
        let id: UUID
        let file: FileRef
        let kind: MediaKind
        var row: MediaHistoryEntry?
        var lastUpdate: ContinuousClock.Instant?
        var finished = false
        var sleeveClaimed = false
        let sleeveGeneration = MediaDetailsCache.shared.musicGeneration
    }

    @ObservationIgnored private var session: Session?
    @ObservationIgnored private var restore: Task<Void, Never>?
    @ObservationIgnored private var reconcileTask: Task<Void, Never>?
    @ObservationIgnored private var clearedDuringRestore: Set<MediaKind> = []
    @ObservationIgnored private var removedDuringRestore: Set<Data> = []
    private let disk: HistoryDisk
    private let writes = DispatchQueue(label: "ad.neko.wharf.history", qos: .utility)

    init(localRoot: URL, support: URL) {
        disk = HistoryDisk(root: localRoot, directory: support.appending(path: "MediaHistory", directoryHint: .isDirectory))
        restore = Task { [weak self, disk] in
            let saved = await disk.read()
            guard let self else { return }
            self.restore = nil
            self.isRestoring = false
            // Playback need not wait for startup I/O. Keep newer plays ahead
            // of the disk snapshot, respecting Clear even during hydration.
            let old = saved.rows.filter {
                !self.clearedDuringRestore.contains($0.kind) && !self.removedDuringRestore.contains(Data($0.file.path.utf8))
            }
            self.entries = Self.bounded(self.entries + old)
            self.clearedDuringRestore = []
            self.removedDuringRestore = []
            if saved.stale || self.entries != saved.rows { self.persist() }
        }
    }

    func remove(_ id: UUID) { removeRows([id]) }

    private func removeRows(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        let removed = entries.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        if let session, removed.contains(where: { $0.samePath(as: session.file) &&
            (session.row == nil || session.row?.version == $0.version) }) {
            self.session = nil
        }
        if restore != nil { removedDuringRestore.formUnion(removed.map { Data($0.file.path.utf8) }) }
        entries.removeAll { ids.contains($0.id) }
        persist()
    }

    func clear(_ kind: MediaKind) {
        if session?.kind == kind { session = nil }
        if restore != nil { clearedDuringRestore.insert(kind) }
        entries.removeAll { $0.kind == kind }
        persist()
    }

    /// Check only already-known paths after local moves, deletes or changes
    /// while the app was backgrounded. Coalesce multi-file transfers.
    func reconcile() {
        reconcileTask?.cancel()
        reconcileTask = Task { [weak self, restore, disk] in
            await restore?.value
            guard !Task.isCancelled, let rows = self?.entries, !rows.isEmpty else { return }
            let stale = await disk.issues(rows)
            guard !Task.isCancelled else { return }
            self?.removeRows(Set(stale.keys))
        }
    }

    /// A snapshot held by a view is only a list of row IDs, never authority
    /// to play the path or resume at its (possibly superseded) timestamp.
    func selection(_ requested: [MediaHistoryEntry], at index: Int) async throws -> (entries: [MediaHistoryEntry], index: Int) {
        guard requested.indices.contains(index), requested.count <= Self.limit else { throw MediaHistoryError.unavailable }
        let selected = requested[index].id
        guard let kind = entries.first(where: { $0.id == selected })?.kind else { throw MediaHistoryError.unavailable }
        let ids = kind == .videos ? [selected] : requested.map(\.id)
        let candidates = entries.filter { $0.kind == kind && ids.contains($0.id) }
        let stale = await disk.issues(candidates)
        try Task.checkCancellation()
        removeRows(Set(stale.keys))
        if let problem = stale[selected] { throw problem }
        var seen = Set<UUID>()
        let queue = ids.compactMap { id -> MediaHistoryEntry? in
            guard seen.insert(id).inserted, candidates.contains(where: { $0.id == id }) else { return nil }
            return entries.first { $0.id == id }
        }
        guard let offset = queue.firstIndex(where: { $0.id == selected }) else { throw MediaHistoryError.unavailable }
        return (queue, offset)
    }

    /// Cheap preflight immediately before a queued entry replaces the current
    /// track. AV loading and seeks also recheck the version after suspension.
    func isPlayable(_ row: MediaHistoryEntry) -> Bool {
        guard entries.contains(where: { $0.id == row.id && $0.version == row.version }) else { return false }
        guard row.issue(root: disk.root) == nil else { remove(row.id); return false }
        return true
    }

    func begin(_ file: FileRef, id: UUID) {
        session = HistoryFile.kind(file).map { Session(id: id, file: file, kind: $0) }
    }

    func loaded(id: UUID, version: LocalTransferVersion, unprotected: Bool, title: String,
                artist: String?, duration: Double?, seekable: Bool) {
        guard let session, session.id == id else { return }
        let previous = entries.first { $0.samePath(as: session.file) }
        if let previous, !unprotected || previous.version != version {
            entries.removeAll { $0.id == previous.id }
            persist()
        }
        guard unprotected else { self.session = nil; return }
        let rowID = previous.flatMap { $0.version == version ? $0.id : nil } ?? UUID()
        self.session?.row = MediaHistoryEntry(id: rowID, file: session.file, kind: session.kind,
                                             version: version, title: title, artist: artist, duration: duration, seekable: seekable)
    }

    @discardableResult
    func sample(id: UUID, status: AVPlayer.TimeControlStatus, elapsed: Double,
                checkpoint: Bool = false, ended: Bool = false, now: ContinuousClock.Instant = .now) -> MediaHistoryError? {
        guard let current = session, current.id == id, var row = current.row, elapsed.isFinite, elapsed >= 0 else { return nil }
        if let last = current.lastUpdate {
            guard !current.finished || status == .playing,
                  checkpoint || ended || (status == .playing && now - last >= .seconds(15)) else { return nil }
        } else {
            guard status == .playing, !ended else { return nil }
        }
        // Recheck the path at first play (AVPlayer may have reopened it)
        // and on checkpoints, never per media-clock callback.
        if let issue = row.issue(root: disk.root) {
            session = nil
            remove(row.id)
            return issue
        }
        session?.lastUpdate = now
        session?.finished = ended
        row.elapsed = row.duration.map { ended ? $0 : min(elapsed, $0) } ?? elapsed
        guard current.lastUpdate == nil || current.row != row else { return nil }
        session?.row = row
        entries = Self.bounded([row] + entries)
        persist()
        return nil
    }

    /// Files → Play doesn't require visiting a Music folder first. We already
    /// have the decoded sleeve here; don't open an asset to populate history.
    func rememberCover(_ image: UIImage?, id: UUID) {
        guard let session, session.id == id, session.lastUpdate != nil, session.kind == .music,
              !session.sleeveClaimed, let row = session.row, let image, let generation = session.sleeveGeneration,
              generation == MediaDetailsCache.shared.musicGeneration else { return }
        self.session?.sleeveClaimed = true
        let key = row.sleeveKey
        Task(priority: .utility) { [weak self] in
            guard let data = await MediaLibraryArtwork.encodeSleeve(image),
                  self?.entries.contains(where: { $0.id == row.id }) == true else { return }
            await MediaLibraryArtwork.saveSleeve(data, key: key, generation: generation)
        }
    }

    /// Remove and Clear retire even an in-flight first cover for this play.
    func hasSession(_ id: UUID) -> Bool { session?.id == id }

    func end(_ id: UUID) {
        if session?.id == id { session = nil }
    }

    private static func bounded(_ rows: [MediaHistoryEntry]) -> [MediaHistoryEntry] {
        var counts: [MediaKind: Int] = [:], ids = Set<UUID>(), paths = Set<Data>()
        return rows.filter { row in
            guard counts[row.kind, default: 0] < limit, ids.insert(row.id).inserted,
                  paths.insert(Data(row.file.path.utf8)).inserted else { return false }
            counts[row.kind, default: 0] += 1
            return true
        }
    }

    private func persist() {
        guard restore == nil else { return }
        // Serial snapshots: a late progress write cannot undo Remove or Clear.
        writes.async { [disk, entries] in disk.write(entries) }
    }

    func waitForPersistence() async {
        await restore?.value
        await reconcileTask?.value
        await withCheckedContinuation { continuation in writes.async { continuation.resume() } }
    }
}

/// A small, private, non-backed-up index. No provider lookups or scans.
private struct HistoryDisk: Sendable {
    let root: URL
    let directory: URL
    private var index: URL { directory.appending(path: "recent-v1.json") }

    @concurrent func issues(_ rows: [MediaHistoryEntry]) async -> [UUID: MediaHistoryError] {
        var problems: [UUID: MediaHistoryError] = [:]
        for row in rows { problems[row.id] = row.issue(root: root) }
        return problems
    }

    @concurrent func read() async -> (rows: [MediaHistoryEntry], stale: Bool) {
        guard let size = DownloadDestination.version(at: index)?.size, size > 0, size <= 1_048_576,
              let data = try? Data(contentsOf: index),
              let rows = try? JSONDecoder().decode([MediaHistoryEntry].self, from: data),
              rows.count <= 2 * MediaHistoryStore.limit else { return ([], false) }
        let valid = rows.filter { $0.issue(root: root) == nil }
        return (valid, valid.count != rows.count)
    }

    func write(_ rows: [MediaHistoryEntry]) {
        if rows.isEmpty { try? FileManager.default.removeItem(at: index); return }
        do {
            var directory = self.directory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            try JSONEncoder().encode(rows).write(to: index, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            // Don't leave an obsolete history after a failed privacy edit.
            try? FileManager.default.removeItem(at: index)
        }
    }
}
