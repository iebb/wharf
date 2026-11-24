import Foundation
import Network
import SwiftUI
import UIKit

enum Service: String, Codable, CaseIterable, Identifiable {
    case smb
    case sftp

    var id: String { rawValue }
    var title: String { self == .smb ? "SMB" : "SFTP" }
    var symbol: String { self == .smb ? "server.rack" : "terminal" }
    var detail: String { self == .smb ? "Files on a shared folder." : "Files on an SSH server." }
}

struct Connection: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var service: Service
    var address: String
    var port: Int?
    var user: String
    var share: String
    var startFolder: String
    var guest: Bool
    var usesPrivateKey: Bool
    var hostKey: String
    var fingerprint: String
}

struct PickedFolder: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var bookmark: Data
}

enum LocationRef: Hashable, Codable {
    case local
    case connection(UUID)
    case folder(UUID)
}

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

struct TransferJob: Identifiable {
    var id: String
    var action: String
    var name: String
    var source: LocationRef
    var sourcePath: String
    var sourceLabel: String
    var destination: LocationRef
    var destinationDirectory: String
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

enum NameRules {
    static func problem(for name: String) -> String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.contains("/") || name.contains("\\") || name.contains("\u{0}") || name == "." || name == ".." {
            return "Enter a name this location allows."
        }
        return nil
    }

    static func keepBothName(original: String, existing: Set<String>) -> String {
        let ext = (original as NSString).pathExtension
        let base = (original as NSString).deletingPathExtension
        var index = 2
        var candidate = ""
        repeat {
            candidate = ext.isEmpty ? "\(base) \(index)" : "\(base) \(index).\(ext)"
            index += 1
        } while existing.contains(candidate) && index < 10000
        return candidate
    }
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

