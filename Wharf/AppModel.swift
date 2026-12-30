import CryptoKit
import Darwin
import Foundation
import Network
import SwiftUI
import UIKit
import WharfTelegram

struct FolderRoute: Hashable {
    var location: LocationRef
    var path: String
}

/// Pushes a folder onto the path of the NavigationStack folder screens are in.
/// Grid tiles open folders with it instead of a NavigationLink: a grid line is
/// one List row, and a List row opens every NavigationLink in it on a tap.
/// Equal by `stack`, so redrawing the view that sets it doesn't redraw the
/// folder screens reading it (the closure only appends to State).
struct PushFolderAction: Equatable {
    let stack: String
    let push: (FolderRoute) -> Void
    func callAsFunction(_ route: FolderRoute) { push(route) }
    static func == (a: Self, b: Self) -> Bool { a.stack == b.stack }
}

extension EnvironmentValues {
    @Entry var pushFolder: PushFolderAction? = nil
}

enum SortKey: String, CaseIterable, Identifiable {
    case name, date, size, kind
    var id: String { rawValue }
    var label: String {
        switch self {
        case .name: "Name"
        case .date: "Date Modified"
        case .size: "Size"
        case .kind: "Kind"
        }
    }
}

enum SortDirection: String, CaseIterable, Identifiable {
    case ascending, descending
    var id: String { rawValue }
    var label: String { self == .ascending ? "Ascending" : "Descending" }
}

enum BrowserLayout: String {
    case list, grid
}

extension LocationRef {
    /// Mirrors spec(for:directory:) without resolving a grant, opening a connection
    /// or reading a secret. The private inbox still has its own send-only rules.
    var usesLocalTransferEngine: Bool {
        switch self {
        case .local, .folder, .shareInbox: true
        case .connection: false
        }
    }

    func canVerifyMove(to destination: LocationRef) -> Bool {
        self != .shareInbox && destination != .shareInbox && usesLocalTransferEngine && destination.usesLocalTransferEngine
    }
}

enum TransferIntent: String, Codable { case download }
enum RetryRestriction: String, Codable { case staleLocation, send, superseded }
enum TransferCancellation { case requesting, awaitingStatus, failed }

struct TransferJob: Identifiable, Codable, Equatable {
    var id: String
    var action: String
    var name: String
    var source: LocationRef
    var sourcePath: String
    var sourceLabel: String
    var destination: LocationRef
    var destinationDirectory: String
    var destinationName: String
    var destinationLabel: String
    var state: String
    var bytes: Int64
    var total: Int64?
    var message: String
    var code: String
    var sourcePresent: Bool?
    var destinationExists: Bool?
    var newNames: [String]
    var resumes = false
    var backgroundCompletion = false
    var replace: Bool
    var started = Date()
    var sampleBytes: Int64 = 0
    var sampleDate = Date()
    var speed: Double?
    var eta: TimeInterval?
    /// Telegram chat (and topic) the file was sent to, for "To {chat}".
    var destinationChat: String?
    var savedFileIdentity: DownloadFileIdentity? = nil
    var intent: TransferIntent? = nil
    /// A send, an already retried attempt, or an identity invalidated by a
    /// place edit. Optional so earlier transfers.json files still decode.
    var retryRestriction: RetryRestriction? = nil
    /// Captured before the original engine start, never inferred on relaunch.
    var sourceVersion: LocalTransferVersion? = nil
    /// Only non-music Telegram downloads can retry. Never infer their owner
    /// from the connection currently occupying a historical UUID.
    var telegramDownloadOwner: String? = nil
    /// Compare a Files binding without saving a second usable bookmark or opening the folder.
    var destinationFolderDigest: Data? = nil
    /// Captured in the foreground picker, never inferred at completion or from history.
    var pickedDirectory: PickedDirectoryBinding? = nil

    struct Attempt: Hashable {
        let id: String
        let started: Date
    }
    var attempt: Attempt { Attempt(id: id, started: started) }
    var canCancel: Bool { state == "waiting" || state == "copying" }
    var isActive: Bool { canCancel || state == "moving" }

    /// A path lookup after Remove cannot establish which file, if any, survived.
    /// An interrupted attempt can also have advanced beyond its last saved poll.
    var moveNotConfirmed: Bool {
        action == "move" && ["source-delete", "unconfirmed", "interrupted"].contains(code)
    }

    var stoppedMove: Bool {
        action == "move" && (moveNotConfirmed || ["source-changed", "destination-changed", "verification-failed",
                                                  "move-copy-unverified", "move-unavailable", "changed"].contains(code))
    }

    /// Earlier beta 24 understands this restriction, not all later stop codes.
    var needsMoveRetryBarrier: Bool {
        action == "move" && retryRestriction == nil && (isActive ||
            ["interrupted", "move-unavailable", "move-copy-unverified", "changed"].contains(code))
    }

    func matchesRetrySource(_ current: LocalTransferVersion?) -> Bool {
        // Old and remote Moves cannot prove which file a retry would delete.
        guard let sourceVersion else { return action == "copy" }
        return current == sourceVersion
    }

    /// Equal apart from the speed sample (speed, ETA and when and where it was
    /// taken). That sample changes every second while a job runs and is no
    /// reason on its own to write the history again.
    func sameRecord(as other: TransferJob) -> Bool {
        var mine = self, theirs = other
        mine.clearSpeedSample()
        theirs.clearSpeedSample()
        return mine == theirs
    }

    private mutating func clearSpeedSample() {
        sampleBytes = 0
        sampleDate = .distantPast
        speed = nil
        eta = nil
    }
}

struct TransferTarget: Hashable {
    let location: LocationRef
    let directory: String
    let name: String
}

/// Replace consent requires both the exact target and a verifiable version.
struct TransferReplacement: Equatable {
    let target: TransferTarget
    let localFile: LocalTransferVersion
}

struct TransferNameRules {
    var caseSensitive: Bool

    func key(_ name: String) -> String {
        caseSensitive ? name : name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
    }

    func keepBoth(_ name: String, reserved: Set<String>) -> String {
        NameRules.keepBothName(original: name, existing: reserved, key: key)
    }
}

/// Local-only Download paths are data, not display labels or security-scoped folders.
enum DownloadDestination {
    static func isComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\\") && !name.contains("\u{0}")
    }

    static func isRelativePath(_ path: String) -> Bool {
        !path.isEmpty && path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { isComponent(String($0)) }
    }

    static func directoryURL(root: URL, path: String) -> URL? {
        var url = root.resolvingSymlinksInPath()
        func isDirectory(_ url: URL) -> Bool {
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
            return values.isDirectory == true && values.isSymbolicLink == false
        }
        guard isDirectory(url) else { return nil }
        if path.isEmpty { return url }
        guard isRelativePath(path) else { return nil }
        for part in path.split(separator: "/") {
            url.append(path: String(part), directoryHint: .isDirectory)
            guard isDirectory(url) else { return nil }
        }
        return url
    }

    private static func fileInfo(_ url: URL) -> stat? {
        var info = stat()
        let found = url.withUnsafeFileSystemRepresentation { path in
            guard let path else { return false }
            return Darwin.lstat(path, &info) == 0
        }
        return found ? info : nil
    }

    private static func regularFileInfo(_ url: URL) -> stat? {
        guard let info = fileInfo(url), (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { return nil }
        return info
    }

    static func hasExactRegularFile(named name: String, in folder: URL) -> Bool {
        replacementFile(named: name, in: folder) != nil
    }

    static func replacementFile(named name: String, in folder: URL) -> LocalTransferVersion? {
        // A stat by itself can match a differently spelled entry on a
        // case-insensitive volume. Without a fresh exact listing there is no Replace.
        guard isComponent(name), let entries = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
              entries.contains(where: { $0.utf8.elementsEqual(name.utf8) }) else { return nil }
        return version(at: folder.appending(path: name, directoryHint: .notDirectory))
    }

    static func version(at file: URL) -> LocalTransferVersion? {
        guard let info = regularFileInfo(file) else { return nil }
        return version(of: info)
    }

    static func version(of info: stat) -> LocalTransferVersion {
        .init(identity: identity(info), size: info.st_size, modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
              modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec))
    }

    static func entryExists(_ url: URL) -> Bool {
        fileInfo(url) != nil // Includes dangling symlinks.
    }

    private static func completionTarget(_ job: TransferJob, root: URL) -> URL? {
        guard job.intent == .download, job.destination == .local, job.action == "copy", job.state == "completed",
              isComponent(job.destinationName), let folder = directoryURL(root: root, path: job.destinationDirectory) else { return nil }
        return folder.appending(path: job.destinationName, directoryHint: .notDirectory)
    }

    private static func identity(at url: URL, size: Int64?) -> DownloadFileIdentity? {
        guard let info = regularFileInfo(url) else { return nil }
        if let size, info.st_size != size { return nil }
        return identity(info)
    }

    private static func identity(_ info: stat) -> DownloadFileIdentity {
        return DownloadFileIdentity(device: info.st_dev, inode: info.st_ino,
                                    changedSeconds: Int64(info.st_ctimespec.tv_sec), changedNanoseconds: Int64(info.st_ctimespec.tv_nsec))
    }

    /// Confirm only the regular file installed from this still-open staging inode.
    static func installedSampleIdentity(at target: URL, stagedDevice: Int32, stagedInode: UInt64, size: Int64) -> DownloadFileIdentity? {
        guard let installed = identity(at: target, size: size), installed.device == stagedDevice,
              installed.inode == stagedInode else { return nil }
        return installed
    }

    static func confirmedFileIdentity(_ job: TransferJob, root: URL) -> DownloadFileIdentity? {
        guard let file = completionTarget(job, root: root) else { return nil }
        return identity(at: file, size: job.total)
    }

    static func completedFile(_ job: TransferJob, root: URL) -> URL? {
        guard let expected = job.savedFileIdentity, let file = completionTarget(job, root: root),
              identity(at: file, size: job.total) == expected else { return nil }
        return file
    }
}

struct ListingPresentation: Identifiable {
    var id = UUID()
    var title: String
    var message: String
    var offerEdit: Bool
    var offerGoUp: Bool
    var offerRetry: Bool
    var detail: String?
}

enum FileSort {
    static func apply(_ items: [EngineItem], key: SortKey, direction: SortDirection) -> [EngineItem] {
        items.sorted { a, b in
            if a.isDir != b.isDir { return a.isDir }
            let ascending = compare(a, b, key: key)
            if ascending == .orderedSame {
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            let isAsc = ascending == .orderedAscending
            return direction == .ascending ? isAsc : !isAsc
        }
    }

    private static func compare(_ a: EngineItem, _ b: EngineItem, key: SortKey) -> ComparisonResult {
        switch key {
        case .name:
            return a.name.localizedStandardCompare(b.name)
        case .date:
            return (a.modTime ?? "").compare(b.modTime ?? "")
        case .size:
            let asize = a.hasSize ? a.size : -1
            let bsize = b.hasSize ? b.size : -1
            if asize == bsize { return .orderedSame }
            return asize < bsize ? .orderedAscending : .orderedDescending
        case .kind:
            return kind(a).localizedStandardCompare(kind(b))
        }
    }

    static func kind(_ item: EngineItem) -> String {
        if item.isDir { return "Folder" }
        let ext = (item.name as NSString).pathExtension
        return ext.isEmpty ? "File" : ext.uppercased()
    }
}

enum FileText {
    static func metadata(for item: EngineItem) -> String {
        var parts: [String] = []
        if item.isDir {
            if let count = item.count, count >= 0 {
                parts.append(count == 1 ? "1 item" : "\(count) items")
            }
        } else if item.hasSize {
            parts.append(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
        }
        if let raw = item.modTime {
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime]
            if let date = formatter.date(from: raw) {
                parts.append(date.formatted(date: .abbreviated, time: .shortened))
            }
        }
        return parts.joined(separator: " · ")
    }

    static func symbol(for item: EngineItem) -> String {
        if item.isDir { return "folder" }
        switch (item.name as NSString).pathExtension.lowercased() {
        case "mp4", "mov", "m4v": return "film"
        case "mp3", "m4a", "aac", "wav", "flac": return "waveform"
        case "png", "jpg", "jpeg", "heic", "gif": return "photo"
        case "zip", "gz": return "doc.zipper"
        default: return "doc"
        }
    }

