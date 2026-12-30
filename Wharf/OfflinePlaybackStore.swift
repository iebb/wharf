import Darwin
import Foundation
import Observation
import Synchronization

enum OfflinePlaybackMediaKind: String, Codable, Sendable {
    case audio, video
}

struct OfflinePlaybackEntry: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let mediaKind: OfflinePlaybackMediaKind
    let byteCount: Int64
    let scope: String
    let revision: String
    let insertedAt: Date
    fileprivate(set) var lastPlayedAt: Date?
    // Committed in the same rename as the verified payload. Prior indexes may
    // still be present after a crash, even with identical digests and dates.
    fileprivate(set) var supersededIDs: [UUID]?
    fileprivate(set) var musicInfo: CachedMusicInfo?
    // Only a positive marker makes a copy disposable. Pre-upgrade indexes
    // lack this field and must keep the same protection as deliberate saves.
    fileprivate(set) var automaticTelegram: Bool?
    var isAutomaticTelegram: Bool { automaticTelegram == true }

    fileprivate var isCachedMusic: Bool { mediaKind == .audio && scope.hasPrefix(PlayedMusicPolicy.scopePrefix) }

    /// Compare an authorized row across playback preflight. Recency and an
    /// asynchronously filled thumbnail can change without replacing the audio.
    func hasSamePayload(as other: Self) -> Bool {
        id == other.id && scope == other.scope && revision == other.revision && mediaKind == other.mediaKind
            && byteCount == other.byteCount && name.utf8.elementsEqual(other.name.utf8) && insertedAt == other.insertedAt
            && musicInfo?.sourceVersion == other.musicInfo?.sourceVersion
    }
}

/// One-shot start permit shared by the store and the serial fixture bridge.
/// Neither bridge calls nor storage/network I/O run while the lock is held.
final class OfflineCacheDispatchGate: Sendable {
    private enum State: Sendable {
        case open
        case dispatched(cancel: @Sendable () -> Void, release: @Sendable () -> Void)
        case closed(dispatched: Bool)
    }

    private let state = Mutex<State>(.open)

    var isOpen: Bool {
        state.withLock { if case .open = $0 { return true }; return false }
    }

    var allowsWorkerDispatch: Bool {
        state.withLock { if case .dispatched = $0 { return true }; return false }
    }

    func claimDispatch(release: @escaping @Sendable () -> Void = {}, cancel: @escaping @Sendable () -> Void) -> Bool {
        state.withLock {
            guard case .open = $0 else { return false }
            $0 = .dispatched(cancel: cancel, release: release)
            return true
        }
    }

    /// True only if no start could have reached Go, even after repeated fences.
    @discardableResult
    func close() -> Bool {
        let old = state.withLock { value -> State in
            let old = value
            switch old {
            case .open: value = .closed(dispatched: false)
            case .dispatched: value = .closed(dispatched: true)
            case .closed: break
            }
            return old
        }
        switch old {
        case .open: return true
        case .closed(let dispatched): return !dispatched
        case .dispatched(let cancel, let release):
            release()
            cancel()
            return false
        }
    }

    /// Only after no worker can still own the stage. Do not cancel terminal jobs.
    func retire() {
        let release = state.withLock { value -> (@Sendable () -> Void)? in
            if case .dispatched(_, let release) = value {
                value = .closed(dispatched: true)
                return release
            }
            if case .open = value { value = .closed(dispatched: false) }
            return nil
        }
        release?()
    }
}

struct OfflinePlaybackReservation: Sendable {
    let id: UUID
    let directory: URL
    let file: URL
    let allowance: Int64
    let dispatch = OfflineCacheDispatchGate()
}

enum OfflinePlaybackStoreError: Error, Equatable {
    case disabled, busy, duplicate, invalidRequest, exceedsLimit, insufficientRoom, insufficientSpace
    case storageUnavailable, notCached, cancelled, invalidPayload
}

@MainActor
final class OfflinePlaybackLease {
    let url: URL
    let entry: OfflinePlaybackEntry
    fileprivate let token: UUID
    var id: UUID { entry.id }

    // Immutable and Sendable so deinit can enqueue release from any executor.
    private nonisolated let releasePin: @MainActor @Sendable () -> Void
    private let validate: @MainActor () throws -> Void

    fileprivate init(url: URL, entry: OfflinePlaybackEntry, token: UUID, validate: @escaping @MainActor () throws -> Void,
                     releasePin: @escaping @MainActor @Sendable () -> Void) {
        self.url = url
        self.entry = entry
        self.token = token
        self.validate = validate
        self.releasePin = releasePin
    }

    func validatedURL() throws -> URL {
        try validate()
        return url
    }

    func release() { releasePin() }

    deinit {
        let release = releasePin
        Task { @MainActor in release() }
    }
}

/// One store owns this app-private cache. The worker writes only reservation.file, checks
/// admission and allowance before writing, and calls finish or abort only after closing it.
@MainActor
@Observable
final class OfflinePlaybackStore {
    nonisolated static let defaultLimit: Int64 = 4_000_000_000

    private(set) var entries: [OfflinePlaybackEntry] = []
    // Fence captures awaiting a reservation, independently of the active writer.
    private(set) var captureGeneration = UUID()
    // This switch fences only play-triggered exports, not deliberate saves.
    private(set) var automaticallyCacheTelegramMusic: Bool
    private(set) var automaticGeneration = UUID()
    // Retained payload limit; usedBytes also includes the current stage's reported bytes.
    private(set) var limitBytes: Int64
    private(set) var loadFailed = false
    var usedBytes: Int64? {
        guard let completedBytes, active?.progressInvalid != true else { return nil }
        let (total, overflow) = completedBytes.addingReportingOverflow(active?.written ?? 0)
        return overflow ? nil : total
    }
    var pendingRemoval: Bool { clearRequested || !deleting.isEmpty || active?.admitted == false }
    var hasAdmittedWriter: Bool { active?.admitted == true }
    // Only an enqueued playlist registers here. Reading storage controls
    // must not restore playlists or start any account checks.
    weak var playlistQueue: PlaylistMusicCache?
    // Independent of the transfer queue: even a cold launch can have saved
    // playlists. An absent or unavailable library is not an empty one.
    @ObservationIgnored var playlistEntryIDs: @MainActor (OfflinePlaybackStore) -> Set<UUID>? = { _ in nil }
    var hasQueuedTransfers: Bool { playlistQueue?.hasQueuedWork == true }
    var hasPinnedPlayback: Bool { !pins.isEmpty }