    static func listing(_ error: Error, name: String, isConnection: Bool) -> ListingPresentation {
        let failure = error as? EngineFailure
        let code = failure?.code ?? "other"
        switch code {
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
    private var seeded = false

    init() {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        localRoot = documents.appendingPathComponent("Wharf", isDirectory: true)
        support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Wharf", isDirectory: true)
        try? FileManager.default.createDirectory(at: localRoot, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        load()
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
        }
    }

    func load() {
        connections = read([Connection].self, name: "connections.json") ?? []
        pickedFolders = read([PickedFolder].self, name: "folders.json") ?? []
    }

    func saveConnections() {
        write(connections, name: "connections.json")
    }

    func saveFolders() {
        write(pickedFolders, name: "folders.json")
    }

    func remove(_ connection: Connection) {
        KeychainStore.delete(account: KeychainStore.passwordAccount(connection.id))
        KeychainStore.delete(account: KeychainStore.keyAccount(connection.id))
        KeychainStore.delete(account: KeychainStore.passphraseAccount(connection.id))
        connections.removeAll { $0.id == connection.id }
        failedConnections.remove(connection.id)
        saveConnections()
    }

    func upsert(_ connection: Connection, password: String?, keyPEM: String?, passphrase: String?) throws {
        if let password {
            try KeychainStore.set(password, account: KeychainStore.passwordAccount(connection.id))
        }
        if let keyPEM {
            try KeychainStore.set(keyPEM, account: KeychainStore.keyAccount(connection.id))
        }
        if let passphrase {
            try KeychainStore.set(passphrase, account: KeychainStore.passphraseAccount(connection.id))
        }
        if let index = connections.firstIndex(where: { $0.id == connection.id }) {
            connections[index] = connection
        } else {
            connections.append(connection)
        }
        failedConnections.remove(connection.id)
        saveConnections()
    }

    func addFolder(url: URL) throws {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        let folder = PickedFolder(id: UUID(), name: url.lastPathComponent, bookmark: data)
        pickedFolders.append(folder)
        saveFolders()
    }

    func removeFolder(_ folder: PickedFolder) {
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
        if offline && location != .local {
            throw EngineFailure(code: "offline", message: "", data: nil)
        }
        let spec = try spec(for: location, directory: path)
        do {
            let response = try await EngineClient.call(EngineRequest(op: "list", spec: spec, path: ""))
            if case .connection(let id) = location { failedConnections.remove(id) }
            return response.data?.items ?? []
        } catch {
            if case .connection(let id) = location, let failure = error as? EngineFailure, failure.code != "fingerprint" && failure.code != "fingerprint-changed" {
                failedConnections.insert(id)
            }
            throw error
        }
    }

    func mutate(op: String, location: LocationRef, path: String, newPath: String? = nil, isDir: Bool = false) async throws {
        let directory = (path as NSString).deletingLastPathComponent
        let spec = try spec(for: location, directory: directory == "." ? "" : directory)
        let name = (path as NSString).lastPathComponent
        _ = try await EngineClient.call(EngineRequest(op: op, spec: spec, path: name, newPath: newPath, isDir: isDir))
    }

    func trust(_ connectionID: UUID, hostKey: String, fingerprint: String) {
        guard let index = connections.firstIndex(where: { $0.id == connectionID }) else { return }
        connections[index].hostKey = hostKey
        connections[index].fingerprint = fingerprint
        saveConnections()
    }

    func startTransfer(action: String, name: String, source: LocationRef, sourceDirectory: String, destination: LocationRef, destinationDirectory: String, replace: Bool) async throws {
        let src = try spec(for: source, directory: sourceDirectory)
        let dst = try spec(for: destination, directory: destinationDirectory)
        let response = try await EngineClient.call(EngineRequest(
            op: "transferStart",
            action: action,
            src: src,
            dst: dst,
            srcPath: name,
            dstPath: name,
            replace: replace
        ))
        guard let id = response.data?.id else { return }
        transfers.insert(TransferJob(
            id: id,
            action: action,
            name: name,
            source: source,
            sourcePath: joined(sourceDirectory, name),
            sourceLabel: title(for: source),
            destination: destination,
            destinationDirectory: destinationDirectory,
            destinationLabel: title(for: destination),
            state: "waiting",
            bytes: 0,
            total: nil,
            message: "",
            code: "",
            sourcePresent: nil,
            destinationExists: nil,
            newNames: [],
            replace: replace
        ), at: 0)
    }

    func refreshTransfers() async {
        for index in transfers.indices {
            let state = transfers[index].state
            guard state == "waiting" || state == "copying" || state == "moving" else { continue }
            guard let data = try? await EngineClient.call(EngineRequest(op: "transferStatus", id: transfers[index].id)).data else { continue }
            let previous = transfers[index].bytes
            let previousDate = transfers[index].sampleDate
            transfers[index].state = data.state ?? state
            transfers[index].bytes = data.bytes ?? transfers[index].bytes
            transfers[index].total = (data.hasTotal == true) ? data.total : nil
            transfers[index].message = data.error ?? ""
            transfers[index].code = data.code ?? ""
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
    }

    func cancel(_ job: TransferJob) async {
        _ = try? await EngineClient.call(EngineRequest(op: "transferCancel", id: job.id))
        await refreshTransfers()
    }

    func retry(_ job: TransferJob) async {
        let directory = (job.sourcePath as NSString).deletingLastPathComponent
        let sourceDirectory = directory == "." ? "" : directory
        try? await startTransfer(
            action: job.action,
            name: job.name,
            source: job.source,
            sourceDirectory: sourceDirectory,
            destination: job.destination,
            destinationDirectory: job.destinationDirectory,
            replace: job.replace
        )
    }

    func clearFinished() {
        transfers.removeAll { !["waiting", "copying", "moving"].contains($0.state) }
    }

    func spec(for location: LocationRef, directory: String) throws -> EngineSpec {
        switch location {
        case .local:
            return EngineSpec(kind: "local", root: appending(localRoot, directory).path)
        case .folder(let id):
            guard let folder = pickedFolders.first(where: { $0.id == id }), let url = resolvedFolder(folder) else {
                throw EngineFailure(code: "denied", message: "Access Needed", data: nil)
            }
            _ = url.startAccessingSecurityScopedResource()
            return EngineSpec(kind: "local", root: appending(url, directory).path)
        case .connection(let id):
            guard let connection = connections.first(where: { $0.id == id }) else {
                throw EngineFailure(code: "other", message: "That connection was removed.", data: nil)
            }
            let relative = joined(connection.startFolder, directory)
            switch connection.service {
            case .sftp:
                return EngineSpec(
                    kind: "sftp",
                    root: relative,
                    host: connection.address,
                    port: String(connection.port ?? 22),
                    user: connection.user,
                    pass: connection.usesPrivateKey ? "" : (KeychainStore.get(account: KeychainStore.passwordAccount(connection.id)) ?? ""),
                    keyPEM: connection.usesPrivateKey ? (KeychainStore.get(account: KeychainStore.keyAccount(connection.id)) ?? "") : "",
                    keyPass: KeychainStore.get(account: KeychainStore.passphraseAccount(connection.id)) ?? "",
                    hostKey: connection.hostKey
                )
            case .smb:
                return EngineSpec(
                    kind: "smb",
                    root: relative,
                    host: connection.address,
                    port: String(connection.port ?? 445),
                    user: connection.guest ? "guest" : connection.user,
                    pass: connection.guest ? "" : (KeychainStore.get(account: KeychainStore.passwordAccount(connection.id)) ?? ""),
                    share: connection.share,
                    guest: connection.guest
                )
            }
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

    private func seedLocalFilesIfNeeded() {
        let marker = support.appendingPathComponent("seeded")
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        let notes = localRoot.appendingPathComponent("Notes", isDirectory: true)
        try? FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try? Data("Wharf keeps these files on this device.\n".utf8).write(to: localRoot.appendingPathComponent("Welcome.txt"))
        try? Data("A note kept in Wharf.\n".utf8).write(to: notes.appendingPathComponent("Ideas.txt"))
        FileManager.default.createFile(atPath: marker.path, contents: Data())
        seeded = true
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
