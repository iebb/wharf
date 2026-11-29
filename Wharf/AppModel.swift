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
    @Published var connections: [Connection] = []
    @Published var savedConnectionID: UUID?
    @Published var pickedFolders: [PickedFolder] = []
    @Published var failedConnections: Set<UUID> = []
    @Published var transfers: [TransferJob] = []
    @Published var sortKey: SortKey = .name
    @Published var sortDirection: SortDirection = .ascending
    @Published var layout: BrowserLayout = .list
    @Published private(set) var offline = false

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

    init() {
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
        transfers.filter { ["waiting", "copying", "moving"].contains($0.state) }.count
    }

    func title(for location: LocationRef) -> String {
        switch location {
        case .local: deviceName
        case .connection(let id): connections.first { $0.id == id }?.name ?? "Connection"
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
        places.connections = connections.filter { $0.service != .email }.map { connection in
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

    @discardableResult
    func remove(_ connection: Connection) -> Bool {
        if connection.service == .email {
            // Leave the connection available for a retry if its saved sign-in
            // could not be removed. Do not report a partial removal as success.
            guard case .success = EmailCredentials.delete(connection.id) else { return false }
            EmailEngine.forget(connection.id)
        }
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
        var connection = proposed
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
        if let accessKey { try KeychainStore.set(accessKey, account: KeychainStore.accessKeyAccount(connection.id)) }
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
        guard !isTelegram(location) else { throw EngineFailure(code: "denied", message: "Read Only", data: nil) }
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
        guard let index = connections.firstIndex(where: { $0.id == connectionID }) else { return }
        connections[index].hostKey = hostKey
        connections[index].fingerprint = fingerprint
        saveConnections()
    }

    func startTransfer(action: String, name: String, source: LocationRef, sourceDirectory: String, destination: LocationRef, destinationDirectory: String, replace: Bool, destinationName: String? = nil, sourcePath: String? = nil, destinationChat: String? = nil) async throws {
        let emailSource = isEmail(source)
        guard !isEmail(destination), !emailSource || (action == "copy" && sourcePath?.isEmpty == false && !isTelegram(destination)),
              !(action == "move" && (isTelegram(source) || isTelegram(destination))), !(replace && isTelegram(destination)) else {
            throw EngineFailure(code: "denied", message: "Read Only", data: nil)
        }
        let actualDirectory = emailSource ? "" : (sourcePath.map { ($0 as NSString).deletingLastPathComponent } ?? sourceDirectory)
        let src = try spec(for: source, directory: actualDirectory == "." ? "" : actualDirectory)
        let dst = try spec(for: destination, directory: destinationDirectory)
        let response = try await EngineClient.call(EngineRequest(
            op: "transferStart",
            path: emailSource ? name : nil,
            action: action,
            src: src,
            dst: dst,
            srcPath: emailSource ? sourcePath : (sourcePath.map { ($0 as NSString).lastPathComponent } ?? name),
            dstPath: destinationName ?? name,
            replace: replace
        ))
        guard let id = response.data?.id else { return }
        transfers.insert(TransferJob(
            id: id,
            action: action,
            name: name,
            source: source,
            sourcePath: sourcePath ?? joined(sourceDirectory, name),
            sourceLabel: title(for: source),
            destination: destination,
            destinationDirectory: destinationDirectory,
            destinationName: destinationName ?? name,
            destinationLabel: title(for: destination),
            state: "waiting",
            bytes: 0,
            total: nil,
            message: "",
            code: "",
            sourcePresent: nil,
            destinationExists: nil,
            newNames: [],
            replace: replace,
            destinationChat: destinationChat
        ), at: 0)
        write(transfers, name: "transfers.json")
    }

    func refreshTransfers() async {
        for id in transfers.map(\.id) {
            guard let beforeIndex = transfers.firstIndex(where: { $0.id == id }) else { continue }
            let state = transfers[beforeIndex].state
            guard state == "waiting" || state == "copying" || state == "moving" else { continue }
            guard let data = try? await EngineClient.call(EngineRequest(op: "transferStatus", id: id)).data,
                let index = transfers.firstIndex(where: { $0.id == id }) else { continue }
            let previous = transfers[index].bytes
            let previousDate = transfers[index].sampleDate
            transfers[index].state = data.state ?? state
            transfers[index].bytes = data.bytes ?? transfers[index].bytes
            transfers[index].total = (data.hasTotal == true) ? data.total : nil
            transfers[index].message = data.error ?? ""
            transfers[index].code = data.code ?? ""
            if isTelegram(transfers[index].destination), transfers[index].state == "completed" {
                forgetTelegramFiles(transfers[index].destination, path: transfers[index].destinationDirectory)
            }
            if !isTelegram(transfers[index].destination) {
                // The engine reports "denied" only for a refused write to the destination.
                if transfers[index].state == "completed" { noteWrite(transfers[index].destination, path: transfers[index].destinationDirectory, refused: false) }
                else if transfers[index].code == "denied" { noteWrite(transfers[index].destination, path: transfers[index].destinationDirectory, refused: true) }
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
        _ = try? await EngineClient.call(EngineRequest(op: "transferCancel", id: job.id))
        await refreshTransfers()
    }

    func retry(_ job: TransferJob) async {
        // Mail Retry reopens the picker so it can re-check the exact name and conflict.
        guard !isEmail(job.source) else { return }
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
        transfers.removeAll { !["waiting", "copying", "moving"].contains($0.state) }
        write(transfers, name: "transfers.json")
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