    /// Evaluate an alternative limit without evicting anything or reserving disk space.
    func canFit(_ bytes: Int64, raisingLimitTo limit: Int64) -> Bool {
        guard limit > limitBytes, bytes > 0, bytes <= limit, let used = completedBytes, used <= limit else { return false }
        return (try? evictionPlan(used: used, incoming: bytes, allowEviction: true, limit: limit)) != nil
    }

    // Pending cleanup alone cannot be cleared again, but a live writer can still be fenced.
    var canClear: Bool { loadFailed || hasAdmittedWriter || !entries.isEmpty }

    private struct Writer {
        let reservation: OfflinePlaybackReservation
        let stageIdentity: DirectoryIdentity
        let name: String
        let mediaKind: OfflinePlaybackMediaKind
        let scope: String
        let revision: String
        let expectedBytes: Int64?
        let diskHeadroom: Int64
        let isCapture: Bool
        let onUnclaimedFence: ((UUID) -> Void)?
        // A deliberate save can take ownership of the same live transfer.
        var automaticGeneration: UUID?
        var admitted = true
        var written: Int64 = 0
        var progressInvalid = false
    }

    private struct Key: Hashable {
        let scope: String
        let revision: String
        init(_ entry: OfflinePlaybackEntry) { scope = entry.scope; revision = entry.revision }
    }

    private static let maximumLimit: Int64 = 8_000_000_000
    private static let limitKey = "offlinePlaybackCacheLimitBytes"
    private static let automaticKey = "automaticallyCacheTelegramMusic"
    private let root: URL
    private let ownedParent: URL?
    private let cachesAnchor: URL?
    private let defaults: UserDefaults
    private let clock: @MainActor () -> Date
    private let capacity: @MainActor (URL) -> Int64?
    private let files = FileManager.default
    private var active: Writer?
    private var completedBytes: Int64?
    private var deleting: Set<UUID> = []
    private var clearRequested = false
    @ObservationIgnored private var pins: [UUID: Set<UUID>] = [:]
    // Measured separately: a purge or merge must never change the identity
    // of a playback row or the verified byte count of its audio.
    @ObservationIgnored private var companionSizes: [UUID: Int64] = [:]

    func retainedSize(of entry: OfflinePlaybackEntry) -> Int64 {
        let (size, overflow) = entry.byteCount.addingReportingOverflow(companionSizes[entry.id] ?? 0)
        return overflow ? .max : size
    }

    /// An injected root must be a dedicated cache directory under a trusted, existing parent.
    init(root: URL? = nil, defaults: UserDefaults = .standard,
         clock: @escaping @MainActor () -> Date = { Date() },
         capacity: @escaping @MainActor (URL) -> Int64? = { url in
             (try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity).map { Int64($0) }
         }) {
        if let root {
            self.root = root.standardizedFileURL
            ownedParent = nil
            cachesAnchor = nil
        } else {
            let cachesURL = URL.cachesDirectory
            let caches = cachesURL.deletingLastPathComponent().resolvingSymlinksInPath()
                .appendingPathComponent(cachesURL.lastPathComponent, isDirectory: true)
            cachesAnchor = caches
            let wharf = caches.appendingPathComponent("Wharf", isDirectory: true)
            ownedParent = wharf
            self.root = wharf.appendingPathComponent("OfflinePlayback", isDirectory: true)
        }
        self.defaults = defaults
        self.clock = clock
        self.capacity = capacity
        limitBytes = Self.clampedLimit((defaults.object(forKey: Self.limitKey) as? NSNumber)?.int64Value ?? Self.defaultLimit)
        automaticallyCacheTelegramMusic = defaults.object(forKey: Self.automaticKey) as? Bool ?? true
        reconcile()
    }

    func setAutomaticallyCacheTelegramMusic(_ enabled: Bool) {
        guard enabled != automaticallyCacheTelegramMusic else { return }
        automaticallyCacheTelegramMusic = enabled
        automaticGeneration = UUID()
        if !enabled, active?.automaticGeneration != nil { fenceWriter() }
        defaults.set(enabled, forKey: Self.automaticKey)
    }

    func setLimit(_ bytes: Int64) {
        let newLimit = Self.clampedLimit(bytes)
        let shrinking = newLimit < limitBytes
        if shrinking || newLimit == 0 {
            captureGeneration = UUID()
            fenceWriter()
        }
        limitBytes = newLimit
        defaults.set(newLimit, forKey: Self.limitKey)
        refresh(trim: true, shrinking: shrinking)
    }

    func clear() {
        captureGeneration = UUID()
        fenceWriter()
        clearRequested = true
        reconcile()
    }

    func remove(_ id: UUID) { removeEntries([id]) }

    /// One ownership change may retire a whole library. Fence before the
    /// single reconciliation, not once per snapshot.
    func removeEntries(_ ids: Set<UUID>, afterLoginRevocation: Bool = false) {
        guard !ids.isEmpty else { return }
        // Closing a Telegram login already revoked its own waiting and active
        // requests. Don't discard other logins' jobs and retry handles too.
        if !afterLoginRevocation { captureGeneration = UUID() }
        let retired = entries.filter { ids.contains($0.id) }
        if let writer = active {
            let automatic = writer.automaticGeneration != nil
            let removesCapture = (writer.isCapture || automatic) && retired.contains { $0.scope == writer.scope }
            if removesCapture || (automatic && !afterLoginRevocation) { fenceWriter() }
        }
        guard !retired.isEmpty || !ids.isDisjoint(with: deleting) else { return }
        deleting.formUnion(retired.map(\.id))
        reconcile()
    }

    func contains(scope: String, revision: String) -> Bool {
        let revision = revision.lowercased()
        guard let entry = entries.first(where: { $0.scope == scope && $0.revision == revision }) else { return false }
        // Check without mutating observable state: this can be queried while rendering a menu.
        let directory = entryDirectory(entry.id)
        return (try? requireLayout()) != nil && (try? node(at: directory))?.isDirectory == true
            && (try? regularSize(at: index(in: directory))) != nil
            && (try? regularSize(at: payload(in: directory, name: entry.name))) == entry.byteCount
    }

