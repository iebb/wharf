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
    func initialDestination() -> ShareDestination?
    func currentChoice(_ destination: ShareDestination) -> ShareDestination?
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

    func currentChoice(_ destination: ShareDestination) -> ShareDestination? { destination }

    /// The sheet's first destination: the last one used, else On My iPhone.
    func initialDestination() -> ShareDestination? {
        recents().first ?? ShareDestination.top(.local, placeName: deviceName, kind: .device)
    }
}

/// Save to Wharf's real backend: the Go engine in-process for On My iPhone,
/// picked folders and storage connections; Telegram is handed to the app.
@MainActor
final class EngineShareBackend: ShareBackend {
    private var snapshot: SharedPlaces
    private let loadPlaces: @Sendable () -> SharedPlaces
    private let readRecents: () -> [ShareDestination]?
    private let writeRecents: ([ShareDestination]) -> Void
    private let call: @MainActor (EngineRequest) async throws -> EngineResponse
    private let resolveFolder: (PickedFolder) -> URL?
    private let localRoot: URL?
    private var granted: [Data: URL] = [:]
    let deviceName: String

    convenience init(deviceName: String, snapshot: SharedPlaces) {
        self.init(deviceName: deviceName, loadPlaces: { snapshot })
    }

    init(deviceName: String, loadPlaces: @escaping @Sendable () -> SharedPlaces = SharedPlaces.load,
         readRecents: @escaping () -> [ShareDestination]? = { ShareRecents.load() },
         writeRecents: @escaping ([ShareDestination]) -> Void = ShareRecents.save,
         localRoot: URL? = SharedContainer.localRoot,
         resolveFolder: @escaping (PickedFolder) -> URL? = EngineShareBackend.openFolder,
         call: @escaping @MainActor (EngineRequest) async throws -> EngineResponse = EngineClient.call) {
        self.deviceName = deviceName
        self.loadPlaces = loadPlaces
        self.snapshot = loadPlaces()
        self.readRecents = readRecents
        self.writeRecents = writeRecents
        self.localRoot = localRoot
        self.resolveFolder = resolveFolder
        self.call = call
    }

    private func connection(_ id: UUID) -> SharedPlaces.Entry? {
        snapshot.connections.first { $0.connection.id == id && $0.connection.service.isWritableDestination }
    }

    private func telegramAccountID(_ id: UUID) -> Int64? {
        guard let saved = connection(id)?.connection, saved.service == .telegram,
              let account = Int64(saved.user), account > 0, String(account) == saved.user else { return nil }
        return account
    }

    func places() -> SharePlaceList { places(bindingRoots: true) }

    private func places(bindingRoots: Bool) -> SharePlaceList {
        snapshot = loadPlaces()
        var list = SharePlaceList()
        var device = SharePlace(destination: .top(.local, placeName: deviceName, kind: .device))
        if localRoot == nil { device.unavailable = String(localized: "Open Wharf to Sign In") }
        list.locations.append(device)
        for folder in snapshot.folders {
            var place = SharePlace(destination: snapshot.destination(for: folder), detail: String(localized: "From Files"))
            // Bind even a top-level choice when presented. Refreshing a recent
            // must never learn a replacement root or probe unrelated directories.
            if bindingRoots {
                if let grant = place.destination.rootBinding, let url = folderURL(folder, grant: grant),
                   let binding = PickedDirectoryBinding.capture(root: url, directory: "", grant: grant) {
                    place.destination.pickedDirectory = binding
                } else { place.unavailable = String(localized: "Access Needed") }
            }
            list.locations.append(place)
        }
        for entry in snapshot.connections where entry.connection.service.isWritableDestination {
            let connection = entry.connection
            var place = SharePlace(destination: snapshot.destination(for: connection), detail: PlaceText.connectionDetail(connection))
            let telegramReady = !(snapshot.telegram[connection.id] ?? []).isEmpty && telegramAccountID(connection.id) != nil
            if connection.service == .telegram ? !telegramReady : entry.needsApp {
                place.unavailable = String(localized: "Open Wharf to Sign In")
            }
            list.connections.append(place)
        }
        return list
    }