    static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    /// A change the server refused for lack of permission, such as a read-only
    /// WebDAV share answering 403.
    static let readOnlyLocation = "This location is read-only."

    /// A picked folder whose access lapsed; a permission problem on this
    /// device, not a server refusing the change.
    static let accessNeeded = "Access Needed"

    /// Whether a failed write was refused for permission, not a timeout or
    /// other failure.
    static func isRefused(_ error: Error) -> Bool {
        guard let failure = error as? EngineFailure else { return false }
        return failure.code == "denied" && failure.message != accessNeeded
    }

    /// The message for a failed new folder, rename or delete: a name clash or a
    /// refusal says so, anything else gets `fallback`.
    static func change(_ error: Error, fallback: String) -> String {
        if isRefused(error) { return readOnlyLocation }
        return (error as? EngineFailure)?.code == "exists" ? "An item with that name already exists here." : fallback
    }

    /// A failed transfer's reason. The engine reports "denied" only when the
    /// write was refused; a Telegram chat keeps its own reason.
    static func transferFailure(code: String, message: String, toTelegram: Bool, moving: Bool = false) -> String? {
        if code == "denied" && !toTelegram { return readOnlyLocation }
        if code == "access-denied" && !toTelegram { return String(localized: "Wharf couldn’t access the file or folder.") }
        if toTelegram && message == "You don't have permission to send files to this chat." { return message }
        return safeFailure(code: code, message: message, moving: moving)
    }

    /// Stored history can contain a truncated engine error, including a full
    /// sandbox path. Render a known reason, never the arbitrary raw text.
    private static func safeFailure(code: String, message: String, moving: Bool = false) -> String? {
        switch code {
        case "name-too-long": return String(localized: "The file name is too long for this folder. Use a shorter name.")
        case "path-too-long": return String(localized: "The path is too long. Choose a folder closer to the top level.")
        case "download-unconfirmed": return String(localized: "Wharf couldn’t confirm the local copy. Check the destination before retrying.")
        case "interrupted" where message == "Wharf closed before the result was confirmed. Check both locations before retrying.":
            return String(localized: "Wharf closed before the result was confirmed. Check both locations before retrying.")
        case "disk-full": return String(localized: "There isn’t enough free space on this device. Free up some space, then try again.")
        case "source-denied": return String(localized: "You don’t have permission to copy this file.")
        case "protected": return String(localized: "Telegram doesn't allow this file to be copied from this chat.")
        case "destination-denied": return String(localized: "You can't add files to this folder.")
        case "timeout": return String(localized: "The server didn't respond.")
        case "offline": return String(localized: "Connect to a network, then try again.")
        case "notfound": return String(localized: "It may have been moved or deleted.")
        case "exists": return String(localized: "An item with that name already exists here.")
        case "auth": return String(localized: "Check the sign-in details.")
        case "denied" where message == "Access could not be confirmed.": return message
        case "changed" where moving: return String(localized: "Check both folders before trying again.")
        case "source-changed": return String(localized: "Choose the file again from its original location.")
        case "destination-changed": return String(localized: "Check the file in the destination folder before replacing it.")
        default:
            guard !message.isEmpty else { return nil }
            return moving ? String(localized: "Check both folders before trying again.")
                : String(localized: "Check the file and destination folder before trying again.")
        }
    }

    static func downloadFailure(code: String, message: String) -> String? {
        switch code {
        case "access-denied":
            String(localized: "Wharf couldn’t access the file or folder.")
        default:
            // A generic Go copy refusal doesn't establish which side refused.
            safeFailure(code: code, message: message)
        }
    }

    enum Change {
        case createFolder, rename(String), delete(String), deleteItems(Int), copy(String)

        /// A batch delete's failure names only what failed: the item when
        /// exactly one did, otherwise the failed count (Camo msg3156).
        static func deleteFailure(_ failed: [String]) -> Change? {
            switch failed.count {
            case 0: nil
            case 1: .delete(failed[0])
            default: .deleteItems(failed.count)
            }
        }

        /// The alert title for a failed change; its only button is OK.
        var failureTitle: String {
            switch self {
            case .createFolder: "Couldn't Create Folder"
            case .rename(let name): "Couldn't Rename “\(name)”"
            case .delete(let name): "Couldn't Delete “\(name)”"
            case .deleteItems(let count): "Couldn't Delete \(count) Items"
            case .copy(let name): "Couldn't Copy “\(name)”"
            }
        }
    }

    static func listing(_ error: Error, name: String, isConnection: Bool) -> ListingPresentation {
        let failure = error as? EngineFailure
        let code = failure?.code ?? "other"
        switch code {
        case "fingerprint", "fingerprint-changed":
            return ListingPresentation(title: "Check Server Identity", message: "Edit this connection and test it to review the server fingerprint before connecting.", offerEdit: isConnection, offerGoUp: false, offerRetry: false, detail: nil)
        case "auth":
            return ListingPresentation(title: "Can't Sign In", message: "Check the sign-in details for “\(name)”.", offerEdit: isConnection, offerGoUp: false, offerRetry: true, detail: nil)
        case "offline":
            return ListingPresentation(title: "You're Offline", message: "Connect to a network, then try again.", offerEdit: false, offerGoUp: false, offerRetry: true, detail: nil)
        case "timeout":
            return ListingPresentation(title: "Connection Timed Out", message: "“\(name)” didn't respond. Check its address and that you can reach it from this network.", offerEdit: isConnection, offerGoUp: false, offerRetry: true, detail: nil)
        case "notfound":
            return ListingPresentation(title: "Folder Not Found", message: "It may have been moved or deleted.", offerEdit: false, offerGoUp: true, offerRetry: false, detail: nil)
        case "denied":
            return ListingPresentation(title: "Access Denied", message: "You don't have permission to open this folder.", offerEdit: isConnection, offerGoUp: false, offerRetry: false, detail: nil)
        default:
            let detail = failure?.message.isEmpty == false ? failure?.message : nil
            return ListingPresentation(title: "Couldn't Load Files", message: "Try again. If this keeps happening, check the connection settings.", offerEdit: isConnection, offerGoUp: false, offerRetry: true, detail: detail)
        }
    }
}

extension Notification.Name {
    static let wharfMusicScopeRetired = Notification.Name("WharfMusicScopeRetired")
}

@MainActor
final class AppModel: ObservableObject {
    @Published var connections: [Connection] = [] {
        willSet {
            if let id = offlineFillConnectionID, connections.first(where: { $0.id == id }) != newValue.first(where: { $0.id == id }) {
                suspendOfflineFill()
            }
        }
        didSet {
            for old in oldValue where old.service == .telegram {
                let replacements = connections.filter { $0.id == old.id }
                if replacements.count == 1, let replacement = replacements.first,
                   replacement.service == .telegram, replacement.user == old.user {
                    if replacement.guest != old.guest { try? invalidateCachedMusic(old.id) }
                    continue
                }
                localPlaylists.retireTelegram(old.id)
                if !telegramCache.closing.contains(old.id) { telegramCache.invalidateBrowseSession(old.id) }
            }
            for old in oldValue where musicScopes[.connection(old.id)] != nil {
                var replacement = connections.first { $0.id == old.id }
                replacement?.name = old.name // A label change doesn't rebind the root.
                if replacement != old { retireMusicScope(at: .connection(old.id)) }
            }
        }
    }

    private var offlineFillConnectionID: UUID? {
        guard let job = offlineCacheJob, job.active, case .connection(let id)? = job.file?.location else { return nil }
        return id
    }
    @Published var savedConnectionID: UUID?
    @Published var pickedFolders: [PickedFolder] = [] {
        didSet {
            for old in oldValue where musicScopes[.folder(old.id)] != nil {
                if pickedFolders.first(where: { $0.id == old.id })?.bookmark != old.bookmark {
                    retireMusicScope(at: .folder(old.id))
                }
            }
        }
    }
    @Published var failedConnections: Set<UUID> = []
    @Published var transfers: [TransferJob] = [] {
        didSet { pollTransfersIfNeeded() }
    }
    /// The history as last read from or written to transfers.json.
    private var savedTransfers: [TransferJob]?
    private var transferArchive = TransferArchive()
    private var unreadableFiles: Set<String> = []
    /// On once the app's window asks for it (`startTransferPolling`).
    private var transferPollingEnabled = false
    private var transferPoll: Task<Void, Never>?
    var transferPollInterval: Duration = .milliseconds(400)
    /// Opaque binding changes, including sign-in details kept outside Connection.
    @Published private(set) var placeRevisions: [LocationRef: UUID] = [:] {
        didSet {
            // Includes secret-only edits, before the first keychain write.
            for location in musicScopes.keys where oldValue[location] != placeRevisions[location] {
                retireMusicScope(at: location)
            }
        }
    }

    // Neither a saved UUID nor a credential-derived value identifies a Music
    // cache namespace. Start fresh each launch and on every authorization change.
    private var musicScopes: [LocationRef: MusicScope] = [:]

    func musicScope(for location: LocationRef) -> MusicScope? {
        if let existing = musicScopes[location] { return existing }
        switch location {
        case .local, .shareInbox: return nil
        case .connection(let id):
            guard let place = connections.first(where: { $0.id == id }), place.service != .telegram,
                  place.service != .email, !place.service.isSampleFixture else { return nil }
        case .folder(let id):
            guard pickedFolders.contains(where: { $0.id == id }) else { return nil }
        }
        let scope = MusicScope()
        musicScopes[location] = scope
        return scope
    }

    func acceptsMusicScope(_ scope: MusicScope?, at location: LocationRef) -> Bool {
        if let scope { return musicScopes[location] === scope && scope.isCurrent }
        return location == .local || location == .shareInbox || isTelegram(location)
    }

    private func retireMusicScope(at location: LocationRef) {
        guard let scope = musicScopes.removeValue(forKey: location) else { return }
        scope.retire()
        MediaFolderStore.retireMusicScope(scope)
        NotificationCenter.default.post(name: .wharfMusicScopeRetired, object: scope)
    }

    // A historical connection UUID alone cannot authorize showing a chat name.
    // Keep this proof in memory only; a new login requires fresh confirmation.
    var sendSessions: [String: TelegramBrowseSession] = [:]
    private var startingRetries: Set<TransferJob.Attempt> = []
    private var startingTargets: Set<TransferTarget> = []
    // A receipt pins three descriptors. Never persist it or infer one from history.
    private var lyricReplacements: [String: (started: Date, target: TransferTarget, action: String,
                                             change: SyncedLyricsStore.LocalChange)] = [:]
    var transferStart: @MainActor (EngineRequest) async throws -> EngineResponse = { try await EngineClient.call($0) }
    var transferCancel: @MainActor (String) async throws -> EngineResponse = { id in
        try await EngineClient.call(EngineRequest(op: "transferCancel", id: id))
    }
    /// Cancel is a request, not an engine state. Never persist it as a result.
    @Published private(set) var transferCancellations: [TransferJob.Attempt: TransferCancellation] = [:]
    /// One job's status from the engine. Tests replace it.
    var transferStatus: @MainActor (String) async -> EngineData? = { id in
        try? await EngineClient.call(EngineRequest(op: "transferStatus", id: id)).data
    }
    // This is deliberately not part of transfer-history persistence or any
    // destination in the Share extension. Ready state comes from the store.
    @Published var offlineCacheJob: OfflineCacheJob?
    @Published var offlineCacheIssue: OfflineCacheIssue?
    var offlineCacheDeadline: Task<Void, Never>?
    private var loadedPlaybackStore: OfflinePlaybackStore?
    var offlinePlayback: OfflinePlaybackStore {
        get {
            if let loadedPlaybackStore { return loadedPlaybackStore }
            let store = OfflinePlaybackStore(root: publishesSharedPlaces ? nil : support.appendingPathComponent("OfflinePlayback"))
            loadedPlaybackStore = store
            return store
        }
        set { loadedPlaybackStore = newValue }
    }

