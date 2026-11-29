import Foundation

/// A row in the Save To picker: a location or connection at its top level.
struct SharePlace: Identifiable, Equatable {
    var destination: ShareDestination
    /// "From Files", "SMB · nas.local", the Telegram account name.
    var detail: String?
    /// Why the extension can't use it ("Open Wharf to Sign In"); nil when it can.
    var unavailable: String?
    var id: String { destination.id }
}

struct SharePlaceList: Equatable {
    var locations: [SharePlace] = []
    var connections: [SharePlace] = []
}

/// A folder, chat or topic inside a destination.
struct ShareFolderEntry: Identifiable, Hashable {
    var destination: ShareDestination
    /// Forums open their topics; chats and folders can be chosen.
    var opensOnly = false
    var id: String { destination.id }
}

/// What the sheet needs from Wharf. The extension uses `EngineShareBackend`;
/// DEBUG captures use a sample.
@MainActor
protocol ShareBackend: AnyObject {
    var deviceName: String { get }
    func places() -> SharePlaceList
    func recents() -> [ShareDestination]
    func remember(_ destination: ShareDestination)
    func folders(in destination: ShareDestination) async throws -> [ShareFolderEntry]
    func existingNames(in destination: ShareDestination) async throws -> Set<String>
    /// Saves one item; throws CancellationError after Stop, having removed
    /// the partial file.
    func save(_ item: ShareItem, as name: String, replace: Bool, to destination: ShareDestination,
              progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws
    /// Stages items for Wharf to send (Telegram). Never reports them as sent.
    func handOff(_ items: [ShareItem], to destination: ShareDestination) throws
    /// The place's icon, or the kind square.
    func icon(for destination: ShareDestination) -> PlaceIcon
}

extension ShareBackend {
    /// The sheet's first destination: the last one used, else On My iPhone.
    func initialDestination() -> ShareDestination {
        recents().first ?? ShareDestination.top(.local, placeName: deviceName, kind: .device)
    }
}

/// Save to Wharf's real backend: the Go engine in-process for On My iPhone,
/// picked folders and storage connections; Telegram is handed to the app.
@MainActor
final class EngineShareBackend: ShareBackend {
    private let snapshot: SharedPlaces
    private var granted: [UUID: URL] = [:]
    let deviceName: String

    /// Picked folders stay accessible until the extension ends.
    init(deviceName: String, snapshot: SharedPlaces = SharedPlaces.load()) {
        self.deviceName = deviceName
        self.snapshot = snapshot
    }

    private func connection(_ id: UUID) -> SharedPlaces.Entry? {
        snapshot.connections.first { $0.connection.id == id && $0.connection.service.isWritableDestination }
    }

    func places() -> SharePlaceList {
        var list = SharePlaceList()
        var device = SharePlace(destination: .top(.local, placeName: deviceName, kind: .device))
        if SharedContainer.localRoot == nil { device.unavailable = String(localized: "Open Wharf to Sign In") }
        list.locations.append(device)
        for folder in snapshot.folders {
            var place = SharePlace(destination: .top(.folder(folder.id), placeName: folder.name, kind: .files), detail: String(localized: "From Files"))
            if folderURL(folder.id) == nil { place.unavailable = String(localized: "Access Needed") }
            list.locations.append(place)
        }
        for entry in snapshot.connections where entry.connection.service.isWritableDestination {
            let connection = entry.connection
            var place = SharePlace(destination: .top(.connection(connection.id), placeName: connection.name, kind: PlaceKind(connection.service)),
                                   detail: PlaceText.connectionDetail(connection))
            let telegramReady = !(snapshot.telegram[connection.id] ?? []).isEmpty
            if connection.service == .telegram ? !telegramReady : entry.needsApp {
                place.unavailable = String(localized: "Open Wharf to Sign In")
            }
            list.connections.append(place)
        }
        return list
    }