    func initialDestination() -> ShareDestination? {
        guard let history = readRecents() else { return nil }
        guard let last = history.first else { return .top(.local, placeName: deviceName, kind: .device) }
        // A lost default must not silently select the second recent or the device.
        return currentChoice(last)
    }

    func currentChoice(_ destination: ShareDestination) -> ShareDestination? {
        current(destination, in: places(bindingRoots: false))
    }

    func recents() -> [ShareDestination] {
        let available = places(bindingRoots: false)
        return (readRecents() ?? []).compactMap { current($0, in: available) }
    }

    private func current(_ recent: ShareDestination, in places: SharePlaceList) -> ShareDestination? {
        guard let place = (places.locations + places.connections).first(where: { $0.destination.location == recent.location }),
              place.unavailable == nil, recent.kind == place.destination.kind else { return nil }
        guard recent.isTelegram else {
            var target = recent
            target.startFolder = place.destination.startFolder
            guard target.belongs(to: place.destination) else { return nil }
            if target.pickedDirectory != nil, (try? directorySpec(for: target)) == nil { return nil }
            return target
        }
        // Recents can outlive a change of title or posting rights.
        guard case .connection(let id) = recent.location,
              let owner = recent.chat?.accountID, owner == telegramAccountID(id),
              let chat = snapshot.telegram[id]?.first(where: { $0.path == recent.path }), chat.kind != .forum else { return nil }
        var parent = place.destination
        parent.path = chat.parent ?? ""
        return telegramEntries(id, in: parent).first { $0.destination.path == recent.path }?.destination
    }

    func remember(_ destination: ShareDestination) {
        let available = places(bindingRoots: false)
        guard let target = current(destination, in: available), let history = readRecents() else { return }
        // Filter stale rows when shown, not when saving another destination.
        writeRecents(ShareRecents.adding(target, to: history))
    }