    func isAdmitted(_ id: UUID) -> Bool {
        guard let writer = active, writer.reservation.id == id, writer.admitted else { return false }
        guard let generation = writer.automaticGeneration else { return true }
        return automaticallyCacheTelegramMusic && generation == automaticGeneration
    }

    /// The caller matched the exact recording. Transfer ownership without
    /// reopening the stage or allowing a cancelled attempt to come back.
    func claimTelegramWriter(_ id: UUID) throws {
        guard isAdmitted(id), active?.automaticGeneration != nil else { throw OfflinePlaybackStoreError.cancelled }
        active?.automaticGeneration = nil
    }

    /// A deliberate save of a completed automatic copy only changes the index.
    /// Keep its identity, recency, companion and any live leases intact.
    func promoteTelegramCopy(_ id: UUID) throws {
        refresh(trim: false)
        guard !loadFailed else { throw OfflinePlaybackStoreError.storageUnavailable }
        guard let position = entries.firstIndex(where: { $0.id == id }) else { throw OfflinePlaybackStoreError.notCached }
        var entry = entries[position]
        guard entry.isAutomaticTelegram else { return }
        entry.automaticTelegram = nil
        entry.supersededIDs = nil // Automatic cleanup hints are never deliberate tombstones.
        guard let current = try snapshot(of: entry), let file = CachedMusicCompanionFile(in: entryDirectory(id)) else {
            throw OfflinePlaybackStoreError.notCached
        }
        try file.replaceIndex(indexData(entry), replacing: current.index)
        entries[position] = entry
    }

    /// Fence immediately, but leave the stage alone until the worker is terminal.
    func cancel(_ id: UUID) {
        if active?.reservation.id == id { fenceWriter() }
    }

    private func fenceWriter() {
        guard let writer = active else { return }
        let unclaimed = writer.reservation.dispatch.close()
        active?.admitted = false
        if unclaimed, let notify = writer.onUnclaimedFence {
            // Production owns the lifecycle through the permit. An unclaimed
            // start cannot touch disk, even if bridge preparation is hung.
            endWriter(writer, reconcileAfter: false)
            notify(writer.reservation.id)
        }
    }

    /// Cumulative bytes successfully written, not estimated bytes or the reservation allowance.
    /// Late reports from a fenced writer still count until its terminal callback.
    func reportWritten(_ bytes: Int64, for id: UUID) {
        guard let writer = active, writer.reservation.id == id, bytes >= writer.written else { return }
        guard bytes <= writer.reservation.allowance else {
            fenceWriter()
            active?.progressInvalid = true
            return
        }
        active?.written = bytes
    }

    // A capture's provisional revision isn't proof the old file is intact.
    // But a Telegram scope already identifies a rendition: playback must not
    // take the same-scope repair path and supersede a saved or pinned copy.
    private func checkDuplicate(scope: String, revision: String?, automaticTelegram: Bool) throws {
        guard automaticTelegram || revision != nil else { return }
        if entries.contains(where: { $0.scope == scope && (automaticTelegram || $0.revision == revision) }) {
            throw OfflinePlaybackStoreError.duplicate
        }
    }

    func begin(name: String, mediaKind: OfflinePlaybackMediaKind, scope: String, revision: String,
               expectedBytes: Int64?, diskHeadroom: Int64 = 0, stageExtension: String? = nil,
               onUnclaimedFence: ((UUID) -> Void)? = nil, automaticTelegram: Bool = false) throws -> OfflinePlaybackReservation {
        guard active == nil else { throw OfflinePlaybackStoreError.busy }
        guard limitBytes > 0, !automaticTelegram || automaticallyCacheTelegramMusic else { throw OfflinePlaybackStoreError.disabled }
        let generation = automaticTelegram ? automaticGeneration : nil
        let capture = captureGeneration
        guard diskHeadroom >= 0, !automaticTelegram || (mediaKind == .audio && expectedBytes != nil),
              stageExtension.map({ ["flac", "m4a", "mp3"].contains($0) }) ?? true,
              Self.validName(name), Self.validScope(scope), Self.validRevision(revision),
              expectedBytes.map({ $0 > 0 }) ?? true else { throw OfflinePlaybackStoreError.invalidRequest }
        if let expectedBytes, expectedBytes > limitBytes { throw OfflinePlaybackStoreError.exceedsLimit }
        let revision = revision.lowercased()
        // Refresh without cap eviction: rejection (especially for disk space) must not evict a good entry.
        refresh(trim: false)
        guard !loadFailed, let used = completedBytes else { throw OfflinePlaybackStoreError.storageUnavailable }
        // Do not fund staging from bytes that a failed limit trim has yet to reclaim.
        guard used <= limitBytes else { throw OfflinePlaybackStoreError.insufficientRoom }
        try checkDuplicate(scope: scope, revision: stageExtension == nil ? revision : nil, automaticTelegram: automaticTelegram)
        let allowance: Int64
        if let expectedBytes {
            // One known stage may sit alongside the retained cache. Its entire allowance
            // is bounded by the retained limit at admission and must fit on disk right now.
            // The plan only checks feasibility; no entry is retired until verified publication.
            _ = try evictionPlan(used: used, incoming: expectedBytes, allowEviction: true, automaticOnly: automaticTelegram)
            guard let free = capacity(staging), free >= diskHeadroom, expectedBytes <= free - diskHeadroom else { throw OfflinePlaybackStoreError.insufficientSpace }
            allowance = expectedBytes
        } else {
            // Unknown lengths never evict, and the entire allowance is reserved by this one writer.
            let headroom = limitBytes - used
            guard headroom > 0 else { throw OfflinePlaybackStoreError.insufficientRoom }
            guard let free = capacity(staging), free > 0 else { throw OfflinePlaybackStoreError.insufficientSpace }
            allowance = min(free, headroom)
        }

        // No active writer existed for a fence during the capacity check.
        if let generation, generation != automaticGeneration || capture != captureGeneration || !automaticallyCacheTelegramMusic {
            throw OfflinePlaybackStoreError.cancelled
        }
        let id = UUID()
        let directory = stageDirectory(id)
        let reservation = OfflinePlaybackReservation(id: id, directory: directory,
                                                     file: directory.appendingPathComponent(stageExtension.map { "payload." + $0 } ?? "payload"), allowance: allowance)
        var created = false
        let stageIdentity: DirectoryIdentity
        do {
            guard try node(at: entryDirectory(id)) == nil else { throw OfflinePlaybackStoreError.storageUnavailable }
            guard mkdir(directory.path, 0o700) == 0 else { throw posixError() }
            created = true
            guard let stage = try node(at: directory), stage.isPrivateDirectory else {
                throw OfflinePlaybackStoreError.storageUnavailable
            }
            stageIdentity = stage.identity
        } catch {
            if created { try? removeIfPresent(directory) }
            refresh(trim: false)
            loadFailed = true
            throw OfflinePlaybackStoreError.storageUnavailable
        }
        active = Writer(reservation: reservation, stageIdentity: stageIdentity, name: name, mediaKind: mediaKind,
                        scope: scope, revision: revision, expectedBytes: expectedBytes,
                        diskHeadroom: diskHeadroom, isCapture: stageExtension != nil, onUnclaimedFence: onUnclaimedFence,
                        automaticGeneration: generation)
        return reservation
    }

