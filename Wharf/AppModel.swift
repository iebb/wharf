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

enum TransferIntent: String, Codable { case download }

struct TransferJob: Identifiable, Codable {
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
}

/// A small, local filesystem signature. POSIX change time catches in-place
/// replacement even when a copy preserves the original modification time.
struct DownloadFileIdentity: Codable, Equatable {
    let device: Int32
    let inode: UInt64
    let changedSeconds: Int64
    let changedNanoseconds: Int64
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
        // A stat by itself can match a differently spelled entry on a
        // case-insensitive volume. Without a fresh exact listing there is no Replace.
        guard isComponent(name), let entries = try? FileManager.default.contentsOfDirectory(atPath: folder.path),
              entries.contains(where: { $0.utf8.elementsEqual(name.utf8) }) else { return false }
        return regularFileInfo(folder.appending(path: name, directoryHint: .notDirectory)) != nil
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
    static func transferFailure(code: String, message: String, toTelegram: Bool) -> String? {
        if code == "denied" && !toTelegram { return readOnlyLocation }
        return message.isEmpty ? nil : message
    }

    static func downloadFailure(code: String, message: String) -> String? {
        switch code {
        case "disk-full":
            String(localized: "There isn’t enough free space on this device. Free up some space, then try again.")
        case "source-denied":
            String(localized: "You don’t have permission to copy this file.")
        case "protected":
            String(localized: "Telegram doesn't allow this file to be copied from this chat.")
        case "destination-denied":
            String(localized: "You can't add files to this folder.")
        default:
            // A generic Go copy refusal doesn't establish which side refused.
            message.isEmpty ? nil : message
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

@MainActor
final class AppModel: ObservableObject {
    @Published var connections: [Connection] = [] {
        willSet {
            if let id = offlineFillConnectionID, connections.first(where: { $0.id == id }) != newValue.first(where: { $0.id == id }) {
                suspendOfflineFill()
            }
        }
    }

    private var offlineFillConnectionID: UUID? {
        guard let job = offlineCacheJob, job.active, case .connection(let id)? = job.file?.location else { return nil }
        return id
    }
    @Published var savedConnectionID: UUID?
    @Published var pickedFolders: [PickedFolder] = []
    @Published var failedConnections: Set<UUID> = []
    @Published var transfers: [TransferJob] = []
    // This is deliberately not part of transfer-history persistence or any
    // destination in the Share extension. Ready state comes from the store.
    @Published var offlineCacheJob: OfflineCacheJob?
    @Published var offlineCacheIssue: OfflineCacheIssue?
    var offlineCacheDeadline: Task<Void, Never>?
    lazy var offlinePlayback = OfflinePlaybackStore()
    @Published var sortKey: SortKey = .name
    @Published var sortDirection: SortDirection = .ascending
    @Published var layout: BrowserLayout = .list
    @Published private(set) var offline = false

    private let googleDriveSample: GoogleDriveSample
    private let oneDriveSample: OneDriveSample
    private let dropboxSample: DropboxSample
    let localRoot: URL
    private let support: URL
    private let monitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "ad.neko.wharf.network")
    private var grantedFolders: [UUID: URL] = [:]
    /// Folders that refused a write this session (FolderViewStore keys). The
    /// only way Wharf knows a remote folder is unwritable before copying.
    @Published private(set) var refusedFolders: Set<String> = []
    /// Telegram titles, chats and thumbnails; dropped on sign-out.
    let telegramCache = TelegramCache()
    /// Connections whose automatic icon has been asked for this launch.
    var iconFetches: Set<UUID> = []

    init(isolatedRoot: URL? = nil, dropboxSample: DropboxSample = DropboxSample(), oneDriveSample: OneDriveSample = OneDriveSample(),
         googleDriveSample: GoogleDriveSample = GoogleDriveSample()) {
        self.googleDriveSample = googleDriveSample
        self.oneDriveSample = oneDriveSample
        self.dropboxSample = dropboxSample
        if let isolatedRoot {
            self.localRoot = isolatedRoot.appendingPathComponent("Files", isDirectory: true)
            self.support = isolatedRoot.appendingPathComponent("Support", isDirectory: true)
            publishesSharedPlaces = false
            try? FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
            load()
            return
        }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        // On My iPhone lives in the App Group so Save to Wharf can save there.
        localRoot = SharedContainer.appLocalRoot(legacy: documents.appendingPathComponent("Wharf", isDirectory: true))
        support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Wharf", isDirectory: true)
        try? FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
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
        visibleTransfers.filter { ["waiting", "copying", "moving"].contains($0.state) }.count + (offlineCacheJob?.active == true ? 1 : 0)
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
        connections = read([Connection].self, name: "connections.json") ?? []
        for connection in connections where connection.service == .email { EmailEngine.register(connection) }
        pickedFolders = read([PickedFolder].self, name: "folders.json") ?? []
        transfers = read([TransferJob].self, name: "transfers.json") ?? []
        for i in transfers.indices where ["waiting", "copying", "moving"].contains(transfers[i].state) {
            transfers[i].state = "failed"
            transfers[i].code = "interrupted"
            transfers[i].message = "Wharf closed before the result was confirmed. Check both locations before retrying."
        }
    }

    func saveConnections() {
        write(connections, name: "connections.json")
        publishSharedPlaces()
    }

    func saveFolders() {
        write(pickedFolders, name: "folders.json")
        publishSharedPlaces()
    }

    /// Off while DEBUG samples fill the model, so they never reach the share sheet.
    var publishesSharedPlaces = true

    /// Refreshes what Save to Wharf may offer: saved places with secrets moved
    /// to the shared keychain group, and the Telegram chats listed so far.
    func publishSharedPlaces() {
        guard publishesSharedPlaces else { return }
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
        try JSONEncoder().encode(updated).write(to: support.appendingPathComponent("connections.json"), options: .atomic)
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

    func upsert(_ proposed: Connection, password: String?, keyPEM: String?, passphrase: String?, accessKey: String? = nil) throws {
        guard !proposed.service.isSampleFixture, !isSampleFixture(.connection(proposed.id)) else {
            throw DropboxSample.unavailable()
        }
        var connection = proposed
        if offlineFillConnectionID == connection.id, password != nil || connections.first(where: { $0.id == connection.id }) != connection {
            suspendOfflineFill()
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
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let folder = PickedFolder(id: id ?? UUID(), name: url.lastPathComponent, bookmark: data)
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
        do {
            let response = try await EngineClient.call(EngineRequest(op: "list", spec: spec, path: ""))
            if case .connection(let id) = location {
                failedConnections.remove(id)
                if path.isEmpty { fetchAutomaticIcon(for: id) }
            }
            return response.data?.items ?? []
        } catch {
            if case .connection(let id) = location, let failure = error as? EngineFailure, failure.code != "fingerprint" && failure.code != "fingerprint-changed" {
                failedConnections.insert(id)
            }
            throw error
        }
    }

    func mutate(op: String, location: LocationRef, path: String, newPath: String? = nil, isDir: Bool = false) async throws {
        guard !isTelegram(location), !isSampleFixture(location) else { throw EngineFailure(code: "denied", message: "Read Only", data: nil) }
        let directory = (path as NSString).deletingLastPathComponent
        let spec = try spec(for: location, directory: directory == "." ? "" : directory)
        let name = (path as NSString).lastPathComponent
        let folder = directory == "." ? "" : directory
        do {
            _ = try await EngineClient.call(EngineRequest(op: op, spec: spec, path: name, newPath: newPath, isDir: isDir))
            noteWrite(location, path: folder, refused: false)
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

    func canReplaceDownloadFile(named name: String, directory: String) -> Bool {
        // A second Download must not replace the file while the first job's
        // completion is still being confirmed and assigned an identity.
        guard !transfers.contains(where: {
            $0.intent == .download && $0.destination == .local && $0.destinationDirectory == directory &&
                $0.destinationName == name && ["waiting", "copying"].contains($0.state)
        }), let folder = DownloadDestination.directoryURL(root: localRoot, path: directory) else { return false }
        return DownloadDestination.hasExactRegularFile(named: name, in: folder)
    }

    func startTransfer(action: String, name: String, source: LocationRef, sourceDirectory: String, destination: LocationRef, destinationDirectory: String, replace: Bool, destinationName: String? = nil, sourcePath: String? = nil, destinationChat: String? = nil, intent: TransferIntent? = nil, googleDrivePDF: Bool = false) async throws {
        let emailSource = isEmail(source)
        let sampleSource = isSampleFixture(source)
        guard !googleDrivePDF || intent == .download, !isSampleFixture(destination), !sampleSource || (intent == .download && action == "copy" && destination == .local && !replace),
              !isEmail(destination), !emailSource || (action == "copy" && sourcePath?.isEmpty == false && !isTelegram(destination)),
              !(action == "move" && (isTelegram(source) || isTelegram(destination))), !(replace && isTelegram(destination)) else {
            throw EngineFailure(code: "denied", message: "Read Only", data: nil)
        }
        let actualName = destinationName ?? (googleDrivePDF ? GoogleDriveSample.pdfName(name) : name)
        let downloadDestination: EngineSpec?
        if intent == .download {
            try validateDownloadFile(source: source, directory: sourceDirectory, name: name, sourcePath: sourcePath, googleDrivePDF: googleDrivePDF)
            guard !googleDrivePDF || GoogleDriveSample.pdfName(actualName) == actualName,
                  action == "copy", destination == .local, DownloadDestination.isComponent(actualName),
                  let localFolder = DownloadDestination.directoryURL(root: localRoot, path: destinationDirectory) else {
                throw EngineFailure(code: "notfound", message: String(localized: "Choose a folder on this device and try again."), data: nil)
            }
            let file = localFolder.appending(path: actualName, directoryHint: .notDirectory)
            if replace ? !canReplaceDownloadFile(named: actualName, directory: destinationDirectory) : DownloadDestination.entryExists(file) {
                throw EngineFailure(code: "exists", message: String(localized: "The destination changed. Check this folder and try again."), data: nil)
            }
            downloadDestination = EngineSpec(kind: "local", root: localFolder.path)
        } else {
            downloadDestination = nil
        }
        let id: String
        let sampleBytes: Int64?
        let installedSample: DownloadFileIdentity?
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
            let destinationSpec = try downloadDestination ?? spec(for: destination, directory: destinationDirectory)
            let response = try await EngineClient.call(EngineRequest(
                op: "transferStart",
                path: emailSource ? name : nil,
                action: action,
                src: src,
                dst: destinationSpec,
                srcPath: emailSource ? sourcePath : (sourcePath.map { ($0 as NSString).lastPathComponent } ?? name),
                dstPath: actualName,
                replace: replace
            ))
            guard let startedID = response.data?.id else {
                if intent == .download { throw EngineFailure(code: "other", message: "", data: nil) }
                return
            }
            id = startedID
            sampleBytes = nil
            installedSample = nil
        }
        var job = TransferJob(
            id: id,
            action: action,
            name: name,
            source: source,
            sourcePath: sourcePath ?? joined(sourceDirectory, name),
            sourceLabel: title(for: source),
            destination: destination,
            destinationDirectory: destinationDirectory,
            destinationName: actualName,
            destinationLabel: title(for: destination),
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
            intent: intent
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
                try JSONEncoder().encode(updated).write(to: support.appendingPathComponent("transfers.json"), options: .atomic)
            } catch {
                // The file is already committed. Do not roll back or publish a normal success row.
                throw DropboxSampleDownloadIssue.historyUnavailable(localPath)
            }
            transfers = updated
            return
        }
        transfers.insert(job, at: 0)
        write(transfers, name: "transfers.json")
    }

    func refreshTransfers() async {
        for id in transfers.map(\.id) {
            guard let beforeIndex = transfers.firstIndex(where: { $0.id == id }),
                  !isSampleHistory(transfers[beforeIndex]) else { continue }
            let state = transfers[beforeIndex].state
            guard state == "waiting" || state == "copying" || state == "moving" else { continue }
            guard let data = try? await EngineClient.call(EngineRequest(op: "transferStatus", id: id)).data,
                let index = transfers.firstIndex(where: { $0.id == id }) else { continue }
            if transfers[index].intent == .download, !["waiting", "copying"].contains(transfers[index].state) { continue }
            let previous = transfers[index].bytes
            let previousDate = transfers[index].sampleDate
            transfers[index].state = data.state ?? state
            transfers[index].bytes = data.bytes ?? transfers[index].bytes
            transfers[index].total = (data.hasTotal == true) ? data.total : nil
            transfers[index].message = data.error ?? ""
            transfers[index].code = data.code ?? ""
            if transfers[index].intent == .download, transfers[index].state == "completed" {
                if let identity = DownloadDestination.confirmedFileIdentity(transfers[index], root: localRoot) {
                    transfers[index].savedFileIdentity = identity
                } else {
                    transfers[index].state = "failed"
                    transfers[index].code = "download-unconfirmed"
                    transfers[index].message = String(localized: "Wharf couldn’t confirm the local copy. Check the destination before retrying.")
                }
            }
            if isTelegram(transfers[index].destination), transfers[index].state == "completed" {
                forgetTelegramFiles(transfers[index].destination, path: transfers[index].destinationDirectory)
            }
            if !isTelegram(transfers[index].destination) {
                if transfers[index].state == "completed" { noteWrite(transfers[index].destination, path: transfers[index].destinationDirectory, refused: false) }
                else if transfers[index].code == (transfers[index].intent == .download ? "destination-denied" : "denied") {
                    noteWrite(transfers[index].destination, path: transfers[index].destinationDirectory, refused: true)
                }
            }
            transfers[index].sourcePresent = data.sourcePresent
            transfers[index].destinationExists = data.destinationExists
            transfers[index].newNames = data.newNames ?? []
            transfers[index].resumes = data.resumes ?? false
            transfers[index].backgroundCompletion = data.backgroundCompletion ?? false
            let now = Date()
            let elapsed = now.timeIntervalSince(previousDate)
            if elapsed >= 1, transfers[index].bytes >= previous {
                let speed = Double(transfers[index].bytes - previous) / elapsed
                transfers[index].speed = speed
                if let total = transfers[index].total, speed > 1 {
                    transfers[index].eta = Double(total - transfers[index].bytes) / speed
                } else {
                    transfers[index].eta = nil
                }
                transfers[index].sampleBytes = transfers[index].bytes
                transfers[index].sampleDate = now
            }
        }
        write(transfers, name: "transfers.json")
    }

    func cancel(_ job: TransferJob) async {
        guard !isSampleHistory(job) else { return }
        _ = try? await EngineClient.call(EngineRequest(op: "transferCancel", id: job.id))
        await refreshTransfers()
    }

    func retry(_ job: TransferJob) async {
        // Download and Email Copy must return to the picker to resolve conflicts again.
        guard job.intent != .download, !EmailCopyAdapter.owns(job.id), !isEmail(job.source),
              !isSampleHistory(job) else { return }
        let directory = (job.sourcePath as NSString).deletingLastPathComponent
        let sourceDirectory = directory == "." ? "" : directory
        try? await startTransfer(
            action: job.action,
            name: job.name,
            source: job.source,
            sourceDirectory: sourceDirectory,
            destination: job.destination,
            destinationDirectory: job.destinationDirectory,
            replace: job.replace,
            destinationName: job.destinationName
        )
    }

    func saveTransfers() { write(transfers, name: "transfers.json") }

    func clearFinished() {
        if offlineCacheJob?.active != true { offlineCacheJob = nil }
        transfers.removeAll { showsSampleHistory($0) && !["waiting", "copying", "moving"].contains($0.state) }
        write(transfers, name: "transfers.json")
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
            guard let folder = pickedFolders.first(where: { $0.id == id }), let url = resolvedFolder(folder) else {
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
            guard let inbox = SharedContainer.inbox else { throw EngineFailure(code: "notfound", message: "", data: nil) }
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

    private func read<T: Decodable>(_ type: T.Type, name: String) -> T? {
        let url = support.appendingPathComponent(name)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func write<T: Encodable>(_ value: T, name: String) {
        let url = support.appendingPathComponent(name)
        guard let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