    // A new store has just reconciled on init.
    func refreshPlaybackStoreIfLoaded() { loadedPlaybackStore?.reconcile() }
    private(set) var musicOwnerRestoreDeferred = false
    lazy var musicOwners = MusicCacheOwners(parent: publishesSharedPlaces ? .cachesDirectory : support, revocations: support)
    weak var musicCapture: PlayedMusicCapture?
    weak var automaticTelegramWriter: TelegramPlayCapture?
    // The single admitted Telegram writer can be fenced even when no version
    // of this message has been published yet. Never persist the reservation.
    var telegramMusicStage: (id: UUID, scope: String)?
    weak var musicViewer: ViewerCenter?
    // Only a currently validated stream can contribute its displayed words/art.
    // No separate song history or foreground metadata survives a player teardown.
    weak var musicMetadataPlayer: PlaybackController?
    lazy var localPlaylists = LocalPlaylistStore(model: self, support: support)
    private var loadedHistory: MediaHistoryStore?
    var mediaHistory: MediaHistoryStore {
        if let loadedHistory { return loadedHistory }
        let store = MediaHistoryStore(localRoot: localRoot, support: support)
        loadedHistory = store
        return store
    }

    func refreshMediaHistoryIfLoaded() { loadedHistory?.reconcile() }

    @Published var sortKey: SortKey = .name
    @Published var sortDirection: SortDirection = .ascending
    @Published var layout: BrowserLayout = .list
    @Published private(set) var offline = false

    private let googleDriveSample: GoogleDriveSample
    private let oneDriveSample: OneDriveSample
    private let dropboxSample: DropboxSample
    let localRoot: URL
    let shareInbox: URL?
    private let support: URL
    /// Only isolated installations may provide a temporary test grant.
    private let isolatedPickedFolder: ((PickedFolder) -> URL?)?
    #if DEBUG
    // Only sandboxed libraries may inject a synthetic, offline session.
    var isolatedPlaylistOwner: ((Connection) -> Int64?)?
    func setIsolatedOffline(_ value: Bool) {
        if !publishesSharedPlaces { offline = value }
    }
    #endif
    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "ad.neko.wharf.network")
    private var grantedFolders: [UUID: URL] = [:]
    /// Folders that refused a write this session (FolderViewStore keys). The
    /// only way Wharf knows a remote folder is unwritable before copying.
    @Published private(set) var refusedFolders: Set<String> = []
    /// Telegram titles, chats and thumbnails; dropped on sign-out.
    private(set) lazy var telegramCache: TelegramCache = {
        let cache = TelegramCache()
        cache.musicAuthorizationEnded = { [weak self] id in try? self?.invalidateCachedMusic(id) }
        return cache
    }()
    /// Connections whose automatic icon has been asked for this launch.
    var iconFetches: Set<UUID> = []

    init(isolatedRoot: URL? = nil, dropboxSample: DropboxSample = DropboxSample(), oneDriveSample: OneDriveSample = OneDriveSample(),
         googleDriveSample: GoogleDriveSample = GoogleDriveSample(), isolatedPickedFolder: ((PickedFolder) -> URL?)? = nil) {
        self.isolatedPickedFolder = isolatedRoot == nil ? nil : isolatedPickedFolder
        self.googleDriveSample = googleDriveSample
        self.oneDriveSample = oneDriveSample
        self.dropboxSample = dropboxSample
        if let isolatedRoot {
            #if DEBUG
            isolatedPlaylistOwner = { Int64($0.user) }
            #endif
            self.localRoot = isolatedRoot.appendingPathComponent("Files", isDirectory: true)
            self.shareInbox = isolatedRoot.appendingPathComponent("ShareInbox", isDirectory: true)
            self.support = isolatedRoot.appendingPathComponent("Support", isDirectory: true)
            #if DEBUG || targetEnvironment(simulator)
            // Synthetic installations must never consult a real device session.
            musicOwners = MusicCacheOwners(parent: support, telegramOwner: { Int64($0.user) })
            #endif
            publishesSharedPlaces = false
            try? FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            load()
            return
        }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // On My iPhone lives in the App Group so Save to Wharf can save there.
        shareInbox = SharedContainer.inbox
        localRoot = SharedContainer.appLocalRoot(legacy: documents.appendingPathComponent("Wharf", isDirectory: true))
        support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Wharf", isDirectory: true)
        try? FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        observeTelegramRevocations()
        load()
        publishSharedPlaces()
        #if DEBUG
        HomeSamples.install(in: self)
        if ProcessInfo.processInfo.environment["WHARF_UI_FIXTURES"] == "1" {
            let testFolder = localRoot.appendingPathComponent("Verification files", isDirectory: true)
            if !FileManager.default.fileExists(atPath: testFolder.path) {
                try? FileManager.default.createDirectory(at: testFolder, withIntermediateDirectories: true)
                try? Data("Wharf local transfer verification.\n".utf8).write(to: testFolder.appendingPathComponent("Sample.txt"))
                try? Data("A second test document.\n".utf8).write(to: testFolder.appendingPathComponent("Other.txt"))
            }
            let root = localRoot
            Task.detached(priority: .utility) {
                await DebugMediaFixtures.make(in: testFolder)
                await DebugMediaFixtures.makeMediaFolders(in: root)
            }
            EditorFixtures.install(in: localRoot)
        }
        #endif
        monitor.pathUpdateHandler = { [weak self] path in
            let unsatisfied = path.status != .satisfied
            Task { @MainActor in self?.offline = unsatisfied }
        }
        monitor.start(queue: monitorQueue)
    }

    var deviceName: String {
        UIDevice.current.userInterfaceIdiom == .pad ? "On My iPad" : "On My iPhone"
    }

    var activeTransferCount: Int {
        visibleTransfers.filter(\.isActive).count + (offlineCacheJob?.active == true ? 1 : 0)
    }

    func title(for location: LocationRef) -> String {
        switch location {
        case .local: deviceName
        case .connection(let id): visibleConnections.first { $0.id == id }?.name ?? "Connection"
        case .folder(let id): pickedFolders.first { $0.id == id }?.name ?? "Folder"
        case .shareInbox: String(localized: "Save to Wharf")
        }
    }

    func load() {
        let savedConnections = read([Connection].self, name: "connections.json")
        // A protected connections file is not evidence of account removal.
        musicOwnerRestoreDeferred = publishesSharedPlaces && savedConnections == nil && !UIApplication.shared.isProtectedDataAvailable
        connections = savedConnections ?? []
        for connection in connections where connection.service == .email { EmailEngine.register(connection) }
        pickedFolders = read([PickedFolder].self, name: "folders.json") ?? []
        transferArchive = TransferArchive()
        savedTransfers = read("transfers.json") { try transferArchive.decode($0) }
        lyricReplacements.removeAll()
        transfers = savedTransfers ?? []
        for i in transfers.indices where transfers[i].isActive || transfers[i].stoppedMove {
            transfers[i].state = "failed"
            // Legacy receipts may claim success or cancellation alongside a
            // removal error. Keep the error, never infer what survived by name.
            if transfers[i].stoppedMove { continue }
            if transfers[i].action != "move", isTelegramSend(transfers[i]) {
                transfers[i].code = "send-unconfirmed"
                transfers[i].message = TelegramProblem(kind: .unconfirmed).message()
            } else {
                transfers[i].code = "interrupted"
                transfers[i].message = "Wharf closed before the result was confirmed. Check both locations before retrying."
            }
        }
        // Protect a pre-fix Move even if the user returns to the older beta
        // before the window starts polling. Other recovery still saves on poll.
        if savedTransfers?.contains(where: \.needsMoveRetryBarrier) == true { saveTransfers() }
    }

    func saveConnections() {
        try? persist(connections, name: "connections.json")
        publishSharedPlaces()
    }

    func saveFolders() {
        try? persist(pickedFolders, name: "folders.json")
        publishSharedPlaces()
    }