    /// Descriptor handoff only. A bridge call cannot choose a destination or
    /// reopen an untrusted path, and an existing file is never overwritten.
    func openCaptureFile(_ reservation: OfflinePlaybackReservation) throws -> Int32 {
        guard let writer = active, isAdmitted(reservation.id),
              writer.reservation.file == reservation.file else { throw OfflinePlaybackStoreError.cancelled }
        try requireLayout()
        let dir = Darwin.open(writer.reservation.directory.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_DIRECTORY)
        guard dir >= 0 else { throw posixError() }
        defer { Darwin.close(dir) }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_dev == writer.stageIdentity.device, info.st_ino == writer.stageIdentity.inode,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw OfflinePlaybackStoreError.storageUnavailable }
        let descriptor = WharfCreateCapture(dir, writer.reservation.file.lastPathComponent)
        guard descriptor >= 0 else { throw posixError() }
        return descriptor
    }

    /// A terminal callback. The transport verifies the digest and closes the file first;
    /// the store separately checks the exact length and file type before atomic publication.
    func finish(_ id: UUID, verifiedBytes: Int64, contentDigest: String? = nil,
                musicInfo: CachedMusicInfo? = nil, companion: CachedMusicCompanion? = nil) throws -> OfflinePlaybackEntry {
        guard let writer = active, writer.reservation.id == id else { throw OfflinePlaybackStoreError.cancelled }
        defer { abort(id) } // No-op once the reservation has been consumed by publication.
        guard isAdmitted(id) else { throw OfflinePlaybackStoreError.cancelled }
        guard verifiedBytes > 0, verifiedBytes <= writer.reservation.allowance,
              verifiedBytes >= writer.written,
              writer.expectedBytes.map({ $0 == verifiedBytes }) ?? true else {
            throw OfflinePlaybackStoreError.invalidPayload
        }
        let revision = contentDigest ?? writer.revision
        guard Self.validRevision(revision), revision == revision.lowercased() else {
            throw OfflinePlaybackStoreError.invalidPayload
        }
        var entry = OfflinePlaybackEntry(id: id, name: writer.name, mediaKind: writer.mediaKind,
                                         byteCount: verifiedBytes, scope: writer.scope, revision: revision,
                                         insertedAt: clock(), lastPlayedAt: nil)
        let music = writer.isCapture && contentDigest != nil && entry.isCachedMusic
        if music { entry.musicInfo = musicInfo }
        let source = writer.reservation.directory
        let destination = entryDirectory(id)
        let victims: [OfflinePlaybackEntry]
        var retainedBytes: Int64
        do {
            try requireLayout()
            // Do not let reconciliation clean up a colliding destination. Rename also checks
            // for a collision if one appears after this preflight.
            guard try node(at: destination) == nil else { throw OfflinePlaybackStoreError.storageUnavailable }
            refresh(trim: false)
            guard !loadFailed, let used = completedBytes else { throw OfflinePlaybackStoreError.storageUnavailable }
            guard isAdmitted(id) else { throw OfflinePlaybackStoreError.cancelled }
            if active?.automaticGeneration != nil { entry.automaticTelegram = true }
            try checkDuplicate(scope: writer.scope, revision: contentDigest == nil ? revision : nil,
                               automaticTelegram: entry.isAutomaticTelegram)
            guard let stage = try node(at: source), stage.isPrivateDirectory, stage.identity == writer.stageIdentity,
                  try regularSize(at: writer.reservation.file) == verifiedBytes,
                  try children(of: source).map(\.lastPathComponent) == [writer.reservation.file.lastPathComponent] else {
                throw OfflinePlaybackStoreError.invalidPayload
            }
            let prior = contentDigest == nil ? [] : entries.filter { $0.scope == writer.scope }
            victims = try evictionPlan(used: used, incoming: verifiedBytes,
                                       allowEviction: writer.expectedBytes != nil, automaticOnly: entry.isAutomaticTelegram,
                                       replacing: prior)
            // Automatic copies never replace their own scope. A surviving victim
            // signals an interrupted cleanup, not authority to delete that UUID.
            let superseded = entry.isAutomaticTelegram ? victims : prior
            if !superseded.isEmpty { entry.supersededIDs = superseded.map(\.id) }
            retainedBytes = victims.reduce(used) { $0 - retainedSize(of: $1) } + verifiedBytes
            try moveExclusively(writer.reservation.file, to: payload(in: source, name: writer.name))
            do { try writeIndex(entry, in: source) }
            catch OfflinePlaybackStoreError.storageUnavailable where entry.isAutomaticTelegram && !victims.isEmpty {
                // An oversized victim list cannot fit the bounded index. Skip this fill.
                throw OfflinePlaybackStoreError.insufficientRoom
            }
            // Same volume, no clobber and no copy fallback. This rename is the commit point:
            // until it succeeds, no old playable entry is retired for this fill.
            try moveExclusively(source, to: destination)
        } catch let error as OfflinePlaybackStoreError
                    where [.invalidPayload, .duplicate, .insufficientRoom, .cancelled].contains(error) {
            throw error
        } catch {
            endWriter(writer, failure: true)
            throw OfflinePlaybackStoreError.storageUnavailable
        }

        // No suspension between planning and logical retirement. The complete visible set
        // fits before we return. Physical cleanup can fail and is not a failed transfer.
        let evicted = Set(victims.map(\.id))
        deleting.formUnion(evicted)
        entries.removeAll { evicted.contains($0.id) }
        entries.append(entry)
        sortEntries()
        writer.reservation.dispatch.retire()
        active = nil
        var cleanupFailed = false
        for victim in victims {
            do { try add(discard(victim.id), to: &retainedBytes) }
            catch { cleanupFailed = true }
        }
        // Only after committing audio and accounting for pinned victims. An
        // optional write cannot fail the fill or select another LRU victim.
        if music, !cleanupFailed, let data = companion?.encoded(for: entry),
           let file = CachedMusicCompanionFile(in: destination),
           let updated = install(data, for: id, in: file, replacing: nil, used: retainedBytes, headroom: writer.diskHeadroom) {
            retainedBytes = updated
        }
        // Unreclaimed bytes cannot fund another stage. Reconcile retries pending deletions;
        // after a process crash it trims the on-disk set back to the retained cap on load.
        completedBytes = cleanupFailed ? nil : retainedBytes
        loadFailed = cleanupFailed
        return entry
    }

    func abort(_ id: UUID) {
        guard let writer = active, writer.reservation.id == id else { return }
        endWriter(writer)
    }

    func acquire(_ id: UUID) throws -> OfflinePlaybackLease {
        reconcile()
        guard let entry = entries.first(where: { $0.id == id }) else {
            throw loadFailed ? OfflinePlaybackStoreError.storageUnavailable : OfflinePlaybackStoreError.notCached
        }
        let directory = entryDirectory(id)
        let url = payload(in: directory, name: entry.name)
        try requireLayout()
        guard let parent = try node(at: directory), parent.isPrivateDirectory,
              let leaf = try node(at: url), leaf.isRegular, leaf.singleLink, leaf.size == entry.byteCount else {
            reconcile()
            throw OfflinePlaybackStoreError.notCached
        }
        let token = UUID()
        pins[id, default: []].insert(token)
        return OfflinePlaybackLease(url: url, entry: entry, token: token, validate: { [self] in
            try requireLayout()
            guard pins[id]?.contains(token) == true,
                  let currentParent = try node(at: directory), currentParent.isPrivateDirectory,
                  currentParent.identity == parent.identity,
                  let current = try node(at: url), current.isRegular, current.singleLink,
                  current.version == leaf.version else {
                throw OfflinePlaybackStoreError.notCached
            }
        }, releasePin: { [self] in
            releasePin(for: id, token: token)
        })
    }

    /// A retired pin may still play, but a released, foreign or changed
    /// lease cannot read a companion, including after the I/O suspension.
    func companion(for lease: OfflinePlaybackLease) async -> CachedMusicCompanion? {
        let directory = entryDirectory(lease.id)
        let url = directory.appendingPathComponent(CachedMusicCompanionFile.name)
        @MainActor func live() -> Bool {
            !Task.isCancelled && pins[lease.id]?.contains(lease.token) == true && (try? lease.validatedURL()) == lease.url
        }
        while lease.entry.isCachedMusic, live(), let item = try? node(at: url), item.isCompanion,
              let file = CachedMusicCompanionFile(in: directory) {
            let result = try? await file.load(item.version, for: lease.entry)
            guard live(), let current = try? node(at: url), current.isCompanion else { return nil }
            if current.version == item.version { return result }
            // A partial merge committed while reading. Reopen the new record.
        }
        return nil
    }

    private struct MusicSnapshot {
        let parent: DirectoryIdentity
        let audio: LocalTransferVersion
        let index: LocalTransferVersion
        let companion: LocalTransferVersion?
    }

    private func snapshot(of entry: OfflinePlaybackEntry) throws -> MusicSnapshot? {
        try requireLayout()
        let directory = entryDirectory(entry.id)
        guard let parent = try node(at: directory), parent.isPrivateDirectory,
              let audio = try node(at: payload(in: directory, name: entry.name)),
              audio.isRegular, audio.singleLink, audio.size == entry.byteCount,
              let record = try node(at: index(in: directory)), record.isRegular, record.singleLink else { return nil }
        let extra = try node(at: directory.appendingPathComponent(CachedMusicCompanionFile.name))
        guard extra?.isCompanion != false, extra?.size == companionSizes[entry.id] else { return nil }
        return MusicSnapshot(parent: parent.identity, audio: audio.version, index: record.version, companion: extra?.version)
    }

    /// The caller authorizes the exact recording. Compare-and-retry if a
    /// concurrent partial merge or LRU update changed the observed files.
    /// No suspension between the final checks, rename and accounting update.
    @discardableResult
    func mergeCompanion(_ companion: CachedMusicCompanion, into entry: OfflinePlaybackEntry) async -> Bool {
        guard !companion.isEmpty, entry.isCachedMusic else { return false }
        let generation = captureGeneration
        @MainActor func visible() -> OfflinePlaybackEntry? {
            guard !Task.isCancelled, !loadFailed, limitBytes > 0, !clearRequested,
                  generation == captureGeneration, !deleting.contains(entry.id) else { return nil }
            return entries.first { $0.hasSamePayload(as: entry) }
        }
        while let current = visible(), let before = try? snapshot(of: current),
              let file = CachedMusicCompanionFile(in: entryDirectory(current.id)) {
            let plan = try? await file.merging(companion, for: current, index: before.index, previous: before.companion)
            guard let live = visible(), let now = try? snapshot(of: live),
                  before.parent == now.parent, before.audio == now.audio else { return false }
            if now.index != before.index || now.companion != before.companion { continue }
            guard let plan, let used = completedBytes else { return false }
            let headroom = active?.diskHeadroom ?? 0
            if let bytes = plan.bytes {
                guard let updated = install(bytes, for: live.id, in: file, replacing: now.companion,
                                            used: used, headroom: headroom) else { return false }
                completedBytes = updated
            }
            // Fill only after the companion is durable. A missing/oversized
            // preview or a failed index rename cannot undo either payload.
            if let info = plan.filledInfo, live.musicInfo?.thumbnail == nil,
               let position = entries.firstIndex(where: { $0.id == live.id }) {
                var row = live
                row.musicInfo = info
                if let data = try? indexData(row), canWrite(Int64(data.count), in: file, headroom: headroom),
                   (try? file.replaceIndex(data, replacing: now.index)) != nil {
                    entries[position] = row
                    return true
                }
            }
            return plan.bytes != nil
        }
        return false
    }

    private func install(_ bytes: Data, for id: UUID, in file: CachedMusicCompanionFile,
                         replacing previous: LocalTransferVersion?, used: Int64, headroom: Int64) -> Int64? {
        let size = Int64(bytes.count)
        let retained = used - (previous?.size ?? 0)
        // Never spend the allowance or free space promised to an active audio writer.
        let reserved = active?.reservation.allowance ?? 0
        guard retained >= 0, retained <= limitBytes - reserved - size, canWrite(size, in: file, headroom: headroom),
              (try? file.install(bytes, replacing: previous)) != nil else { return nil }
        companionSizes[id] = size
        return retained + size
    }

    private func canWrite(_ size: Int64, in file: CachedMusicCompanionFile, headroom: Int64) -> Bool {
        let unwritten = (active?.reservation.allowance ?? 0) - (active?.written ?? 0)
        guard let free = capacity(file.directory), free >= size + unwritten else { return false }
        return free - size - unwritten >= headroom
    }

    func markPlayed(_ id: UUID) {
        guard let position = entries.firstIndex(where: { $0.id == id }) else { return }
        var entry = entries[position]
        entry.lastPlayedAt = max(entry.lastPlayedAt ?? entry.insertedAt, clock())
        do {
            try requireLayout()
            let directory = entryDirectory(id)
            guard try node(at: directory)?.isDirectory == true,
                  try regularSize(at: index(in: directory)) != nil,
                  try regularSize(at: payload(in: directory, name: entry.name)) == entry.byteCount else {
                reconcile()
                return
            }
            try writeIndex(entry, in: directory)
            entries[position] = entry
            sortEntries()
        } catch {
            reconcile()
            loadFailed = true
        }
    }

    func reconcile() { refresh(trim: true) }

    private var staging: URL { root.appendingPathComponent(".staging", isDirectory: true) }
    private var published: URL { root.appendingPathComponent("entries", isDirectory: true) }
    private func stageDirectory(_ id: UUID) -> URL { staging.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func entryDirectory(_ id: UUID) -> URL { published.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func index(in directory: URL) -> URL { directory.appendingPathComponent("entry.json") }

    private func payload(in directory: URL, name: String) -> URL {
        // The display name is never used as a path. Preserve a small, safe extension for AVFoundation.
        let suffix = name.lastIndex(of: ".").map { String(name[name.index(after: $0)...]) } ?? ""
        let safe = !suffix.isEmpty && suffix.utf8.count <= 16 && suffix.utf8.allSatisfy(Self.isASCIIAlphanumeric)
        return directory.appendingPathComponent(safe ? "media.\(suffix.lowercased())" : "media")
    }

    private func isPinned(_ id: UUID) -> Bool { pins[id]?.isEmpty == false }

    private func releasePin(for id: UUID, token: UUID) {
        guard pins[id]?.remove(token) != nil, !isPinned(id) else { return }
        pins[id] = nil
        if deleting.contains(id) || clearRequested || loadFailed { reconcile() }
    }

    private func endWriter(_ writer: Writer, failure: Bool = false, reconcileAfter: Bool = true) {
        writer.reservation.dispatch.retire()
        active = nil
        do {
            // A purge may already have removed the entire stage hierarchy.
            // Check all ancestors before inspecting the stage itself.
            if try validatedStageParent(), let stage = try node(at: writer.reservation.directory) {
                guard stage.identity == writer.stageIdentity else { throw OfflinePlaybackStoreError.storageUnavailable }
                try removeIfPresent(writer.reservation.directory)
            }
        } catch {
            completedBytes = nil
            loadFailed = true
            return
        }
        if failure {
            // In particular a destination collision must not be treated as a successful publication.
            completedBytes = nil
            loadFailed = true
        } else if reconcileAfter {
            // Honor existing pending removals, but do not start fresh cap eviction from an abort.
            refresh(trim: false)
        }
    }

    private nonisolated static func moreRecent(_ lhs: OfflinePlaybackEntry, _ rhs: OfflinePlaybackEntry) -> Bool {
        let left = lhs.lastPlayedAt ?? lhs.insertedAt
        let right = rhs.lastPlayedAt ?? rhs.insertedAt
        if left != right { return left > right }
        if lhs.insertedAt != rhs.insertedAt { return lhs.insertedAt > rhs.insertedAt }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private func sortEntries() { entries.sort(by: Self.moreRecent) }

    /// Preserve recency order in the library, but spend automatic copies first
    /// within each eviction pass. The caller handles pins and pending removals.
    private static func evictionOrder(_ recentFirst: [OfflinePlaybackEntry], automaticOnly: Bool = false) -> [OfflinePlaybackEntry] {
        let oldestFirst = recentFirst.reversed()
        var candidates = oldestFirst.filter(\.isAutomaticTelegram)
        if !automaticOnly { candidates.append(contentsOf: oldestFirst.lazy.filter { !$0.isAutomaticTelegram }) }
        return candidates
    }

    /// Retire prior captures first, even below the cap. A pin may lose its index
    /// but not its payload, so neither it nor pending removals can fund a fill.
    private func evictionPlan(used: Int64, incoming: Int64, allowEviction: Bool, automaticOnly: Bool = false,
                              replacing prior: [OfflinePlaybackEntry] = [], limit: Int64? = nil) throws -> [OfflinePlaybackEntry] {
        let availableForOld = (limit ?? limitBytes) - incoming
        var remaining = used
        var victims = prior
        for entry in prior where !isPinned(entry.id) { remaining -= retainedSize(of: entry) }
        if allowEviction && remaining > availableForOld {
            // Recheck at publication: a playlist can commit while the stage is open.
            guard let protected: Set<UUID> = automaticOnly ? playlistEntryIDs(self) : [] else {
                throw OfflinePlaybackStoreError.insufficientRoom
            }
            let replaced = Set(prior.map(\.id))
            for entry in Self.evictionOrder(entries, automaticOnly: automaticOnly) {
                if remaining <= availableForOld { break }
                if replaced.contains(entry.id) || protected.contains(entry.id) || isPinned(entry.id) { continue }
                victims.append(entry)
                remaining -= retainedSize(of: entry)
            }
        }
        guard remaining <= availableForOld else { throw OfflinePlaybackStoreError.insufficientRoom }
        return victims
    }

    private func refresh(trim: Bool, shrinking: Bool = false) {
        companionSizes.removeAll(keepingCapacity: true)
        var visible: [OfflinePlaybackEntry] = []
        var evicted: Set<UUID> = []
        var retiredBytes: Int64 = 0
        var total: Int64 = 0
        var failed = false
        do {
            if let cachesAnchor { try ensureDirectory(cachesAnchor) }
            if let ownedParent { try ensureDirectory(ownedParent, requirePrivate: true) }
            try ensureDirectory(root, requirePrivate: ownedParent != nil)
            try ensureDirectory(published)
            // Never traverse the active stage, including after fencing or a reconcile on foregrounding.
            if active != nil, try node(at: staging) == nil { fenceWriter() }
            try ensureDirectory(staging, requirePrivate: true)
            for directory in try children(of: staging) {
                if let writer = active, UUID(uuidString: directory.lastPathComponent) == writer.reservation.id { continue }
                do { try removeIfPresent(directory) } catch { failed = true }
            }

            var seenIDs: Set<UUID> = []
            var candidates: [OfflinePlaybackEntry] = []
            var superseded: [String: Set<UUID>] = [:]
            let directories = try children(of: published).sorted { $0.lastPathComponent < $1.lastPathComponent }
            for directory in directories {
                do {
                    guard let id = UUID(uuidString: directory.lastPathComponent), directory.lastPathComponent == id.uuidString else {
                        try removeIfPresent(directory)
                        continue
                    }
                    seenIDs.insert(id)
                    if limitBytes == 0 || clearRequested || deleting.contains(id) {
                        let remaining = try discard(id)
                        try add(remaining, to: &retiredBytes)
                    } else if let entry = try readEntry(id, superseded: &superseded) {
                        candidates.append(entry)
                    } else {
                        let remaining = try discard(id)
                        try add(remaining, to: &retiredBytes)
                    }
                } catch {
                    failed = true
                }
            }
            // Resolve committed replacements before ordinary (scope, revision)
            // deduplication or trimming. Neither directory order nor clocks tell
            // us which verified copy replaced the other.
            var seenKeys: Set<Key> = []
            for entry in candidates {
                if superseded[entry.scope]?.contains(entry.id) != true, seenKeys.insert(Key(entry)).inserted {
                    visible.append(entry)
                } else {
                    do { try add(discard(entry.id), to: &retiredBytes) }
                    catch { failed = true }
                }
            }
            deleting.formIntersection(seenIDs)
            if !failed { clearRequested = false }

            visible.sort(by: Self.moreRecent)
            total = retiredBytes
            for entry in visible { try add(retainedSize(of: entry), to: &total) }
            if !failed && total - retiredBytes > limitBytes {
                // Pending bytes still count for admission and display, but will be reclaimed
                // without evicting additional files. Trim what can go now before deferring pins.
                var eventualTotal = total - retiredBytes
                func retire(_ entry: OfflinePlaybackEntry) throws {
                    evicted.insert(entry.id)
                    let size = retainedSize(of: entry)
                    let remaining = try discard(entry.id)
                    eventualTotal -= size
                    total -= size
                    try add(remaining, to: &total)
                }
                // A stop between the new directory rename and victim cleanup
                // must not re-run LRU before playlists restore. Roll back only
                // the incoming automatic copy, never an ID supplied by its index.
                if !shrinking {
                    let present = Set(visible.map(\.id))
                    for entry in visible where eventualTotal > limitBytes && entry.isAutomaticTelegram && !isPinned(entry.id) {
                        if entry.supersededIDs?.contains(where: present.contains) == true { try retire(entry) }
                    }
                }
                // The first readable refresh after an I/O error might be a
                // promotion. Resolve incomplete publication before it can erase
                // the rollback hint, but don't start ordinary LRU on admission.
                let ordered = trim ? Self.evictionOrder(visible.filter { !evicted.contains($0.id) }) : []
                // The store never publishes extras above the retained cap. An
                // unexpected overage (e.g. an enlarged file found on relaunch)
                // must not cost a playable song. Explicit limit reductions
                // still trim whole entries in the usual LRU order.
                if !shrinking {
                    for entry in ordered where eventualTotal > limitBytes && !isPinned(entry.id) {
                        guard let size = companionSizes[entry.id] else { continue }
                        let url = entryDirectory(entry.id).appendingPathComponent(CachedMusicCompanionFile.name)
                        try removeIfPresent(url)
                        companionSizes[entry.id] = nil
                        eventualTotal -= size
                        total -= size
                    }
                }
                for pinned in [false, true] {
                    for entry in ordered where eventualTotal > limitBytes && isPinned(entry.id) == pinned {
                        try retire(entry)
                    }
                }
            }
        } catch {
            failed = true
        }
        entries = visible.filter { !deleting.contains($0.id) && !evicted.contains($0.id) }
        completedBytes = failed ? nil : total
        loadFailed = failed
        if failed { fenceWriter() }
        if let writer = active, writer.expectedBytes == nil, total > limitBytes - writer.reservation.allowance {
            fenceWriter()
        }
    }

    /// Retire index first so a restart never rediscovers a pending pinned snapshot.
    /// Keep the directory and local URL in place until the last reader releases.
    private func discard(_ id: UUID) throws -> Int64 {
        deleting.insert(id)
        companionSizes[id] = nil
        let directory = entryDirectory(id)
        let isDirectory = try node(at: directory)?.isDirectory == true
        if isDirectory { try removeIfPresent(index(in: directory)) }
        if isDirectory, isPinned(id) {
            var remaining: Int64 = 0
            for child in try children(of: directory) {
                if let item = try node(at: child), item.isRegular { try add(item.size, to: &remaining) }
            }
            return remaining
        }
        try removeIfPresent(directory)
        deleting.remove(id)
        return 0
    }

    private func readEntry(_ id: UUID, superseded: inout [String: Set<UUID>]) throws -> OfflinePlaybackEntry? {
        let directory = entryDirectory(id)
        guard try node(at: directory)?.isDirectory == true else { return nil }
        let contents = try children(of: directory)
        // Unlink a bogus extra first: even a hard link to the index or
        // payload must not make the real file fail its single-link test.
        let extra = contents.first { $0.lastPathComponent == CachedMusicCompanionFile.name }
        let item = extra.flatMap { try? node(at: $0) }
        if let extra, item?.isCompanion != true { try? removeIfPresent(extra) }
        guard let size = try regularSize(at: index(in: directory)), size > 0, size <= 16_384 else { return nil }
        let data = try Data(contentsOf: index(in: directory))
        guard let entry = try? JSONDecoder().decode(OfflinePlaybackEntry.self, from: data), entry.id == id,
              Self.validName(entry.name), Self.validScope(entry.scope), Self.validRevision(entry.revision),
              entry.revision == entry.revision.lowercased(), entry.byteCount > 0,
              entry.musicInfo?.isValid != false else { return nil }
        // Even if the OS purged the new payload, its committed retirement stands.
        if !entry.isAutomaticTelegram, let prior = entry.supersededIDs { superseded[entry.scope, default: []].formUnion(prior) }
        let file = payload(in: directory, name: entry.name)
        guard try regularSize(at: file) == entry.byteCount else { return nil }
        // Reconciliation only stats the optional file. Hash and parse it
        // off-main for a specific lease or merge, never for the whole list.
        for child in contents where child.lastPathComponent != file.lastPathComponent
            && child.lastPathComponent != index(in: directory).lastPathComponent {
            if child == extra {
                if entry.isCachedMusic, let item, item.isCompanion {
                    companionSizes[id] = item.size
                } else { try? removeIfPresent(child) }
            } else { try removeIfPresent(child) }
        }
        return entry
    }

    private func moveExclusively(_ source: URL, to destination: URL) throws {
        guard renamex_np(source.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw posixError() }
    }

    private func indexData(_ entry: OfflinePlaybackEntry) throws -> Data {
        let data = try JSONEncoder().encode(entry)
        guard data.count <= 16_384 else { throw OfflinePlaybackStoreError.storageUnavailable }
        return data
    }

    private func writeIndex(_ entry: OfflinePlaybackEntry, in directory: URL) throws {
        try indexData(entry).write(to: index(in: directory), options: .atomic)
    }

    private func add(_ bytes: Int64, to total: inout Int64) throws {
        let (next, overflow) = total.addingReportingOverflow(bytes)
        guard bytes >= 0, !overflow else { throw OfflinePlaybackStoreError.storageUnavailable }
        total = next
    }

    private func validatedStageParent() throws -> Bool {
        if let cachesAnchor, try node(at: cachesAnchor)?.isDirectory != true { return false }
        if let ownedParent, try node(at: ownedParent)?.isPrivateDirectory != true { return false }
        guard let rootNode = try node(at: root), rootNode.isDirectory,
              ownedParent == nil || rootNode.isPrivateDirectory else { return false }
        return try node(at: staging)?.isPrivateDirectory == true
    }

    private func requireLayout() throws {
        guard try validatedStageParent(), try node(at: published)?.isDirectory == true else {
            throw OfflinePlaybackStoreError.storageUnavailable
        }
    }

    private func ensureDirectory(_ url: URL, requirePrivate: Bool = false) throws {
        if try node(at: url) == nil {
            try files.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        guard let item = try node(at: url), item.isDirectory, !requirePrivate || item.isPrivateDirectory else {
            throw OfflinePlaybackStoreError.storageUnavailable
        }
    }

    private func children(of url: URL) throws -> [URL] {
        try files.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
    }

    private func removeIfPresent(_ url: URL) throws {
        guard let item = try node(at: url) else { return }
        if !item.isDirectory {
            if unlink(url.path) != 0 && errno != ENOENT { throw posixError() }
            return
        }
        do { try files.removeItem(at: url) }
        catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileNoSuchFileError { }
    }

    private struct DirectoryIdentity: Equatable {
        let device: dev_t
        let inode: ino_t
    }

    private struct Node {
        let mode: mode_t
        let size: Int64
        let singleLink: Bool
        let identity: DirectoryIdentity
        // ctime and mtime with nanoseconds on the audio itself. Updating
        // the parent index (LRU/Clear) must not break a reader's lease.
        let version: LocalTransferVersion
        let owner: uid_t
        var isCompanion: Bool { isRegular && singleLink && owner == geteuid() && CachedMusicCompanion.fileSizes.contains(size) }
        var isPrivateDirectory: Bool { isDirectory && owner == geteuid() && mode & 0o077 == 0 }
        var isDirectory: Bool { mode & mode_t(S_IFMT) == mode_t(S_IFDIR) }
        var isRegular: Bool { mode & mode_t(S_IFMT) == mode_t(S_IFREG) }
    }

    private func node(at url: URL) throws -> Node? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw posixError()
        }
        return Node(mode: info.st_mode, size: info.st_size, singleLink: info.st_nlink == 1,
                    identity: DirectoryIdentity(device: info.st_dev, inode: info.st_ino),
                    version: DownloadDestination.version(of: info), owner: info.st_uid)
    }

    private func regularSize(at url: URL) throws -> Int64? {
        guard let item = try node(at: url), item.isRegular, item.singleLink else { return nil }
        return item.size
    }

    private func posixError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }

    private static func clampedLimit(_ bytes: Int64) -> Int64 { min(maximumLimit, max(0, bytes)) }

    private static func validName(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value != "." && value != ".."
            && value.utf8.count <= 255 && !value.contains("/") && !value.contains("\\")
            && !value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private static func validScope(_ value: String) -> Bool {
        // Accept opaque token encodings; the caller must hash the source identity, never pass it raw.
        (1...128).contains(value.utf8.count) && value.utf8.allSatisfy { isASCIIAlphanumeric($0) || $0 == 45 || $0 == 95 }
    }

    private static func validRevision(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }

    private nonisolated static func isASCIIAlphanumeric(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
    }
}