    func recents() -> [ShareDestination] {
        let usable = places()
        let ready = Set((usable.locations + usable.connections).filter { $0.unavailable == nil }.map { FolderKeyText.key($0.destination.location, path: "") })
        return ShareRecents.load().filter { $0.kind != .dropboxSample && ready.contains(FolderKeyText.key($0.location, path: "")) }
    }

    func remember(_ destination: ShareDestination) {
        guard destination.kind != .dropboxSample else { return }
        if case .connection(let id) = destination.location, connection(id) == nil { return }
        ShareRecents.save(ShareRecents.adding(destination, to: ShareRecents.load()))
    }

    func folders(in destination: ShareDestination) async throws -> [ShareFolderEntry] {
        guard destination.kind != .dropboxSample else { throw EngineFailure(code: "denied", message: "", data: nil) }
        if case .connection(let id) = destination.location, connection(id)?.connection.service == .telegram {
            return telegramEntries(id, in: destination)
        }
        let items = try await EngineClient.call(EngineRequest(op: "list", spec: try spec(destination), path: "")).data?.items ?? []
        return items.filter(\.isDir)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { item in
                var child = destination
                child.path = ConnectionSpec.joined(destination.path, item.name)
                child.folders.append(item.name)
                return ShareFolderEntry(destination: child)
            }
    }

    private func telegramEntries(_ id: UUID, in destination: ShareDestination) -> [ShareFolderEntry] {
        let all = snapshot.telegram[id] ?? []
        let parent: String? = destination.path.isEmpty ? nil : destination.path
        let chats = all.filter { $0.parent == parent }
        let ordered = chats.filter { $0.kind == .saved } + chats.filter { $0.kind != .saved }
        let forumTitle = all.first { $0.path == destination.path }?.title
        return ordered.map { chat in
            var child = destination
            child.path = chat.path
            child.chat = ShareDestination.Chat(kind: chat.kind, canSend: chat.canSend)
            child.chatTitle = chat.kind == .topic ? forumTitle.map { "\($0) › \(chat.title)" } ?? chat.title : chat.title
            return ShareFolderEntry(destination: child, opensOnly: chat.kind == .forum)
        }
    }

    func existingNames(in destination: ShareDestination) async throws -> Set<String> {
        guard destination.kind != .dropboxSample else { throw EngineFailure(code: "denied", message: "", data: nil) }
        guard !destination.isTelegram else { return [] }
        let items = try await EngineClient.call(EngineRequest(op: "list", spec: try spec(destination), path: "")).data?.items ?? []
        return Set(items.map(\.name))
    }