    func folders(in destination: ShareDestination) async throws -> [ShareFolderEntry] {
        guard !destination.kind.isSampleFixture else { throw EngineFailure(code: "denied", message: "", data: nil) }
        if case .connection(let id) = destination.location, destination.kind == .telegram {
            snapshot = loadPlaces()
            return telegramEntries(id, in: destination)
        }
        let items = try await call(EngineRequest(op: "list", spec: try spec(destination), path: "")).data?.items ?? []
        // Bind the rows being presented, not whatever is at their paths when
        // Save Here is tapped. The parent can also change during the listing.
        let root: URL?
        switch destination.location {
        case .local, .folder: root = try directorySpec(for: destination).root
        case .connection, .shareInbox: root = nil
        }
        return items.filter(\.isDir)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .compactMap { item in
                var child = destination
                child.path = ConnectionSpec.joined(destination.path, item.name)
                child.folders.append(item.name)
                if let root {
                    guard NameRules.problem(for: item.name) == nil, let grant = child.directoryGrant,
                          let binding = PickedDirectoryBinding.capture(root: root, directory: child.path, grant: grant) else { return nil }
                    child.pickedDirectory = binding
                }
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
        let items = try await call(EngineRequest(op: "list", spec: try spec(destination), path: "")).data?.items ?? []
        return Set(items.map(\.name))
    }

    func replacementDirectory(in destination: ShareDestination) -> URL? {
        let base: URL?
        switch destination.location {
        case .local, .folder: base = try? directorySpec(for: destination).root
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
        try await Self.transfer(file, as: name, replacing: approval, to: target, progress: progress, call: call)
    }

    static func transfer(_ file: URL, as name: String, replacing approval: ShareReplacement?, to target: EngineSpec,
                         progress: @MainActor (Int64, Int64?) -> Void,
                         call: @MainActor (EngineRequest) async throws -> EngineResponse) async throws {
        // Validate each write here and pass the original approval through
        // the asynchronous queue to native transfer admission.
        if let approval {
            guard target.kind == "local", target.root.utf8.elementsEqual(approval.directory.path.utf8) else {
                throw ShareReplacement.Changed()
            }
            try approval.verify(name, in: approval.directory)
        }
        try Task.checkCancellation()
        let source = EngineSpec(kind: "local", root: file.deletingLastPathComponent().path)
        let started: EngineResponse
        do {
            started = try await call(EngineRequest(op: "transferStart", action: "copy", src: source, dst: target,
                                                   srcPath: file.lastPathComponent, dstPath: name, replace: approval != nil,
                                                   expectedReplacementFile: approval?.localFile))
        } catch let failure as EngineFailure where approval != nil && failure.code == "changed" {
            throw ShareReplacement.Changed()
        }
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
        // Rebuild from the latest positive account, chat and posting rights,
        // not just a matching route in the snapshot used for confirmation.
        guard case .connection = destination.location, destination.kind == .telegram,
              destination.canSendFiles, currentChoice(destination) == destination else {
            throw EngineFailure(code: "denied", message: "", data: nil)
        }
        guard let inbox = SharedContainer.inbox else { throw EngineFailure(code: "other", message: "", data: nil) }
        try Self.stage(items, to: destination, in: inbox)
    }

    static func stage(_ items: [ShareItem], to destination: ShareDestination, in inbox: URL) throws {
        guard case .connection = destination.location, destination.kind == .telegram,
              let owner = destination.chat?.accountID, owner > 0, destination.canSendFiles, !items.isEmpty else {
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

    nonisolated private static func openFolder(_ folder: PickedFolder) -> URL? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: folder.bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
              !stale, url.startAccessingSecurityScopedResource() else { return nil }
        return url
    }

    /// A relink can publish the same bookmark with a new authorization revision.
    private func folderURL(_ folder: PickedFolder, grant: Data) -> URL? {
        if let url = granted[grant] { return url }
        guard let url = resolveFolder(folder), url.isFileURL else { return nil }
        granted[grant] = url
        return url
    }

    private func directorySpec(for destination: ShareDestination) throws -> (root: URL, spec: EngineSpec) {
        let url: URL
        switch destination.location {
        case .local:
            guard let localRoot, destination.belongs(to: .top(.local, placeName: deviceName, kind: .device)) else {
                throw ShareDestinationChanged()
            }
            // The fixed device root is also valid for older top-level recents.
            if destination.path.isEmpty { return (localRoot, EngineSpec(kind: "local", root: localRoot.path)) }
            url = localRoot
        case .folder(let id):
            snapshot = loadPlaces()
            guard let folder = snapshot.folders.first(where: { $0.id == id }),
                  destination.belongs(to: snapshot.destination(for: folder)), let grant = destination.rootBinding,
                  let resolved = folderURL(folder, grant: grant) else { throw ShareDestinationChanged() }
            url = resolved
        case .connection, .shareInbox: throw ShareDestinationChanged()
        }
        guard let selected = destination.pickedDirectory, let grant = destination.directoryGrant else {
            throw ShareDestinationChanged()
        }
        let proof = PickedDirectoryProof(root: url, directory: destination.path, grant: grant,
                                         selected: selected, failure: ShareDestinationChanged())
        var target = EngineSpec(kind: "local", root: appending(url, destination.path).path, pickedDestination: proof)
        try proof.verify(target)
        if case .folder(let id) = destination.location {
            target.pickedDestination?.publishedFolder = (id, loadPlaces)
        }
        return (url, target)
    }

    private func spec(_ destination: ShareDestination) throws -> EngineSpec {
        guard !destination.kind.isSampleFixture else { throw EngineFailure(code: "denied", message: "", data: nil) }
        switch destination.location {
        case .local, .folder:
            return try directorySpec(for: destination).spec
        case .connection(let id):
            snapshot = loadPlaces()
            guard let entry = connection(id), !entry.needsApp,
                  destination.belongs(to: snapshot.destination(for: entry.connection)) else { throw ShareDestinationChanged() }
            guard let spec = ConnectionSpec.make(entry.connection, relative: ConnectionSpec.joined(entry.connection.startFolder, destination.path)) else {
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