    /// Off while DEBUG samples fill the model, so they never reach the share sheet.
    var publishesSharedPlaces = true
    private lazy var restoredShareRevisions: [LocationRef: UUID]? = {
        guard let url = SharedContainer.url?.appendingPathComponent(SharedPlaces.fileName) else { return nil }
        do { return try JSONDecoder().decode(SharedPlaces.self, from: Data(contentsOf: url)).revisions ?? [:] }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [:] }
        catch { return nil }
    }()

    /// Refreshes what Save to Wharf may offer: saved places with secrets moved
    /// to the shared keychain group, and the Telegram chats listed so far.
    func publishSharedPlaces() {
        guard publishesSharedPlaces, let restoredShareRevisions,
              !unreadableFiles.contains("connections.json"), !unreadableFiles.contains("folders.json") else { return }
        var places = SharedPlaces()
        places.connections = shareConnections.map { connection in
            var needsApp = connection.service == .sftp && connection.hostKey.isEmpty
            if connection.service != .telegram {
                for account in KeychainStore.accounts(connection.id) where KeychainStore.get(account: account) != nil {
                    if !KeychainStore.share(account: account) { needsApp = true }
                }
            }
            return SharedPlaces.Entry(connection: connection, needsApp: needsApp)
        }
        places.folders = pickedFolders
        let locations = Set(places.connections.map { LocationRef.connection($0.connection.id) } + pickedFolders.map { LocationRef.folder($0.id) })
        let revisions = restoredShareRevisions.merging(placeRevisions) { _, current in current }
        places.revisions = revisions.filter { locations.contains($0.key) }
        places.telegram = telegramCache.shareDestinations
        places.save()
    }

    var shareConnections: [Connection] { connections.filter { $0.service.isWritableDestination } }

    /// Validate root metadata before publishing a persisted connection. No
    /// credential, alternate origin, or partial row is saved on failure.
    func connectDropboxSample(name: String) throws {
        let connection = DropboxSample.connection(name: name)
        guard DropboxSample.admits(connection), !connections.contains(where: { $0.id == connection.id }) else {
            throw DropboxSample.unavailable()
        }
        try Task.checkCancellation()
        _ = try dropboxSample.list(path: "")
        try Task.checkCancellation()
        try persistSampleChange(connections + [connection])
    }

    func connectOneDriveSample(name: String) throws {
        let connection = OneDriveSample.connection(name: name)
        guard OneDriveSample.admits(connection), !connections.contains(where: { $0.id == connection.id }) else {
            throw OneDriveSample.unavailable()
        }
        try Task.checkCancellation()
        _ = try oneDriveSample.children(path: "", nextLink: nil)
        try Task.checkCancellation()
        try persistSampleChange(connections + [connection])
    }

    func oneDriveChildren(location: LocationRef, path: String, nextLink: URL?) throws -> OneDriveSample.Children {
        guard sampleConnection(for: location)?.service == .oneDriveSample else { throw OneDriveSample.unavailable() }
        return try oneDriveSample.children(path: path, nextLink: nextLink)
    }

    func connectGoogleDriveSample(name: String) throws {
        let connection = GoogleDriveSample.connection(name: name)
        guard GoogleDriveSample.admits(connection), !connections.contains(where: { $0.id == connection.id }) else {
            throw GoogleDriveSample.unavailable()
        }
        _ = try googleDriveSample.page(in: connection, directory: "", token: nil)
        try Task.checkCancellation()
        try persistSampleChange(connections + [connection])
    }

    func googleDrivePage(location: LocationRef, directory: String, token: GoogleDriveSample.Token?) throws -> GoogleDriveSample.Page {
        guard let connection = sampleConnection(for: location), connection.service == .googleDriveSample else { throw GoogleDriveSample.unavailable() }
        return try googleDriveSample.page(in: connection, directory: directory, token: token)
    }

    func googleDriveFile(location: LocationRef, directory: String, path: String) -> GoogleDriveSample.Metadata? {
        guard let connection = sampleConnection(for: location), connection.service == .googleDriveSample else { return nil }
        return GoogleDriveSample.file(in: connection, directory: directory, path: path)
    }

    func readGoogleDriveFile(location: LocationRef, directory: String, path: String, pdf: Bool) throws -> Data {
        guard let connection = sampleConnection(for: location), connection.service == .googleDriveSample else { throw GoogleDriveSample.unavailable() }
        if pdf {
            return try googleDriveSample.export(in: connection, directory: directory, path: path, mimeType: GoogleDriveSample.pdfMIMEType)
        }
        return try googleDriveSample.media(in: connection, directory: directory, path: path)
    }

    private func persistSampleChange(_ updated: [Connection]) throws {
        try persist(updated, name: "connections.json")
        connections = updated
    }

    @discardableResult
    func remove(_ connection: Connection) -> Bool {
        if connection.service.isSampleFixture || isSampleFixture(.connection(connection.id)) {
            guard let saved = sampleConnection(for: .connection(connection.id)), saved == connection else { return false }
            do {
                try persistSampleChange(connections.filter { $0.id != connection.id })
                PlaceIconStore.remove(connection.id)
                return true
            } catch { return false }
        }
        // signOutTelegram already withdrew access before its first await.
        // Don't make a completed local logout depend on a second unlink.
        if let saved = connections.first(where: { $0.id == connection.id }),
           saved.service == .webdav || (saved.service == .telegram && !telegramCache.closing.contains(saved.id)) {
            do { try invalidateCachedMusic(connection.id) } catch { return false }
        }
        if connection.service == .email {
            // Leave the connection available for a retry if its saved sign-in
            // could not be removed. Do not report a partial removal as success.
            guard case .success = EmailCredentials.delete(connection.id) else { return false }
            EmailEngine.forget(connection.id)
        }
        if offlineFillConnectionID == connection.id { suspendOfflineFill() }
        KeychainStore.delete(account: KeychainStore.accessKeyAccount(connection.id))
        KeychainStore.delete(account: KeychainStore.passwordAccount(connection.id))
        KeychainStore.delete(account: KeychainStore.keyAccount(connection.id))
        KeychainStore.delete(account: KeychainStore.passphraseAccount(connection.id))
        PlaceIconStore.remove(connection.id)
        connections.removeAll { $0.id == connection.id }
        failedConnections.remove(connection.id)
        saveConnections()
        return true
    }

    /// A saved place UUID is reused when it is relinked. Commit the retry
    /// invalidation *before* changing the place, including for legacy history.
    /// The revision also covers starts awaiting their engine ID during the edit.
    private func invalidateRetries(at location: LocationRef) throws {
        // A future build may still understand these attempts. Don't silently
        // retarget one whose restriction we can't safely update.
        guard !unreadableFiles.contains("transfers.json"), !transferArchive.opaqueLocations.contains(location) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var updated = transfers
        for i in updated.indices where updated[i].source == location || updated[i].destination == location {
            if updated[i].retryRestriction == nil { updated[i].retryRestriction = .staleLocation }
        }
        if updated != transfers {
            try persistTransfers(updated)
            transfers = updated
        }
        placeRevisions[location] = UUID()
    }

    func upsert(_ proposed: Connection, password: String?, keyPEM: String?, passphrase: String?, accessKey: String? = nil) throws {
        guard !unreadableFiles.contains("connections.json") else { throw CocoaError(.fileReadCorruptFile) }
        guard !proposed.service.isSampleFixture, !isSampleFixture(.connection(proposed.id)) else {
            throw DropboxSample.unavailable()
        }
        var connection = proposed
        if offlineFillConnectionID == connection.id, password != nil || connections.first(where: { $0.id == connection.id }) != connection {
            suspendOfflineFill()
        }
        var previous = connections.first { $0.id == connection.id }
        previous?.name = connection.name // Renaming the place doesn't change its root.
        let changingCredentials = accessKey != nil || password != nil || keyPEM != nil || passphrase != nil
        if previous != connection || changingCredentials {
            if previous?.service == .webdav || previous?.service == .telegram || connection.service == .telegram {
                try invalidateCachedMusic(connection.id)
            }
            try invalidateRetries(at: .connection(connection.id))
        }
        if let accessKey { try KeychainStore.set(accessKey, account: KeychainStore.accessKeyAccount(connection.id)) }
        if connection.service == .email {
            guard EmailEngine.enabled, connection.address == "127.0.0.1" else { throw EmailEngine.failure("email_unavailable") }
            let previous = connections.first { $0.id == connection.id && $0.service == .email }
            if let password { try EmailCredentials.set(password, for: connection.id) }
            // Bind stored attachment references to the same account configuration.
            // Even an overlapping mailbox UID must never retarget on an edit.
            if password != nil || previous?.address != connection.address || previous?.port != connection.port || previous?.user != connection.user || previous?.fingerprint.isEmpty != false {
                connection.fingerprint = UUID().uuidString
            } else if let previous {
                connection.fingerprint = previous.fingerprint
            }
            EmailEngine.register(connection)
        } else if let password {
            try KeychainStore.set(password, account: KeychainStore.passwordAccount(connection.id))
        }
        if let keyPEM {
            try KeychainStore.set(keyPEM, account: KeychainStore.keyAccount(connection.id))
        }
        if let passphrase {
            try KeychainStore.set(passphrase, account: KeychainStore.passphraseAccount(connection.id))
        }
        let isNew = !connections.contains(where: { $0.id == connection.id })
        if !isNew {
            var choice = PlaceIconStore.load(connection.id)
            choice.site = nil
            choice.siteFetched = false
            PlaceIconStore.save(choice, id: connection.id)
            iconFetches.remove(connection.id)
        }
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = connection
        } else {
            connections.append(connection)
        }
        failedConnections.remove(connection.id)
        saveConnections()
        if isNew { savedConnectionID = connection.id }
    }

    @discardableResult
    func addFolder(url: URL, replacing id: UUID? = nil) throws -> PickedFolder {
        guard !unreadableFiles.contains("folders.json") else { throw CocoaError(.fileReadCorruptFile) }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let folder = PickedFolder(id: id ?? UUID(), name: url.lastPathComponent, bookmark: data)
        if id != nil { try invalidateRetries(at: .folder(folder.id)) }
        if let index = pickedFolders.firstIndex(where: { $0.id == folder.id }) {
            grantedFolders.removeValue(forKey: folder.id)?.stopAccessingSecurityScopedResource()
            pickedFolders[index] = folder
        } else { pickedFolders.append(folder) }
        saveFolders()
        return folder
    }

    func removeFolder(_ folder: PickedFolder) {
        grantedFolders.removeValue(forKey: folder.id)?.stopAccessingSecurityScopedResource()
        pickedFolders.removeAll { $0.id == folder.id }
        saveFolders()
    }

    func resolvedFolder(_ folder: PickedFolder) -> URL? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: folder.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale), !stale else {
            return nil
        }
        return url
    }

    func list(location: LocationRef, path: String) async throws -> [EngineItem] {
        if isDropboxSample(location) {
            guard dropboxConnection(for: location) != nil else { throw DropboxSample.unavailable() }
            try Task.checkCancellation()
            return try dropboxSample.list(path: path)
        }
        if sampleService(for: location) == .oneDriveSample {
            guard sampleConnection(for: location) != nil else { throw OneDriveSample.unavailable() }
            return try oneDriveSample.list(path: path)
        }
        if sampleService(for: location) == .googleDriveSample {
            var pager = GoogleDriveSample.Pager()
            while !pager.finished {
                try pager.advance { try googleDrivePage(location: location, directory: path, token: $0) }
            }
            return pager.items
        }
        if offline, case .connection = location {
            throw EngineFailure(code: "offline", message: "", data: nil)
        }
        let spec = try spec(for: location, directory: path)
        let login = telegramBrowseSession(location)
        let scope = musicScope(for: location)
        do {
            let response = try await EngineClient.call(EngineRequest(op: "list", spec: spec, path: ""))
            var items = response.data?.items ?? []
            if let scope {
                guard scope.isCurrent else { throw CancellationError() }
                // Carry the original authorization through menus, editor
                // confirmation and the queue. Never rebind in a callback.
                for index in items.indices { items[index].musicScope = scope }
            }
            if case .connection(let id) = location {
                failedConnections.remove(id)
                if path.isEmpty { fetchAutomaticIcon(for: id) }
            }
            return items
        } catch {
            if let login { retireTelegramDirectoryOnAuthFailure(error, session: login) }
            if case .connection(let id) = location, let failure = error as? EngineFailure, failure.code != "fingerprint" && failure.code != "fingerprint-changed" {
                failedConnections.insert(id)
            }
            throw error
        }
    }

    func mutate(op: String, location: LocationRef, path: String, newPath: String? = nil, isDir: Bool = false,
                renaming: FolderRenameApproval? = nil, expectedLocalDelete: DownloadFileIdentity? = nil) async throws {
        guard !isTelegram(location), !isSampleFixture(location) else { throw EngineFailure(code: "denied", message: "Read Only", data: nil) }
        let directory = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let folder = directory == "." ? "" : directory
        // A name alone cannot authorize Rename. Bind the checked row to the
        // actual dispatch path and reject retired provider or picked-folder grants.
        let changed = EngineFailure(code: "source-changed", message: "", data: nil)
        if op == "rename" {
            try Task.checkCancellation()
            guard let renaming, let newPath, NameRules.problem(for: newPath) == nil,
                  renaming.route.location == location, renaming.route.path.utf8.elementsEqual(folder.utf8),
                  renaming.revision == placeRevisions[location], renaming.item.isDir == isDir,
                  renaming.item.name.utf8.elementsEqual(name.utf8), allowsFolderRoute(location),
                  acceptsMusicScope(renaming.item.musicScope, at: location) else { throw changed }
        }
        let spec = try spec(for: location, directory: folder)
        if op == "delete", spec.kind == "local" {
            try Task.checkCancellation()
            guard let expectedLocalDelete, expectedLocalDelete.inode != 0,
                  (isDir ? expectedLocalDelete.directoryStamp?.isEmpty == false : expectedLocalDelete.directoryStamp == nil) else {
                throw EngineFailure(code: "changed", message: "", data: nil)
            }
        }
        // Only a successful mutation of this exact app-owned track can affect
        // its saved lyrics. Keep remote, linked and folder operations separate.
        var lyricChange: SyncedLyricsStore.LocalChange?
        if location == .local, !isDir, op == "delete" || (op == "rename" && newPath != nil) {
            lyricChange = LyricSyncSource.prepareChange(location: location, path: path, root: localRoot, spec: spec,
                renamedTo: op == "rename" ? newPath : nil, in: LyricsCoordinator.shelf)
        }
        if op == "rename", let renaming {
            try Task.checkCancellation()
            let local = spec.kind == "local" ? URL(fileURLWithPath: spec.root, isDirectory: true) : nil
            guard renaming.snapshot.isCurrent(renaming.item, directory: local) else { throw changed }
        }
        do {
            _ = try await EngineClient.call(EngineRequest(op: op, spec: spec, path: name, newPath: newPath, isDir: isDir,
                                                        expectedLocalDelete: expectedLocalDelete))
            if let lyricChange { await LyricsCoordinator.shelf.finishLocalChange(lyricChange) }
            noteWrite(location, path: folder, refused: false)
            if location == .local, op == "delete" || op == "rename" { refreshMediaHistoryIfLoaded() }
        } catch {
            if FileText.isRefused(error) { noteWrite(location, path: folder, refused: true) }
            throw error
        }
    }

    /// Records whether a folder accepted or refused a write.
    func noteWrite(_ location: LocationRef, path: String, refused: Bool) {
        let key = FolderViewStore.folderKey(location, path: path)
        if refused { refusedFolders.insert(key) } else { refusedFolders.remove(key) }
    }

    /// Known unwritable: a write there was refused this session. Unknown
    /// otherwise; the picker keeps its primary enabled then.
    func isKnownUnwritable(_ location: LocationRef, path: String) -> Bool {
        refusedFolders.contains(FolderViewStore.folderKey(location, path: path))
    }

    func trust(_ connectionID: UUID, hostKey: String, fingerprint: String) {
        guard let index = connections.firstIndex(where: { $0.id == connectionID }),
              !connections[index].service.isSampleFixture else { return }
        connections[index].hostKey = hostKey
        connections[index].fingerprint = fingerprint
        saveConnections()
    }

    /// Uses only known permissions and listing metadata. The copy engine remains
    /// authoritative about existence, readability and Telegram item protection.
    func canDownload(source: LocationRef, isDirectory: Bool = false, sourcePath: String? = nil, isProtected: Bool = false) -> Bool {
        guard !isDirectory, !isProtected else { return false }
        return (try? validateDownloadSource(source, path: sourcePath)) != nil
    }

    func validateDownloadSource(_ source: LocationRef, path: String?) throws {
        guard case .connection(let id) = source, let connection = connections.first(where: { $0.id == id }) else {
            throw EngineFailure(code: "notfound", message: String(localized: "That connection is no longer available."), data: nil)
        }
        if connection.service == .dropboxSample {
            guard DropboxSample.admits(connection), path.map(dropboxSample.containsFile(path:)) ?? true else {
                throw DropboxSample.unavailable()
            }
            return
        }
        if connection.service == .oneDriveSample {
            guard OneDriveSample.admits(connection), path.map(OneDriveSample.canPreview(path:)) ?? true else {
                throw OneDriveSample.unavailable()
            }
            return
        }
        if connection.service == .googleDriveSample {
            // Only the scoped overload below can validate a selected Drive file.
            guard GoogleDriveSample.admits(connection), path == nil else { throw GoogleDriveSample.unavailable() }
            return
        }
        // Email uses an opaque handle and an asynchronous staging step; keep it on Copy.
        guard connection.service != .email else {
            throw EngineFailure(code: "denied", message: "Read Only", data: nil)
        }
        if let path, !DownloadDestination.isRelativePath(path) {
            throw EngineFailure(code: "notfound", message: String(localized: "Open this file from its folder again."), data: nil)
        }
        guard connection.service == .telegram else { return }
        guard !telegramCache.closing.contains(id) else {
            throw EngineFailure(code: "auth", message: String(localized: "Sign in to Telegram, then try again."), data: nil)
        }
        guard let path, let route = try? TelegramRoute.decode(path), !route.topics, let media = route.media else {
            throw EngineFailure(code: "notfound", message: String(localized: "Open this file from the Telegram listing again."), data: nil)
        }
        let chatPath = try TelegramRoute.folder(media.folder).component()
        if telegramCachedChat(source, path: chatPath)?.isProtected == true {
            throw EngineFailure(code: "protected", message: "", data: nil)
        }
    }

    func validateDownloadFile(source: LocationRef, directory: String, name: String, sourcePath: String?, googleDrivePDF: Bool = false) throws {
        guard DownloadDestination.isComponent(name) else {
            throw EngineFailure(code: "notfound", message: String(localized: "Open this file from its folder again."), data: nil)
        }
        if sampleService(for: source) == .googleDriveSample || googleDrivePDF {
            guard let sourcePath, let file = googleDriveFile(location: source, directory: directory, path: sourcePath),
                  file.name == name, file.kind == (googleDrivePDF ? .document : .media) else { throw GoogleDriveSample.unavailable() }
            return
        }
        if isDropboxSample(source) {
            let exact = directory.isEmpty ? name : directory + "/" + name
            guard sourcePath == nil || sourcePath == exact else { throw DropboxSample.unavailable() }
            try validateDownloadSource(source, path: exact)
            return
        }
        if sampleService(for: source) == .oneDriveSample {
            guard let sourcePath, OneDriveSample.containsFile(path: sourcePath, in: directory, name: name) else {
                throw OneDriveSample.unavailable()
            }
            try validateDownloadSource(source, path: sourcePath)
            return
        }
        let fallbackPath: String? = isTelegram(source) ? nil : joined(directory, name)
        try validateDownloadSource(source, path: sourcePath ?? fallbackPath)
    }

    func localTransferFolder(_ location: LocationRef, directory: String) -> URL? {
        switch location {
        case .local: return DownloadDestination.directoryURL(root: localRoot, path: directory)
        case .folder:
            guard let root = try? spec(for: location, directory: "").root else { return nil }
            return DownloadDestination.directoryURL(root: URL(fileURLWithPath: root, isDirectory: true), path: directory)
        default: return nil
        }
    }

    func nameRules(for location: LocationRef, directory: String) -> TransferNameRules {
        if let folder = localTransferFolder(location, directory: directory) {
            let properties = try? folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            return TransferNameRules(caseSensitive: properties?.volumeSupportsCaseSensitiveNames == true)
        }
        if case .connection(let id) = location, connections.contains(where: { $0.id == id && $0.service == .smb }) {
            return TransferNameRules(caseSensitive: false)
        }
        return TransferNameRules(caseSensitive: true)
    }

    /// Include both admitted jobs and requests awaiting the engine's reply.
    func reservedNames(at location: LocationRef, directory: String, rules: TransferNameRules) -> Set<String> {
        let directoryKey = rules.key(directory)
        var names = Set<String>()
        for target in startingTargets where target.location == location && rules.key(target.directory) == directoryKey {
            names.insert(rules.key(target.name))
        }
        for job in transfers where job.destination == location && ["waiting", "copying", "moving"].contains(job.state)
            && rules.key(job.destinationDirectory) == directoryKey {
            names.insert(rules.key(job.destinationName))
        }
        return names
    }

    private func isReserved(_ target: TransferTarget) -> Bool {
        let rules = nameRules(for: target.location, directory: target.directory)
        return reservedNames(at: target.location, directory: target.directory, rules: rules).contains(rules.key(target.name))
    }

    private func localSourceVersion(_ location: LocationRef, path: String) -> LocalTransferVersion? {
        switch location {
        case .connection: return nil
        case .shareInbox:
            guard let shareInbox, DownloadDestination.isRelativePath(path),
                  let folder = DownloadDestination.directoryURL(root: shareInbox, path: (path as NSString).deletingLastPathComponent) else { return nil }
            return DownloadDestination.replacementFile(named: (path as NSString).lastPathComponent, in: folder)
        case .local, .folder:
            guard DownloadDestination.isRelativePath(path),
                  let directory = localTransferFolder(location, directory: (path as NSString).deletingLastPathComponent) else { return nil }
            return DownloadDestination.version(at: directory.appending(path: (path as NSString).lastPathComponent, directoryHint: .notDirectory))
        }
    }

    /// Remote targets lack a conditional version check. Telegram and Email
    /// stage the source asynchronously before Go even sees the destination.
    private func supportsReplacement(from source: LocationRef, to destination: LocationRef) -> Bool {
        switch destination {
        case .connection, .shareInbox: return false
        case .local, .folder:
            return source != .shareInbox && !isTelegram(source) && !isEmail(source) && !isSampleFixture(source)
        }
    }

    func replacement(for target: TransferTarget, from source: LocationRef = .local) -> TransferReplacement? {
        guard supportsReplacement(from: source, to: target.location), !isReserved(target) else { return nil }
        return replacementSnapshot(for: target)
    }

    private func replacementSnapshot(for target: TransferTarget) -> TransferReplacement? {
        guard let folder = localTransferFolder(target.location, directory: target.directory),
              let file = DownloadDestination.replacementFile(named: target.name, in: folder) else { return nil }
        return TransferReplacement(target: target, localFile: file)
    }

    func canReplaceDownloadFile(named name: String, directory: String) -> Bool {
        replacement(for: TransferTarget(location: .local, directory: directory, name: name)) != nil
    }

    func destinationFolderDigest(_ location: LocationRef) -> Data? {
        guard case .folder(let id) = location, let folder = pickedFolders.first(where: { $0.id == id }),
              !folder.bookmark.isEmpty else { return nil }
        return Data(SHA256.hash(data: folder.bookmark))
    }

    /// Use only while browsing or acting on this destination. History rows
    /// and status polling must not open Files locations to discover evidence.
    func pickedDirectoryBinding(_ location: LocationRef, directory: String) -> PickedDirectoryBinding? {
        // Only the fixed device root is independent of a selected directory.
        guard location != .local || !directory.isEmpty, let scope = pickedDirectoryScope(location) else { return nil }
        return PickedDirectoryBinding.capture(root: scope.root, directory: directory, grant: scope.grant)
    }

    private func pickedDirectoryScope(_ location: LocationRef) -> (root: URL, grant: Data)? {
        if location == .local {
            let device = ShareDestination.top(.local, placeName: deviceName, kind: .device)
            guard let grant = device.directoryGrant else { return nil }
            return (localRoot, grant)
        }
        guard case .folder(let id) = location, let folder = pickedFolders.first(where: { $0.id == id }),
              let root = try? spec(for: location, directory: "").root else { return nil }
        let url = URL(fileURLWithPath: root, isDirectory: true)
        guard !publishesSharedPlaces || restoredShareRevisions != nil else { return nil }
        let revision = placeRevisions[location] ?? (publishesSharedPlaces ? restoredShareRevisions?[location] : nil)
        let places = SharedPlaces(revisions: revision.map { [location: $0] })
        guard let grant = places.destination(for: folder).rootBinding else { return nil }
        return (url, grant)
    }

    private static let moveUnavailable = EngineFailure(code: "move-unavailable", message: TransferText.moveUnavailable.detail, data: nil)

    func startTransfer(action: String, name: String, source: LocationRef, sourceDirectory: String,
                       destination: LocationRef, destinationDirectory: String, replace: Bool,
                       destinationName: String? = nil, sourcePath: String? = nil, destinationChat: String? = nil,
                       intent: TransferIntent? = nil, googleDrivePDF: Bool = false, retrying prior: TransferJob? = nil,
                       approval: TransferReplacement? = nil, expectedMoveSource: DownloadFileIdentity? = nil,
                       expectedTelegramAccountID: Int64? = nil,
                       telegramDownloadSession: TelegramBrowseSession? = nil, telegramMusic: TelegramMusicDownload.Source? = nil,
                       pickedDirectory: PickedDirectoryBinding? = nil, expectedCopySource: LocalTransferVersion? = nil) async throws {
        try Task.checkCancellation()
        if expectedCopySource != nil, action != "copy" || !source.usesLocalTransferEngine {
            throw EngineFailure(code: "changed", message: "", data: nil)
        }
        if let prior {
            guard canStartRetry(prior), prior.source == source, let sourcePath,
                  prior.sourcePath.utf8.elementsEqual(sourcePath.utf8), prior.name.utf8.elementsEqual(name.utf8),
                  prior.intent == intent, prior.action == action, startingRetries.insert(prior.attempt).inserted else {
                throw EngineFailure(code: "notfound", message: String(localized: "Open this file from its folder again."), data: nil)
            }
        }
        var restoreRetry = false
        defer {
            if let prior {
                startingRetries.remove(prior.attempt)
                if restoreRetry { saveTransfers() }
            }
        }
        let sourceRevision = placeRevisions[source], destinationRevision = placeRevisions[destination]
        let sourceLabel = telegramMusic == nil ? title(for: source) : String(localized: "Telegram")
        let folderDigest = destinationFolderDigest(destination)
        let destinationLabel = title(for: destination)
        let sending = isTelegram(destination)
        let sendSession = telegramBrowseSession(destination)
        if sending || expectedTelegramAccountID != nil || destinationChat != nil || source == .shareInbox {
            guard sending, let expectedTelegramAccountID, sendSession?.ownerID == expectedTelegramAccountID else {
                throw TelegramEngineAdapter.failure(TelegramUploadFailure.accountNotVerified)
            }
        }
        let emailSource = isEmail(source)
        let sampleSource = isSampleFixture(source)
        guard !googleDrivePDF || intent == .download, !isSampleFixture(destination), !sampleSource || (intent == .download && action == "copy" && destination == .local && !replace),
              !isEmail(destination), !emailSource || (action == "copy" && sourcePath?.isEmpty == false && !isTelegram(destination)),
              !(action == "move" && (isTelegram(source) || isTelegram(destination))), !(replace && isTelegram(destination)) else {
            throw EngineFailure(code: "denied", message: "Read Only", data: nil)
        }
        // Reject before reserving a name, resolving either endpoint or preparing
        // a replacement. A retry may have chosen a different destination.
        if action == "move", !source.canVerifyMove(to: destination) { throw Self.moveUnavailable }
        if sending && telegramCanSendMedia(destination, path: destinationDirectory) == false {
            throw EngineFailure(code: "denied", message: String(localized: "You can’t send files to this chat."), data: nil)
        }
        if source == .shareInbox && !sending {
            throw EngineFailure(code: "notfound", message: String(localized: "That connection is no longer available."), data: nil)
        }
        if isTelegram(source) {
            // Telegram display names are not identities, even if a current
            // listing happens to contain only one item with that name.
            guard let sourcePath, let route = try? TelegramRoute.decode(sourcePath), !route.topics, route.media != nil else {
                throw EngineFailure(code: "notfound", message: String(localized: "Open this file from the Telegram listing again."), data: nil)
            }
        }
        if (isTelegram(source) && intent == .download) || telegramDownloadSession != nil || telegramMusic != nil {
            guard let login = telegramDownloadSession, login.ownerID != nil, login == telegramBrowseSession(source),
                  intent == .download, !replace else { throw TelegramEngineAdapter.failure(TelegramError.notSignedIn) }
            if let song = telegramMusic {
                guard song.binding.session == login, sourceDirectory == song.binding.directory,
                      sourcePath == joined(sourceDirectory, song.binding.handle) else {
                    throw TelegramEngineAdapter.failure(TelegramError.mediaUnavailable)
                }
                do { try song.check() } catch { throw TelegramEngineAdapter.failure(error) }
            }
        }
        let actualName = destinationName ?? (googleDrivePDF ? GoogleDriveSample.pdfName(name) : name)
        let target = TransferTarget(location: destination, directory: destinationDirectory, name: actualName)
        let changed = EngineFailure(code: "exists", message: String(localized: "The destination changed. Check this folder and try again."), data: nil)
        if replace && !supportsReplacement(from: source, to: destination) { throw changed }
        if !sending {
            guard !isReserved(target) else { throw changed }
            startingTargets.insert(target)
        }
        defer { if !sending { startingTargets.remove(target) } }
        let downloadDestination: EngineSpec?
        if intent == .download {
            try validateDownloadFile(source: source, directory: sourceDirectory, name: name, sourcePath: sourcePath, googleDrivePDF: googleDrivePDF)
            guard !googleDrivePDF || GoogleDriveSample.pdfName(actualName) == actualName,
                  action == "copy", destination == .local, DownloadDestination.isComponent(actualName),
                  let localFolder = DownloadDestination.directoryURL(root: localRoot, path: destinationDirectory) else {
                throw EngineFailure(code: "notfound", message: String(localized: "Choose a folder on this device and try again."), data: nil)
            }
            let file = localFolder.appending(path: actualName, directoryHint: .notDirectory)
            if !replace && DownloadDestination.entryExists(file) { throw changed }
            downloadDestination = EngineSpec(kind: "local", root: localFolder.path)
        } else {
            downloadDestination = nil
        }
        let id: String
        let sampleBytes: Int64?
        let installedSample: DownloadFileIdentity?
        let originalPath = sourcePath ?? joined(sourceDirectory, name)
        var sourceVersion: LocalTransferVersion?
        var lyricChange: SyncedLyricsStore.LocalChange?
        if sampleSource, let downloadDestination {
            // No suspension from final validation through local commit and
            // history publication. Removal cannot interleave or resurrect a job.
            try Task.checkCancellation()
            let folder = URL(fileURLWithPath: downloadDestination.root, isDirectory: true)
            let bytes: Data
            if sampleService(for: source) == .googleDriveSample {
                guard let sourcePath else { throw GoogleDriveSample.unavailable() }
                bytes = try readGoogleDriveFile(location: source, directory: sourceDirectory, path: sourcePath, pdf: googleDrivePDF)
                try Task.checkCancellation()
                installedSample = try DownloadDestination.installGoogleDriveSample(bytes, in: folder, name: actualName)
                id = (googleDrivePDF ? GoogleDriveSample.exportPrefix : GoogleDriveSample.downloadPrefix) + UUID().uuidString
            } else if sampleService(for: source) == .oneDriveSample {
                guard let sourcePath else { throw OneDriveSample.unavailable() }
                bytes = try oneDriveSample.content(path: sourcePath)
                try Task.checkCancellation()
                installedSample = try DownloadDestination.installOneDriveSample(bytes, in: folder, name: actualName)
                id = OneDriveSample.downloadPrefix + UUID().uuidString
            } else {
                let filePath = sourceDirectory.isEmpty ? name : sourceDirectory + "/" + name
                bytes = try dropboxSample.content(path: filePath)
                try Task.checkCancellation()
                installedSample = try DownloadDestination.installDropboxSample(bytes, in: folder, name: actualName)
                id = DropboxSample.downloadPrefix + UUID().uuidString
            }
            sampleBytes = Int64(bytes.count)
        } else {
            let actualDirectory = emailSource ? "" : (sourcePath.map { ($0 as NSString).deletingLastPathComponent } ?? sourceDirectory)
            let src = try spec(for: source, directory: actualDirectory == "." ? "" : actualDirectory)
            var destinationSpec = try downloadDestination ?? spec(for: destination, directory: destinationDirectory)
            if replace {
                // All conflict sheets have now closed. Never let an earlier
                // decision authorize a different file at this path.
                guard let approval, approval == replacementSnapshot(for: target) else { throw changed }
            }
            // The source can change while the destination picker is open.
            // Compare again after resolving both places, before dispatch.
            sourceVersion = localSourceVersion(source, path: originalPath)
            if action == "move" {
                guard src.kind == "local", destinationSpec.kind == "local", !src.root.isEmpty, !destinationSpec.root.isEmpty,
                      originalPath.utf8.elementsEqual(joined(sourceDirectory, name).utf8),
                      let identity = sourceVersion?.identity, identity.inode != 0,
                      expectedMoveSource == nil || expectedMoveSource == identity else {
                    throw Self.moveUnavailable
                }
            }
            if let prior, !prior.matchesRetrySource(sourceVersion) {
                throw EngineFailure(code: "notfound", message: String(localized: "Choose the file again from its original location."), data: nil)
            }
            // An inbox handoff must bring its pre-lookup proof. A local Copy
            // retry uses its saved proof, never a new occupant of the path.
            let approvedCopy = expectedCopySource ?? (action == "copy" ? prior?.sourceVersion : nil)
            if source == .shareInbox || approvedCopy != nil {
                guard action == "copy", src.kind == "local", !src.root.isEmpty,
                      originalPath.utf8.elementsEqual(joined(sourceDirectory, name).utf8),
                      let approvedCopy, approvedCopy.identity.inode != 0, sourceVersion == approvedCopy else {
                    throw EngineFailure(code: source == .shareInbox ? "send-preparation-failed" : "changed", message: "", data: nil)
                }
                sourceVersion = approvedCopy
            }
            try Task.checkCancellation()
            let musicDownload = try telegramMusic.map {
                try TelegramMusicDownload(source: $0, root: localRoot, path: destinationDirectory, name: actualName)
            }
            if case .folder = destination {
                guard pickedDirectory != nil, folderDigest != nil else { throw changed }
            }
            if let pickedDirectory {
                guard destination != .local || !destinationDirectory.isEmpty,
                      let scope = pickedDirectoryScope(destination) else { throw changed }
                // Downloads use directoryURL's resolved device root. Keep the
                // original selection through the final engine queue hop.
                let root = intent == .download ? scope.root.resolvingSymlinksInPath() : scope.root
                let proof = PickedDirectoryProof(root: root, directory: destinationDirectory, grant: scope.grant,
                                                 selected: pickedDirectory, failure: changed)
                try proof.verify(destinationSpec)
                destinationSpec.pickedDestination = proof
                if case .folder(let id) = destination, publishesSharedPlaces {
                    destinationSpec.pickedDestination?.publishedFolder = (id, { SharedPlaces.load() })
                }
            }
            let request = EngineRequest(
                op: "transferStart",
                path: emailSource ? name : nil,
                action: action,
                src: src,
                dst: destinationSpec,
                srcPath: emailSource ? sourcePath : (sourcePath.map { ($0 as NSString).lastPathComponent } ?? name),
                dstPath: actualName,
                replace: replace,
                expectedTelegramAccountID: expectedTelegramAccountID,
                telegramBrowseSession: telegramDownloadSession,
                telegramMusicDownload: musicDownload,
                expectedMoveFile: action == "move" ? sourceVersion : nil,
                expectedReplacementFile: replace ? approval?.localFile : nil,
                expectedCopyFile: approvedCopy
            )
            // Count even starts suspended without an engine ID against the cap.
            if replace, destination == .local, let approval, lyricReplacements.count + startingTargets.count <= 8 {
                lyricChange = LyricSyncSource.prepareReplacement(request, target: target, approval: approval,
                                                                 root: localRoot, in: LyricsCoordinator.shelf)
            }
            // A queued Move can be accepted before this actor receives its ID.
            // Fence the old attempt on disk too, until acceptance or refusal.
            if action == "move", prior != nil {
                try persistTransfers(transfers)
                restoreRetry = true
            }
            try Task.checkCancellation()
            let response = try await transferStart(request)
            if action == "move", response.code == "move-unavailable" { throw Self.moveUnavailable }
            guard response.ok, response.code?.isEmpty != false, response.error?.isEmpty != false,
                  let accepted = response.data, accepted.state != "failed", accepted.code?.isEmpty != false, accepted.error?.isEmpty != false,
                  let startedID = accepted.id, !startedID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw EngineFailure(code: response.code ?? response.data?.code ?? "other", message: "", data: nil)
            }
            restoreRetry = false
            id = startedID
            sampleBytes = nil
            installedSample = nil
        }
        var job = TransferJob(
            id: id,
            action: action,
            name: name,
            source: source,
            // A music route contains a peer access hash. Its live lease and
            // exact route die with the attempt; history only needs the target.
            sourcePath: telegramMusic == nil ? originalPath : "",
            sourceLabel: sourceLabel,
            destination: destination,
            destinationDirectory: destinationDirectory,
            destinationName: actualName,
            destinationLabel: destinationLabel,
            state: sampleBytes == nil ? "waiting" : "completed",
            bytes: sampleBytes ?? 0,
            total: sampleBytes,
            message: "",
            code: "",
            sourcePresent: nil,
            destinationExists: nil,
            newNames: [],
            replace: replace,
            destinationChat: destinationChat,
            intent: intent,
            sourceVersion: sourceVersion,
            destinationFolderDigest: folderDigest,
            pickedDirectory: folderDigest == nil ? nil : pickedDirectory
        )
        if sampleBytes != nil {
            let localPath = [job.destinationLabel, destinationDirectory, actualName].filter { !$0.isEmpty }.joined(separator: " / ")
            guard let installedSample, DownloadDestination.confirmedFileIdentity(job, root: localRoot) == installedSample else {
                // Link succeeded, so do not treat this as a safe-to-retry start failure.
                throw DropboxSampleDownloadIssue.unconfirmed(localPath)
            }
            job.savedFileIdentity = installedSample
            let updated = [job] + transfers
            do {
                try persistTransfers(updated)
            } catch {
                // The file is already committed. Do not roll back or publish a normal success row.
                throw DropboxSampleDownloadIssue.historyUnavailable(localPath)
            }
            transfers = updated
            return
        }
        if let login = telegramDownloadSession, telegramMusic == nil {
            job.telegramDownloadOwner = Self.downloadOwner(login)
        }
        if telegramMusic != nil {
            job.retryRestriction = .staleLocation
        } else if sending {
            sendSessions[id] = sendSession
            job.retryRestriction = .send
        } else if sourceRevision != placeRevisions[source] || destinationRevision != placeRevisions[destination] {
            job.retryRestriction = .staleLocation
        }
        // Only a successful admission consumes this Retry. A failed start
        // leaves the original available for a fresh conflict decision.
        if let prior, let index = transfers.firstIndex(where: { $0.attempt == prior.attempt }), transfers[index].retryRestriction == nil {
            transfers[index].retryRestriction = .superseded
        }
        if let lyricChange, !Task.isCancelled, job.retryRestriction == nil, !id.isEmpty,
           !isSampleHistory(job), !transfers.contains(where: { $0.id == id }) {
            lyricReplacements[id] = (job.started, target, action, lyricChange)
        }
        transfers.insert(job, at: 0)
        saveTransfers()
    }

    func refreshTransfers() async {
        // A removed row or a stuck engine must not keep a file pinned indefinitely.
        if !lyricReplacements.isEmpty {
            let cutoff = Date().addingTimeInterval(-15 * 60)
            lyricReplacements = lyricReplacements.filter { id, receipt in
                receipt.started > cutoff && transfers.contains { $0.id == id && $0.started == receipt.started && $0.retryRestriction == nil }
            }
        }
        var completedReplacements: [(job: TransferJob, size: Int64)] = []
        for id in transfers.map(\.id) {
            guard let beforeIndex = transfers.firstIndex(where: { $0.id == id }),
                  !isSampleHistory(transfers[beforeIndex]) else { continue }
            let polled = transfers[beforeIndex]
            guard polled.isActive else { continue }
            let confirmingCancel = transferCancellations[polled.attempt] == .awaitingStatus
            let status = await transferStatus(id)
            // Another poll (notably Cancel's) may have already settled the job.
            guard let index = transfers.firstIndex(where: { $0.attempt == polled.attempt }),
                  transfers[index].state == polled.state else { continue }
            guard let data = status, data.id == nil || data.id == id, let state = data.state else {
                lyricReplacements[id] = nil
                if confirmingCancel, transferCancellations[polled.attempt] == .awaitingStatus {
                    transferCancellations[polled.attempt] = .failed
                }
                continue
            }
            // Build the updated job, then publish it once (not field by field).
            let before = transfers[index]
            var job = before
            let previous = job.bytes
            let previousDate = job.sampleDate
            job.state = state
            job.bytes = data.bytes ?? job.bytes
            job.total = (data.hasTotal == true) ? data.total : nil
            job.message = data.error ?? ""
            job.code = data.code ?? ""
            if job.stoppedMove { job.state = "failed" }
            if job.code == "send-account-unverified" {
                job.destinationChat = nil
                job.destinationLabel = String(localized: "Telegram")
                sendSessions[id] = nil
            }
            if job.intent == .download, job.state == "completed" {
                if let identity = DownloadDestination.confirmedFileIdentity(job, root: localRoot),
                   data.telegramDownloadIdentity.map({ $0 == identity }) ?? !job.sourcePath.isEmpty {
                    job.savedFileIdentity = identity
                } else {
                    job.state = "failed"
                    job.code = "download-unconfirmed"
                    job.message = String(localized: "Wharf couldn’t confirm the local copy. Check the destination before retrying.")
                }
            }
            if job.state == "completed", job.destination == .local || (job.source == .local && job.action == "move") {
                refreshMediaHistoryIfLoaded()
            }
            if isTelegramSend(job), job.state == "completed" {
                forgetTelegramFiles(job.destination, path: job.destinationDirectory)
            }
            if !isTelegramSend(job) {
                if job.state == "completed" { noteWrite(job.destination, path: job.destinationDirectory, refused: false) }
                else if job.code == (job.intent == .download ? "destination-denied" : "denied") {
                    noteWrite(job.destination, path: job.destinationDirectory, refused: true)
                }
            }
            job.sourcePresent = job.moveNotConfirmed ? nil : data.sourcePresent
            job.destinationExists = data.destinationExists
            job.newNames = data.newNames ?? []
            job.resumes = data.resumes ?? false
            job.backgroundCompletion = data.backgroundCompletion ?? false
            let now = Date()
            let elapsed = now.timeIntervalSince(previousDate)
            if elapsed >= 1, job.bytes >= previous {
                let speed = Double(job.bytes - previous) / elapsed
                job.speed = speed
                if let total = job.total, speed > 1 {
                    job.eta = Double(total - job.bytes) / speed
                } else {
                    job.eta = nil
                }
                job.sampleBytes = job.bytes
                job.sampleDate = now
            }
            if job != before { transfers[index] = job }
            if !job.canCancel, transferCancellations[job.attempt] != nil {
                transferCancellations[job.attempt] = nil
            }
            if let receipt = lyricReplacements[id] {
                guard !Task.isCancelled, data.id == id, job.started == receipt.started,
                      job.replace, job.destination == .local, job.action == receipt.action, job.retryRestriction == nil,
                      job.destinationDirectory.utf8.elementsEqual(receipt.target.directory.utf8),
                      job.destinationName.utf8.elementsEqual(receipt.target.name.utf8),
                      job.code.isEmpty, job.message.isEmpty else {
                    lyricReplacements[id] = nil
                    continue
                }
                if ["waiting", "copying", "moving"].contains(data.state ?? "") { continue }
                guard job.state == "completed", job.destinationExists == true, !job.newNames.contains(job.destinationName),
                      let size = data.destinationBytes, size >= 0, data.hasTotal != true || job.total == size else {
                    lyricReplacements[id] = nil
                    continue
                }
                completedReplacements.append((job, size))
            }
        }
        // Written as before, but only when the history differs from the file:
        // every state change (and progress) is saved, so load() still finds
        // any job that was running when Wharf closed.
        if transfersNeedSaving { saveTransfers() }
        // Publish and persist the whole poll before suspending for shelf I/O.
        for (job, size) in completedReplacements {
            guard let receipt = lyricReplacements[job.id], receipt.started == job.started else { continue }
            defer { lyricReplacements[job.id] = nil }
            guard transfers.contains(job) else { continue }
            await LyricsCoordinator.shelf.finishLocalChange(receipt.change, replacementSize: size)
        }
    }

    /// The history differs from transfers.json beyond the speed sample.
    var transfersNeedSaving: Bool {
        guard let savedTransfers, savedTransfers.count == transfers.count else { return true }
        return zip(savedTransfers, transfers).contains { !$0.sameRecord(as: $1) }
    }

    /// A job the poll asks the engine about.
    var hasPolledTransfers: Bool {
        transfers.contains { ["waiting", "copying", "moving"].contains($0.state) && !isSampleHistory($0) }
    }

    var isPollingTransfers: Bool { transferPoll != nil }

    /// Called by the app's window. Polls at once (which also saves what
    /// launch recovery in load() changed), then every 400 ms while a job runs.
    /// The poll stops when nothing runs, and any change to the history that
    /// adds or restarts a job (start, retry, Save to Wharf hand-off, Telegram
    /// send) starts it again.
    func startTransferPolling() {
        transferPollingEnabled = true
        pollTransfers(waitFirst: false)
    }

    func stopTransferPolling() {
        lyricReplacements.removeAll()
        transferPollingEnabled = false
        transferPoll?.cancel()
        transferPoll = nil
    }

    private func pollTransfersIfNeeded() {
        guard transferPollingEnabled, transferPoll == nil, hasPolledTransfers || transfersNeedSaving else { return }
        pollTransfers(waitFirst: true)
    }

    private func pollTransfers(waitFirst: Bool) {
        guard transferPollingEnabled, transferPoll == nil else { return }
        transferPoll = Task { [weak self] in
            var wait = waitFirst
            while !Task.isCancelled {
                if wait {
                    guard let interval = self?.transferPollInterval else { return }
                    try? await Task.sleep(for: interval)
                    if Task.isCancelled { return }
                }
                wait = true
                guard let self else { return }
                await self.refreshTransfers()
                if Task.isCancelled { return }
                if !self.hasPolledTransfers {
                    self.transferPoll = nil
                    return
                }
            }
        }
    }

    func cancel(_ job: TransferJob) async {
        let attempt = job.attempt
        guard !isSampleHistory(job), transfers.contains(where: { $0.attempt == attempt && $0.canCancel }),
              transferCancellations[attempt] == nil || transferCancellations[attempt] == .failed else { return }
        transferCancellations[attempt] = .requesting
        lyricReplacements[job.id] = nil
        let reply = try? await transferCancel(job.id)
        // The poll may have confirmed completion while Cancel was in flight.
        guard transferCancellations[attempt] == .requesting else { return }
        guard transfers.contains(where: { $0.attempt == attempt && $0.canCancel }) else {
            transferCancellations[attempt] = nil
            return
        }
        if let reply, reply.ok, reply.data?.id == job.id {
            transferCancellations[attempt] = .awaitingStatus
        }
        await refreshTransfers()
        // A rejected request is recoverable only if the job still needs cancellation.
        if transferCancellations[attempt] == .requesting { transferCancellations[attempt] = .failed }
    }

    /// A saved peer route does not authorize showing or opening the same
    /// peer in an unverified or replacement session at the same connection.
    func currentSendDestination(_ job: TransferJob) -> Bool {
        guard job.code != "send-account-unverified", let confirmed = sendSessions[job.id],
              confirmed.ownerID != nil else { return false }
        return confirmed == telegramBrowseSession(job.destination)
    }

    func telegramSendLabel(_ job: TransferJob) -> String {
        guard currentSendDestination(job), let title = job.destinationChat, !title.isEmpty else {
            return String(localized: "Telegram")
        }
        return title
    }

    /// Older sends did not have a restriction, but carried the chat or the
    /// Telegram adapter's ID and a non-Telegram source.
    func isTelegramSend(_ job: TransferJob) -> Bool {
        job.retryRestriction == .send || job.source == .shareInbox || job.destinationChat != nil
            || isTelegram(job.destination) || ["send-unconfirmed", "send-account-unverified", "send-preparation-failed"].contains(job.code)
            || (job.id.hasPrefix("telegram-") && job.source == .local)
    }

    private static func downloadOwner(_ session: TelegramBrowseSession) -> String {
        PlayedMusicPolicy.fingerprint(["telegram-download", session.connection.uuidString, session.account])
    }

    /// A location UUID can be reused by a different provider or login. Check
    /// history as well as the current connection before consulting any chat.
    func isTelegramDownload(_ job: TransferJob) -> Bool {
        guard job.intent == .download else { return false }
        return job.telegramDownloadOwner != nil || job.id.hasPrefix("telegram-") || isTelegram(job.source)
            || (try? TelegramRoute.decode(job.sourcePath))?.media != nil
    }

    func matchesTelegramDownloadOwner(_ job: TransferJob) -> Bool {
        guard let owner = job.telegramDownloadOwner, !job.sourcePath.isEmpty,
              let login = telegramBrowseSession(job.source), login.ownerID != nil else { return false }
        return owner == Self.downloadOwner(login)
    }

    func canRetry(_ job: TransferJob) -> Bool {
        // An ordinary retry opens a new destination picker. The source must
        // support Move; the new target is gated again before admission.
        guard job.retryRestriction == nil, !startingRetries.contains(job.attempt), ["failed", "canceled"].contains(job.state),
              !job.sourcePath.isEmpty, !job.name.isEmpty,
              job.action == "copy" || (job.action == "move" && job.source.canVerifyMove(to: .local)),
              !["source-delete", "source-changed", "destination-changed", "verification-failed", "move-copy-unverified", "move-unavailable",
                "send-unconfirmed", "unconfirmed", "download-unconfirmed", "changed"].contains(job.code), !isTelegramSend(job),
              allowsFolderRoute(job.source), allowsFolderRoute(job.destination), !isSampleHistory(job),
              transfers.contains(where: { $0 == job && $0.name.utf8.elementsEqual(job.name.utf8)
                  && $0.sourcePath.utf8.elementsEqual(job.sourcePath.utf8) }) else { return false }
        // A queued, non-replacing Telegram download may still choose a new
        // local file under its original login (checked below). Never replay an
        // interrupted Move, ordinary Copy, or possibly installed download.
        if job.code == "interrupted" {
            guard job.action == "copy", job.intent == .download, job.destination == .local, !job.replace,
                  job.bytes == 0, job.destinationExists != true, isTelegram(job.source),
                  DownloadDestination.isComponent(job.destinationName),
                  let folder = DownloadDestination.directoryURL(root: localRoot, path: job.destinationDirectory),
                  !DownloadDestination.entryExists(folder.appending(path: job.destinationName)) else { return false }
        }
        if case .folder(let id) = job.source, !pickedFolders.contains(where: { $0.id == id }) { return false }
        guard job.matchesRetrySource(localSourceVersion(job.source, path: job.sourcePath)) else { return false }
        // Legacy Files sends used .local + a basename even though the bytes
        // came from temporary staging. Never interpret that as the local root.
        if isTelegramDownload(job), !matchesTelegramDownloadOwner(job) { return false }
        if isTelegram(job.source) {
            guard let route = try? TelegramRoute.decode(job.sourcePath) else { return false }
            return !route.topics && route.media != nil
        }
        if job.id.hasPrefix("telegram-") { return false }
        if EmailCopyAdapter.owns(job.id) || isEmail(job.source) {
            return isEmail(job.source) && EmailCopyAdapter.isExactHandle(job.sourcePath)
        }
        return true
    }

    /// A legacy Copy may pass the history checks but have no version for its
    /// local source. A same-named file must not become that attempt's source.
    func canStartRetry(_ job: TransferJob) -> Bool {
        switch job.source {
        case .local, .folder:
            guard job.sourceVersion != nil, let leaf = job.sourcePath.split(separator: "/").last,
                  leaf.utf8.elementsEqual(job.name.utf8) else { return false }
        case .connection, .shareInbox: break
        }
        return canRetry(job)
    }

    /// Retry never dispatches a job directly or reuses an old Replace choice.
    func retry(_ job: TransferJob) -> TransferPlan? {
        guard canStartRetry(job) else { return nil }
        var plan = TransferPlan.retrying(job)
        if job.intent == .download { plan.telegramDownloadSession = telegramBrowseSession(job.source) }
        return plan
    }

    func saveTransfers() { try? persistTransfers(transfers) }

    var hasFinishedTransfers: Bool {
        offlineCacheJob?.active == false || visibleTransfers.contains { !$0.isActive }
    }

    func clearFinished() {
        if offlineCacheJob?.active != true { offlineCacheJob = nil }
        let canClearInbox = ShareInbox.settleBeforeClear(self)
        transfers.removeAll {
            showsSampleHistory($0) && !$0.isActive
                && ($0.source != .shareInbox || canClearInbox)
        }
        let kept = Set(transfers.map(\.id))
        sendSessions = sendSessions.filter { kept.contains($0.key) }
        saveTransfers()
    }

    // The pilot controls presentation, not persistence. Keep the saved record
    // and private credential untouched across ordinary launches.
    var visibleConnections: [Connection] {
        connections.filter {
            switch $0.service {
            case .dropboxSample: DropboxSample.admits($0)
            case .oneDriveSample: OneDriveSample.admits($0)
            case .googleDriveSample: GoogleDriveSample.admits($0)
            default: EmailEngine.permits($0.service)
            }
        }
    }

    var visibleTransfers: [TransferJob] {
        transfers.filter { showsSampleHistory($0) }
    }

    private func showsSampleHistory(_ job: TransferJob) -> Bool {
        let services = [sampleService(for: job.source), sampleService(for: job.destination)]
        return (DropboxSample.enabled || (!job.id.hasPrefix(DropboxSample.downloadPrefix) && !services.contains(.dropboxSample)))
            && (OneDriveSample.enabled || (!job.id.hasPrefix(OneDriveSample.downloadPrefix) && !services.contains(.oneDriveSample)))
            && (GoogleDriveSample.enabled || (!job.id.hasPrefix(GoogleDriveSample.downloadPrefix) && !services.contains(.googleDriveSample)))
    }

    func isSampleHistory(_ job: TransferJob) -> Bool {
        job.id.hasPrefix(DropboxSample.downloadPrefix) || job.id.hasPrefix(OneDriveSample.downloadPrefix)
            || job.id.hasPrefix(GoogleDriveSample.downloadPrefix)
            || isSampleFixture(job.source) || isSampleFixture(job.destination)
    }

    func sampleService(for location: LocationRef) -> Service? {
        guard case .connection(let id) = location else { return nil }
        return connections.first { $0.id == id && $0.service.isSampleFixture }?.service
    }

    func isSampleFixture(_ location: LocationRef) -> Bool { sampleService(for: location) != nil }
    func isDropboxSample(_ location: LocationRef) -> Bool { sampleService(for: location) == .dropboxSample }

    func sampleConnection(for location: LocationRef) -> Connection? {
        guard case .connection(let id) = location, let connection = connections.first(where: { $0.id == id }) else { return nil }
        switch connection.service {
        case .dropboxSample: return DropboxSample.admits(connection) ? connection : nil
        case .oneDriveSample: return OneDriveSample.admits(connection) ? connection : nil
        case .googleDriveSample: return GoogleDriveSample.admits(connection) ? connection : nil
        default: return nil
        }
    }

    func oneDrivePreview(location: LocationRef, path: String) throws -> String {
        guard sampleConnection(for: location)?.service == .oneDriveSample, OneDriveSample.canPreview(path: path),
              let text = String(data: try oneDriveSample.content(path: path), encoding: .utf8) else {
            throw OneDriveSample.unavailable()
        }
        return text
    }

    func dropboxConnection(for location: LocationRef) -> Connection? {
        guard case .connection(let id) = location, let connection = connections.first(where: { $0.id == id }),
              DropboxSample.admits(connection) else { return nil }
        return connection
    }

    func dropboxPreview(location: LocationRef, path: String) throws -> String {
        try Task.checkCancellation()
        guard dropboxConnection(for: location) != nil, DropboxSample.canPreview(path: path),
              let text = String(data: try dropboxSample.content(path: path), encoding: .utf8) else {
            throw DropboxSample.unavailable()
        }
        return text
    }

    func allowsFolderRoute(_ location: LocationRef) -> Bool {
        guard case .connection(let id) = location else { return true }
        return visibleConnections.contains { $0.id == id }
    }

    func isWritableDestination(_ location: LocationRef) -> Bool {
        guard case .connection(let id) = location else { return true }
        return visibleConnections.contains { $0.id == id && $0.service.isWritableDestination }
    }

    func emailConnection(for location: LocationRef) -> Connection? {
        guard EmailEngine.enabled, case .connection(let id) = location else { return nil }
        return connections.first { $0.id == id && $0.service == .email }
    }

    func isEmail(_ location: LocationRef) -> Bool {
        guard case .connection(let id) = location else { return false }
        return connections.contains { $0.id == id && $0.service == .email }
    }

    func spec(for location: LocationRef, directory: String) throws -> EngineSpec {
        switch location {
        case .local:
            return EngineSpec(kind: "local", root: appending(localRoot, directory).path)
        case .folder(let id):
            if let isolatedPickedFolder {
                guard let folder = pickedFolders.first(where: { $0.id == id }), let url = isolatedPickedFolder(folder), url.isFileURL else {
                    throw EngineFailure(code: "denied", message: FileText.accessNeeded, data: nil)
                }
                return EngineSpec(kind: "local", root: appending(url, directory).path)
            }
            guard let folder = pickedFolders.first(where: { $0.id == id }), let url = resolvedFolder(folder), url.isFileURL else {
                throw EngineFailure(code: "denied", message: FileText.accessNeeded, data: nil)
            }
            if grantedFolders[id] == nil {
                guard url.startAccessingSecurityScopedResource() else { throw EngineFailure(code: "denied", message: FileText.accessNeeded, data: nil) }
                grantedFolders[id] = url
            }
            return EngineSpec(kind: "local", root: appending(url, directory).path)
        case .connection(let id):
            guard let connection = connections.first(where: { $0.id == id }) else {
                throw EngineFailure(code: "other", message: "That connection was removed.", data: nil)
            }
            let relative = joined(connection.startFolder, directory)
            switch connection.service {
            case .dropboxSample:
                throw DropboxSample.unavailable()
            case .oneDriveSample:
                throw OneDriveSample.unavailable()
            case .googleDriveSample:
                throw GoogleDriveSample.unavailable()
            case .email:
                guard EmailEngine.enabled else { throw EmailEngine.failure("email_unavailable") }
                return EngineSpec(kind: "email", user: id.uuidString)
            case .telegram:
                // New operations stop as soon as sign-out begins.
                guard !telegramCache.closing.contains(id) else { throw EngineFailure(code: "auth", message: "", data: nil) }
                return EngineSpec(kind: "telegram", root: directory, user: id.uuidString)
            default:
                guard let spec = ConnectionSpec.make(connection, relative: relative) else {
                    throw EngineFailure(code: "other", message: "", data: nil)
                }
                return spec
            }
        case .shareInbox:
            guard let inbox = shareInbox else { throw EngineFailure(code: "notfound", message: "", data: nil) }
            return EngineSpec(kind: "local", root: appending(inbox, directory).path)
        }
    }

    private func appending(_ base: URL, _ directory: String) -> URL {
        var url = base
        for part in directory.split(separator: "/") where part != "." && part != ".." {
            url.append(path: String(part), directoryHint: .isDirectory)
        }
        return url
    }

    private func joined(_ directory: String, _ name: String) -> String {
        if directory.isEmpty || directory == "." { return name }
        if name.isEmpty { return directory }
        return directory + "/" + name
    }

    /// Only a missing file means a fresh installation. Never replace a protected
    /// or incompatible archive with an empty one on the next save.
    private func read<T>(_ name: String, decode: (Data) throws -> T) -> T? {
        unreadableFiles.remove(name)
        do { return try decode(Data(contentsOf: support.appendingPathComponent(name))) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        catch { unreadableFiles.insert(name); return nil }
    }

    private func read<T: Decodable>(_ type: T.Type, name: String) -> T? {
        read(name) { try JSONDecoder().decode(type, from: $0) }
    }

    private func persist<T: Encodable>(_ value: T, name: String) throws {
        guard !unreadableFiles.contains(name) else { throw CocoaError(.fileReadCorruptFile) }
        try JSONEncoder().encode(value).write(to: support.appendingPathComponent(name), options: .atomic)
    }

    private func persistTransfers(_ jobs: [TransferJob]) throws {
        guard !unreadableFiles.contains("transfers.json") else { throw CocoaError(.fileReadCorruptFile) }
        // Build 24 understands superseded, but can otherwise turn an active Move
        // into a retryable interruption. Apply this only to the disk snapshot:
        // a later definite cancellation can still permit a freshly checked Retry.
        var snapshot = jobs
        for i in jobs.indices where jobs[i].action == "move" && jobs[i].retryRestriction == nil {
            if jobs[i].needsMoveRetryBarrier || startingRetries.contains(jobs[i].attempt) {
                snapshot[i].retryRestriction = .superseded
            }
        }
        let data = try transferArchive.encode(snapshot)
        try data.write(to: support.appendingPathComponent("transfers.json"), options: .atomic)
        savedTransfers = jobs
    }
}

