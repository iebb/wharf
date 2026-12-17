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
    func replacementDirectory(in destination: ShareDestination) -> URL?
    func save(_ item: ShareItem, as name: String, replacing approval: ShareReplacement?, to destination: ShareDestination,
              progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws
    /// Returns when committed, even if Stop raced it. Cancellation before
    /// completion leaves the item pending.
    func save(_ item: ShareItem, as name: String, replace: Bool, to destination: ShareDestination,
              progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws
    /// Stages items for Wharf to send (Telegram). Never reports them as sent.
    func handOff(_ items: [ShareItem], to destination: ShareDestination) throws
    /// The place's icon, or the kind square.
    func icon(for destination: ShareDestination) -> PlaceIcon
}

extension ShareBackend {
    // Sample backends cannot authorize destructive choices from a name alone.
    func replacementDirectory(in destination: ShareDestination) -> URL? { nil }

    func save(_ item: ShareItem, as name: String, replacing approval: ShareReplacement?, to destination: ShareDestination,
              progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws {
        try approval?.verify(name, in: replacementDirectory(in: destination))
        try await save(item, as: name, replace: approval != nil, to: destination, progress: progress)
    }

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

    private func telegramAccountID(_ id: UUID) -> Int64? {
        guard let saved = connection(id)?.connection, saved.service == .telegram,
              let account = Int64(saved.user), account > 0, String(account) == saved.user else { return nil }
        return account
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
            let telegramReady = !(snapshot.telegram[connection.id] ?? []).isEmpty && telegramAccountID(connection.id) != nil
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
        return ShareRecents.load().compactMap { recent in
            guard !recent.kind.isSampleFixture, ready.contains(FolderKeyText.key(recent.location, path: "")) else { return nil }
            guard recent.isTelegram else { return recent }
            // Recents can outlive a change of title or posting rights.
            guard case .connection(let id) = recent.location,
                  let owner = recent.chat?.accountID, owner == telegramAccountID(id),
                  let chat = snapshot.telegram[id]?.first(where: { $0.path == recent.path }), chat.kind != .forum else { return nil }
            return telegramEntries(id, in: ShareDestination(location: recent.location, path: chat.parent ?? "",
                                                            placeName: recent.placeName, kind: .telegram))
                .first { $0.destination.path == recent.path }?.destination
        }
    }

    func remember(_ destination: ShareDestination) {
        guard !destination.kind.isSampleFixture else { return }
        if case .connection(let id) = destination.location, connection(id) == nil { return }
        ShareRecents.save(ShareRecents.adding(destination, to: ShareRecents.load()))
    }

    func folders(in destination: ShareDestination) async throws -> [ShareFolderEntry] {
        guard !destination.kind.isSampleFixture else { throw EngineFailure(code: "denied", message: "", data: nil) }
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
        guard let owner = telegramAccountID(id), destination.chat == nil || destination.chat?.accountID == owner else { return [] }
        let all = snapshot.telegram[id] ?? []
        let parent: String? = destination.path.isEmpty ? nil : destination.path
        let chats = all.filter { $0.parent == parent }
        let ordered = chats.filter { $0.kind == .saved } + chats.filter { $0.kind != .saved }
        let forumTitle = all.first { $0.path == destination.path }?.title
        return ordered.map { chat in
            var child = destination
            child.path = chat.path
            child.chat = ShareDestination.Chat(kind: chat.kind, canSend: chat.canSend, accountID: owner)
            child.chatTitle = chat.kind == .topic ? forumTitle.map { "\($0) › \(chat.title)" } ?? chat.title : chat.title
            return ShareFolderEntry(destination: child, opensOnly: chat.kind == .forum)
        }
    }

    func existingNames(in destination: ShareDestination) async throws -> Set<String> {
        guard !destination.kind.isSampleFixture else { throw EngineFailure(code: "denied", message: "", data: nil) }
        guard !destination.isTelegram else { return [] }
        let items = try await EngineClient.call(EngineRequest(op: "list", spec: try spec(destination), path: "")).data?.items ?? []
        return Set(items.map(\.name))
    }

    func replacementDirectory(in destination: ShareDestination) -> URL? {
        let base: URL?
        switch destination.location {
        case .local: base = SharedContainer.localRoot
        case .folder(let id): base = folderURL(id)
        case .connection, .shareInbox: return nil
        }
        func validFolder(_ url: URL) -> Bool {
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .volumeIsLocalKey]) else { return false }
            return values.isDirectory == true && values.isSymbolicLink == false && values.volumeIsLocal == true
        }
        guard var directory = base, validFolder(directory) else { return nil }
        if destination.path.isEmpty { return directory }
        for part in destination.path.split(separator: "/", omittingEmptySubsequences: false) {
            guard NameRules.problem(for: String(part)) == nil else { return nil }
            directory.append(path: String(part), directoryHint: .isDirectory)
            guard validFolder(directory) else { return nil }
        }
        return directory
    }

    func save(_ item: ShareItem, as name: String, replace: Bool, to destination: ShareDestination,
              progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws {
        guard !replace else { throw ShareReplacement.Changed() }
        try await save(item, as: name, replacing: nil, to: destination, progress: progress)
    }

    func save(_ item: ShareItem, as name: String, replacing approval: ShareReplacement?, to destination: ShareDestination,
              progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws {
        guard let file = item.file, !destination.isTelegram, NameRules.problem(for: name) == nil else {
            throw EngineFailure(code: "other", message: "", data: nil)
        }
        let target = try spec(destination)
        if let approval, replacementDirectory(in: destination) != approval.directory { throw ShareReplacement.Changed() }
        try await Self.transfer(file, as: name, replacing: approval, to: target, progress: progress, call: EngineClient.call)
    }

    static func transfer(_ file: URL, as name: String, replacing approval: ShareReplacement?, to target: EngineSpec,
                         progress: @MainActor (Int64, Int64?) -> Void,
                         call: @MainActor (EngineRequest) async throws -> EngineResponse) async throws {
        // Final validation is per write, after all conflict sheets and any
        // earlier copies. No suspension before dispatching the engine request.
        if let approval {
            guard target.kind == "local", target.root.utf8.elementsEqual(approval.directory.path.utf8) else {
                throw ShareReplacement.Changed()
            }
            try approval.verify(name, in: approval.directory)
        }
        try Task.checkCancellation()
        let source = EngineSpec(kind: "local", root: file.deletingLastPathComponent().path)
        let started = try await call(EngineRequest(op: "transferStart", action: "copy", src: source, dst: target,
                                                  srcPath: file.lastPathComponent, dstPath: name, replace: approval != nil))
        guard let id = started.data?.id else { throw EngineFailure(code: "save-unconfirmed", message: "", data: nil) }
        var canceled = false
        while true {
            if Task.isCancelled && !canceled {
                canceled = true
                _ = try? await call(EngineRequest(op: "transferCancel", id: id))
            }
            // Losing a poll after dispatch is not proof the copy failed.
            guard let status = try? await call(EngineRequest(op: "transferStatus", id: id)).data,
                  let state = status.state else { throw EngineFailure(code: "save-unconfirmed", message: "", data: nil) }
            switch state {
            case "completed":
                // Stop is only a request. Neither destinationExists nor a
                // directory diff proves that the final name belongs to us.
                progress(status.bytes ?? 0, status.hasTotal == true ? status.total : nil)
                return
            case "canceled":
                throw CancellationError()
            case "failed":
                if canceled { throw CancellationError() }
                throw EngineFailure(code: status.code ?? "other", message: status.error ?? "", data: nil)
            case "waiting", "copying", "moving":
                progress(status.bytes ?? 0, status.hasTotal == true ? status.total : nil)
            default:
                throw EngineFailure(code: "save-unconfirmed", message: "", data: nil)
            }
            if canceled {
                // A canceled task's sleep throws immediately. Keep polling
                // at the usual interval until the engine settles.
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { continuation.resume() }
                }
            } else {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func icon(for destination: ShareDestination) -> PlaceIcon {
        guard !destination.kind.isSampleFixture else { return .kind }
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
        guard !destination.kind.isSampleFixture, case .connection(let id) = destination.location,
              let owner = destination.chat?.accountID, owner == telegramAccountID(id), destination.canSendFiles,
              let chat = snapshot.telegram[id]?.first(where: { $0.path == destination.path }),
              chat.kind != .forum, chat.canSend != false else {
            throw EngineFailure(code: "denied", message: "", data: nil)
        }
        guard let inbox = SharedContainer.inbox else { throw EngineFailure(code: "other", message: "", data: nil) }
        try Self.stage(items, to: destination, in: inbox)
    }

    static func stage(_ items: [ShareItem], to destination: ShareDestination, in inbox: URL) throws {
        guard destination.canSendFiles, !items.isEmpty else {
            throw EngineFailure(code: "denied", message: "", data: nil)
        }
        var record = ShareHandoff(id: UUID(), created: Date(), destination: destination, entries: [])
        let folder = record.folder(in: inbox)
        try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        do {
            var used: Set<String> = []
            for item in items {
                guard let file = item.file, file.isFileURL, NameRules.problem(for: item.name) == nil,
                      try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw EngineFailure(code: "other", message: "", data: nil)
                }
                let name = used.contains(item.name) ? NameRules.keepBothName(original: item.name, existing: used) : item.name
                used.insert(name)
                try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(name))
                record.entries.append(ShareHandoff.Entry(file: name))
            }
            // The record last: the app only sees complete hand-offs.
            try record.write(in: inbox)
        } catch {
            // Only this unpublished UUID directory; the inputs remain available for retry.
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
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
        guard !destination.kind.isSampleFixture else { throw EngineFailure(code: "denied", message: "", data: nil) }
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