    func save(_ item: ShareItem, as name: String, replace: Bool, to destination: ShareDestination,
              progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws {
        guard let file = item.file else { throw EngineFailure(code: "other", message: "", data: nil) }
        let source = EngineSpec(kind: "local", root: file.deletingLastPathComponent().path)
        let target = try spec(destination)
        let started = try await EngineClient.call(EngineRequest(op: "transferStart", action: "copy", src: source, dst: target,
                                                                 srcPath: file.lastPathComponent, dstPath: name, replace: replace))
        guard let id = started.data?.id else { throw EngineFailure(code: "other", message: "", data: nil) }
        var canceled = false
        while true {
            if Task.isCancelled && !canceled {
                canceled = true
                _ = try? await EngineClient.call(EngineRequest(op: "transferCancel", id: id))
            }
            let status = try await EngineClient.call(EngineRequest(op: "transferStatus", id: id)).data
            let state = status?.state ?? "failed"
            switch state {
            case "completed":
                if canceled { await removePartial(name, status: status, replace: replace, target: target) ; throw CancellationError() }
                progress(status?.bytes ?? 0, status?.hasTotal == true ? status?.total : nil)
                return
            case "canceled":
                await removePartial(name, status: status, replace: replace, target: target)
                throw CancellationError()
            case "failed":
                if canceled { await removePartial(name, status: status, replace: replace, target: target); throw CancellationError() }
                throw EngineFailure(code: status?.code ?? "other", message: status?.error ?? "", data: nil)
            default:
                progress(status?.bytes ?? 0, status?.hasTotal == true ? status?.total : nil)
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// Stop removes the partial file, but only one this save created.
    private func removePartial(_ name: String, status: EngineData?, replace: Bool, target: EngineSpec) async {
        guard !replace, status?.destinationExists == true, status?.newNames?.contains(name) == true else { return }
        _ = try? await EngineClient.call(EngineRequest(op: "delete", spec: target, path: name))
    }

    func icon(for destination: ShareDestination) -> PlaceIcon {
        guard destination.kind != .dropboxSample else { return .kind }
        guard case .connection(let id) = destination.location, let entry = connection(id) else {
            if case .folder(let id) = destination.location { return IconPolicy.resolved(choice: PlaceIconStore.load(id), automatic: nil, kind: .files) }
            if case .local = destination.location { return IconPolicy.resolved(choice: PlaceIconStore.load(IconChoice.deviceID), automatic: nil, kind: .device) }
            return .kind
        }
        if destination.chat != nil {
            let photo = ChatIconCache.picture(connection: id, path: destination.path)
            return IconPolicy.chatAutomatic(photo: photo, title: destination.chatTitle ?? destination.folderName, kind: destination.chat?.kind ?? .group, fallback: .telegram)
        }
        let choice = PlaceIconStore.load(id)
        let account = ChatIconCache.picture(connection: id, path: "account")
        let automatic = IconPolicy.automatic(service: entry.connection.service, site: choice.site, accountPhoto: account)
        return IconPolicy.resolved(choice: choice, automatic: automatic, kind: PlaceKind(entry.connection.service))
    }

    func handOff(_ items: [ShareItem], to destination: ShareDestination) throws {
        guard destination.kind != .dropboxSample, case .connection(let id) = destination.location,
              connection(id)?.connection.service == .telegram else {
            throw EngineFailure(code: "denied", message: "", data: nil)
        }
        guard let inbox = SharedContainer.inbox else { throw EngineFailure(code: "other", message: "", data: nil) }
        var record = ShareHandoff(id: UUID(), created: Date(), destination: destination, entries: [])
        let folder = record.folder(in: inbox)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var used: Set<String> = []
        for item in items {
            guard let file = item.file else { continue }
            let name = used.contains(item.name) ? NameRules.keepBothName(original: item.name, existing: used) : item.name
            used.insert(name)
            try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(name))
            record.entries.append(ShareHandoff.Entry(file: name))
        }
        // The record last: the app only sees complete hand-offs.
        try record.write(in: inbox)
    }

    private func folderURL(_ id: UUID) -> URL? {
        if let url = granted[id] { return url }
        guard let folder = snapshot.folders.first(where: { $0.id == id }) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: folder.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
              !stale, url.startAccessingSecurityScopedResource() else { return nil }
        granted[id] = url
        return url
    }

    private func spec(_ destination: ShareDestination) throws -> EngineSpec {
        guard destination.kind != .dropboxSample else { throw EngineFailure(code: "denied", message: "", data: nil) }
        switch destination.location {
        case .local:
            guard let root = SharedContainer.localRoot else { throw EngineFailure(code: "notfound", message: "", data: nil) }
            return EngineSpec(kind: "local", root: appending(root, destination.path).path)
        case .folder(let id):
            guard let url = folderURL(id) else { throw EngineFailure(code: "denied", message: "", data: nil) }
            return EngineSpec(kind: "local", root: appending(url, destination.path).path)
        case .connection(let id):
            guard let entry = connection(id), !entry.needsApp,
                  let spec = ConnectionSpec.make(entry.connection, relative: ConnectionSpec.joined(entry.connection.startFolder, destination.path)) else {
                throw EngineFailure(code: "auth", message: "", data: nil)
            }
            return spec
        case .shareInbox:
            throw EngineFailure(code: "notfound", message: "", data: nil)
        }
    }

    private func appending(_ base: URL, _ directory: String) -> URL {
        var url = base
        for part in directory.split(separator: "/") where part != "." && part != ".." {
            url.append(path: String(part), directoryHint: .isDirectory)
        }
        return url
    }
}