/// Keep transfers.json an array usable by earlier installations. A newer enum
/// or damaged receipt must neither authorize an action nor erase its siblings.
private struct TransferArchive {
    private typealias Object = [String: Any]
    private struct Row: Decodable {
        let job: TransferJob?
        init(from decoder: Decoder) throws { job = try? TransferJob(from: decoder) }
    }

    private var opaque: [(following: Int, value: Any)] = []
    private(set) var opaqueLocations: Set<LocationRef> = []
    private var extended: [TransferJob.Attempt: (original: Object, known: Object)] = [:]

    mutating func decode(_ data: Data) throws -> [TransferJob] {
        let decoder = JSONDecoder()
        let decoded = try decoder.decode([Row].self, from: data).map(\.job)
        guard let rows = try JSONSerialization.jsonObject(with: data) as? [Any], rows.count == decoded.count,
              let known = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var jobs: [TransferJob] = []
        for i in rows.indices {
            guard let job = decoded[i], !job.id.isEmpty, ["move", "copy"].contains(job.action),
                  job.isActive || ["completed", "failed", "canceled"].contains(job.state),
                  let row = rows[i] as? Object, let fields = known[i] as? Object else {
                opaque.append((rows.count - i - 1, rows[i]))
                if let row = rows[i] as? Object {
                    for key in ["source", "destination"] {
                        if let place = row[key] as? Object, let encoded = try? JSONSerialization.data(withJSONObject: place),
                           let location = try? decoder.decode(LocationRef.self, from: encoded) {
                            opaqueLocations.insert(location)
                        }
                    }
                }
                continue
            }
            jobs.append(job)
            if (row as NSDictionary) != (fields as NSDictionary) { extended[job.attempt] = (row, fields) }
        }
        return jobs
    }

    func encode(_ jobs: [TransferJob]) throws -> Data {
        let data = try JSONEncoder().encode(jobs)
        guard !opaque.isEmpty || !extended.isEmpty else { return data }
        guard var rows = try JSONSerialization.jsonObject(with: data) as? [Any] else { throw CocoaError(.fileReadCorruptFile) }
        for (i, job) in jobs.enumerated() {
            guard let prior = extended[job.attempt], var row = rows[i] as? Object else { continue }
            for (key, value) in prior.original {
                // Restore unknown keys and unchanged nested proofs verbatim,
                // but never resurrect a cleared or superseded known field.
                if (prior.known[key] == nil && row[key] == nil) || (prior.known[key] as? NSDictionary)?.isEqual(row[key]) == true {
                    row[key] = value
                }
            }
            rows[i] = row
        }
        for (following, value) in opaque.reversed() {
            rows.insert(value, at: max(0, rows.count - following))
        }
        return try JSONSerialization.data(withJSONObject: rows)
    }
}
