import Foundation

// Save to Wharf (design rev. 2 §7, copy check): what the sheet saves, where,
// and how far it got. No UI here so the rules can be unit tested.

/// One provider. A nil file is an explicit intake failure, never a save or send candidate.
struct ShareItem: Identifiable, Equatable {
    enum Kind: Equatable { case image, video, audio, pdf, other }
    var id = UUID()
    var name: String
    var size: Int64?
    var file: URL?
    var kind: Kind

    static func kind(for name: String) -> Kind {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "tif", "tiff", "webp", "dng", "raw": .image
        case "mov", "mp4", "m4v", "avi", "mkv", "3gp": .video
        case "mp3", "m4a", "aac", "wav", "flac", "aiff", "ogg", "opus": .audio
        case "pdf": .pdf
        default: .other
        }
    }
}

/// Where the sheet saves. Remembered as the last and recent destinations.
struct ShareDestination: Codable, Hashable, Identifiable {
    struct Chat: Codable, Hashable {
        var kind: TelegramDestination.Kind
        /// Nil when the posting right isn't known; then Send stays enabled.
        var canSend: Bool?
        /// The Telegram user who chose this chat. Older handoffs and recents
        /// have no owner; never infer one from a reused connection UUID.
        var accountID: Int64?
    }

    var location: LocationRef
    /// The folder inside the location, or the Telegram route of the chat.
    var path: String
    /// The location's name: "On My iPhone", a picked folder, a connection.
    var placeName: String
    var kind: PlaceKind
    /// Absent on legacy recents. Never infer a binding from a reused place ID.
    var rootBinding: Data?
    /// Files choices and device subfolders require evidence captured while browsing.
    var pickedDirectory: PickedDirectoryBinding?
    /// Display only, rebuilt from the bound connection rather than copied to recents.
    var startFolder: String?
    enum CodingKeys: String, CodingKey {
        case location, path, placeName, kind, rootBinding, pickedDirectory, folders, chat, chatTitle
    }
    /// Folder names from the location's top level to the destination.
    var folders: [String] = []
    var chat: Chat?
    /// The chat's title; for a topic, "Group › Topic".
    var chatTitle: String?

    var id: String { FolderKeyText.key(location, path: path) }
    var isTelegram: Bool { chat != nil }
    var isTopLevel: Bool { chat == nil && folders.isEmpty }
    /// The name the sheet shows: the folder, the chat, or the location.
    var folderName: String { chatTitle ?? folders.last ?? placeName }
    var isKnownReadOnly: Bool { chat?.canSend == false }
    var canSendFiles: Bool { isTelegram && !isKnownReadOnly && chat?.kind != .forum && !path.isEmpty }

    static func top(_ location: LocationRef, placeName: String, kind: PlaceKind) -> ShareDestination {
        ShareDestination(location: location, path: "", placeName: placeName, kind: kind)
    }
}

enum FolderKeyText {
    static func key(_ location: LocationRef, path: String) -> String {
        let owner: String
        switch location {
        case .local: owner = "local"
        case .connection(let id): owner = "connection:" + id.uuidString
        case .folder(let id): owner = "folder:" + id.uuidString
        case .shareInbox: owner = "share-inbox"
        }
        return owner + "|" + path
    }
}

/// The last three destinations used from the share sheet; the first is the
/// one the sheet starts with.
enum ShareRecents {
    static let limit = 3
    static let fileName = "share-recents.json"

    static func adding(_ destination: ShareDestination, to recents: [ShareDestination]) -> [ShareDestination] {
        Array(([destination] + recents.filter { $0.id != destination.id }).prefix(limit))
    }

    /// Only a missing file means first use. An unreadable or newer history
    /// must not switch the destination to the device or be overwritten.
    static func load(from file: URL? = SharedContainer.url?.appendingPathComponent(fileName)) -> [ShareDestination]? {
        guard let file else { return nil }
        do {
            return try JSONDecoder().decode([ShareDestination].self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        } catch {
            return nil
        }
    }
    static func save(_ recents: [ShareDestination]) { SharedContainer.write(recents, name: fileName) }
}

/// Each item's state in the sheet.
enum ShareItemStatus: Equatable {
    case queued
    case saving(done: Int64, total: Int64?)
    case saved
    case skipped
    case unreadable
    /// The mapped reason, e.g. "Connection Timed Out".
    case failed(String)
    /// A Telegram send Wharf couldn't confirm. Never retried, so nothing is
    /// posted twice.
    case unconfirmed
    /// The copy started but its final state could not be read. Do not repeat it.
    case saveUnconfirmed
    /// Staged for Wharf to finish (Telegram sends).
    case handedOff
}

/// Save, Stop, Try Again: the sheet's state machine.
struct ShareSession: Equatable {
    enum Phase: Equatable { case ready, saving, saved, partlyFailed, continuing }

    let itemIDs: [UUID]
    private(set) var status: [UUID: ShareItemStatus]
    private(set) var phase: Phase = .ready
    struct Receipt: Equatable {
        let name: String
        let destination: ShareDestination
    }
    private(set) var receipts: [UUID: Receipt] = [:]
    /// The items this Save or Try Again works through, in order.
    private(set) var run: [UUID] = []

    init(itemIDs: [UUID], unreadable: Set<UUID> = []) {
        self.itemIDs = itemIDs
        status = Dictionary(uniqueKeysWithValues: itemIDs.map { ($0, unreadable.contains($0) ? .unreadable : .queued) })
    }

    func status(_ id: UUID) -> ShareItemStatus { status[id] ?? .queued }

    /// What Save or Try Again would send: queued and failed items. Saved
    /// items are never sent again, nor unconfirmed Telegram sends.
    var pending: [UUID] {
        itemIDs.filter {
            switch status($0) {
            case .queued, .failed: true
            default: false
            }
        }
    }

    var unreadableCount: Int { status.values.filter { $0 == .unreadable }.count }
    var skippedCount: Int { itemIDs.filter { status($0) == .skipped }.count }
    var savedCount: Int { itemIDs.filter { status($0) == .saved }.count }
    var retryable: [UUID] { itemIDs.filter { if case .failed = status($0) { return true }; return false } }
    var unconfirmed: [UUID] { itemIDs.filter { status($0) == .unconfirmed } }
    var uncertainSaveCount: Int { status.values.filter { $0 == .saveUnconfirmed }.count }
    var notSavedCount: Int { retryable.count + unconfirmed.count + uncertainSaveCount }
    /// Hidden when only unconfirmed sends are left.
    var showsTryAgain: Bool { phase == .partlyFailed && !retryable.isEmpty }

    /// 1-based position of the item being saved in this run ("Saving 2 of 3…").
    var progress: (index: Int, count: Int)? {
        guard phase == .saving else { return nil }
        let current = run.firstIndex { if case .saving = status($0) { return true }; return false }
            ?? run.firstIndex { status($0) == .queued }
            ?? max(0, run.count - 1)
        return (current + 1, run.count)
    }

    /// Starts Save or Try Again; returns the items to send, in order.
    mutating func begin(_ ids: [UUID]? = nil) -> [UUID] {
        let pending = self.pending
        run = ids.map { $0.filter(pending.contains) } ?? pending
        for id in run { status[id] = .queued }
        phase = run.isEmpty ? phase : .saving
        return run
    }

    mutating func started(_ id: UUID) { guard phase == .saving else { return }; status[id] = .saving(done: 0, total: nil) }

    mutating func progressed(_ id: UUID, done: Int64, total: Int64?) {
        guard phase == .saving, case .saving = status(id) else { return }
        status[id] = .saving(done: done, total: total)
    }

    mutating func skipped(_ id: UUID) { status[id] = .skipped }
    mutating func finished(_ id: UUID, receipt: Receipt? = nil) {
        status[id] = .saved
        receipts[id] = receipt
    }
    mutating func failed(_ id: UUID, reason: String) { status[id] = .failed(reason) }
    mutating func couldNotConfirm(_ id: UUID) { status[id] = .unconfirmed }
    mutating func couldNotConfirmSave(_ id: UUID) { status[id] = .saveUnconfirmed }

    /// Reconcile Stop after the engine reports its terminal state. Completed
    /// and skipped rows are never queued again, even on the last item.
    mutating func stop() {
        for id in itemIDs { if case .saving = status(id) { status[id] = .queued } }
        if status.values.contains(.queued) {
            run = []
            phase = .ready
        } else {
            complete()
        }
    }

    /// After the last item of a run.
    mutating func complete() {
        run = []
        phase = notSavedCount > 0 ? .partlyFailed : .saved
    }

    /// The items were staged for Wharf to send.
    mutating func handOff(_ ids: [UUID]) {
        guard !ids.isEmpty, ids == pending else { return }
        for id in ids { status[id] = .handedOff }
        run = []
        phase = .continuing
    }
}

/// Copy (design rev. 2 §8 with Camo's changes).
enum ShareText {
    static func itemsHeader(_ count: Int) -> String {
        count == 1 ? String(localized: "1 Item") : String(localized: "\(count) Items")
    }

    static func moreItems(_ count: Int) -> String { String(localized: "\(count) More Items") }

    /// For display only: a zero-width break opportunity after each dot, so a
    /// wrapped host name ("photos.example.net") breaks at its dots, not inside
    /// a word ("photos.exam-/ple.net"). Spoken text keeps the plain string.
    static func breakingAtDots(_ text: String) -> String {
        text.replacingOccurrences(of: ".", with: ".\u{200B}")
    }

    static func saving(_ index: Int, of count: Int) -> String { String(localized: "Saving \(index) of \(count)…") }

    static func savedTitle(_ destination: ShareDestination) -> String {
        destination.isTelegram
            ? String(localized: "Sent to “\(destination.folderName)”")
            : String(localized: "Saved to “\(destination.folderName)”")
    }

    /// Keep the configured starting folder visible even at a connection's top level.
    static func savedDetail(count: Int, destination: ShareDestination) -> String {
        if destination.isTelegram || (destination.isTopLevel && destination.startFolder == nil) {
            return count == 1 ? String(localized: "1 item") : String(localized: "\(count) items")
        }
        let place = destination.startFolder == nil ? destination.placeName : breadcrumb(destination)
        return count == 1 ? String(localized: "1 item in \(place)") : String(localized: "\(count) items in \(place)")
    }

    static func intakeNotice(unreadable: Int, total: Int) -> String {
        let included = total - unreadable
        return included == 1
            ? String(localized: "Wharf couldn’t read \(unreadable) of \(total) items. Only the other item is included.")
            : String(localized: "Wharf couldn’t read \(unreadable) of \(total) items. Only the other \(included) are included.")
    }

    static func resultCounts(_ session: ShareSession) -> String {
        if session.skippedCount == session.itemIDs.count {
            return session.skippedCount == 1 ? String(localized: "Item skipped.") : String(localized: "All items skipped.")
        }
        var parts: [String] = []
        if session.savedCount > 0 { parts.append(String(localized: "\(session.savedCount) saved")) }
        if session.skippedCount > 0 { parts.append(String(localized: "\(session.skippedCount) skipped")) }
        if !session.retryable.isEmpty { parts.append(String(localized: "\(session.retryable.count) failed")) }
        if session.unreadableCount > 0 { parts.append(String(localized: "\(session.unreadableCount) couldn’t be read")) }
        return parts.joined(separator: ", ") + "."
    }

    static func savedRow(_ receipt: ShareSession.Receipt, original: String) -> String {
        let target = receipt.destination
        let folder = target.startFolder == nil ? target.folderName : breadcrumb(target)
        if receipt.name != original { return String(localized: "Saved as “\(receipt.name)” in “\(folder)”") }
        return target.startFolder == nil ? savedTitle(target) : String(localized: "Saved to “\(folder)”")
    }

    /// The note under the items once some couldn't be saved or sent.
    static func failureNote(failed: Int, saved: Int, destination: ShareDestination, unconfirmedName: String? = nil) -> String {
        let telegram = destination.isTelegram
        let folder = destination.folderName
        if let unconfirmedName, failed == 1 {
            return String(localized: "Wharf couldn't confirm whether “\(unconfirmedName)” was sent. Check the chat before trying again.")
        }
        if saved == 0 {
            return telegram ? String(localized: "Couldn't send these items.") : String(localized: "Couldn't save these items.")
        }
        if telegram {
            return failed == 1
                ? String(localized: "1 item couldn't be sent. The others were sent to “\(folder)”.")
                : String(localized: "\(failed) items couldn't be sent. The others were sent to “\(folder)”.")
        }
        return failed == 1
            ? String(localized: "1 item couldn't be saved. The others are in “\(folder)”.")
            : String(localized: "\(failed) items couldn't be saved. The others are in “\(folder)”.")
    }

    /// The note under Save To, when relevant.
    static func destinationNote(_ destination: ShareDestination) -> String? {
        guard let chat = destination.chat else { return nil }
        if chat.kind == .forum { return String(localized: "Choose a topic to send files.") }
        if chat.canSend == false { return String(localized: "You can't send files to this chat.") }
        if chat.kind == .saved { return String(localized: "You'll confirm before sending.") }
        return String(localized: "People who can read this chat can access these files. You'll confirm before sending.")
    }

    /// "Home NAS › Family › Photos"; for Telegram "Telegram · Group".
    static func breadcrumb(_ destination: ShareDestination) -> String {
        if let chat = destination.chat {
            var parts = [destination.placeName, chatKindLabel(chat.kind)]
            if chat.canSend == false { parts.append(String(localized: "Read Only")) }
            return parts.joined(separator: " · ")
        }
        return ([destination.placeName, destination.startFolder].compactMap { $0 } + destination.folders).joined(separator: " › ")
    }

    static func destinationDetail(_ destination: ShareDestination) -> String? {
        destination.isTopLevel ? destination.startFolder : breadcrumb(destination)
    }

    static func destinationLabel(_ destination: ShareDestination) -> String {
        if let detail = destinationDetail(destination) {
            return String(localized: "Save To, \(destination.folderName), \(detail)")
        }
        return String(localized: "Save To, \(destination.folderName)")
    }

    static func chatKindLabel(_ kind: TelegramDestination.Kind) -> String {
        switch kind {
        case .saved: String(localized: "Only you")
        case .chat: String(localized: "Chat")
        case .bot: String(localized: "Bot")
        case .group: String(localized: "Group")
        case .forum: String(localized: "Group · Topics")
        case .channel: String(localized: "Channel")
        case .topic: String(localized: "Topic")
        }
    }

    /// A failed save's row detail, from the engine's code.
    static func failureReason(code: String) -> String {
        switch code {
        case "timeout": String(localized: "Connection Timed Out")
        case "denied", "access-denied": String(localized: "Access Denied")
        case "auth": String(localized: "Can't Sign In")
        case "offline": String(localized: "You're Offline")
        case "notfound": String(localized: "Folder Not Found")
        case "disk-full": String(localized: "Not Enough Space")
        case "fingerprint", "fingerprint-changed": String(localized: "Check Server Identity")
        default: String(localized: "Couldn't Save")
        }
    }
}

/// The Telegram send confirmation, shared with the destination picker so
/// both read the same (Telegram §5).
enum TelegramSendText {
    static func title(names: [String], chat: String) -> String {
        names.count == 1
            ? String(localized: "Send “\(names.first ?? "")” to “\(chat)”?")
            : String(localized: "Send \(names.count) Files to “\(chat)”?")
    }

    static func button(count: Int) -> String {
        count == 1 ? String(localized: "Send File") : String(localized: "Send \(count) Files")
    }

    static func message(savedMessages: Bool, chat: String) -> String {
        savedMessages
            ? String(localized: "This sends the selected files to Saved Messages in your Telegram account.")
            : String(localized: "This sends the selected files as documents in “\(chat)”. People who can read this chat can access them.")
    }
}

/// Telegram sends Save to Wharf leaves for the app (the extension never runs
/// Telegram). One JSON record per hand-off beside its folder of files.
struct ShareHandoff: Codable, Identifiable, Equatable {
    struct Entry: Codable, Equatable {
        /// File name inside the hand-off folder.
        var file: String
        /// Consumed before dispatch or a terminal stop. Never replay either.
        var started = false
        /// Evidence of a definite pre-send stop. Legacy started entries without
        /// this evidence may already have sent, even if the account changed.
        var stopCode: String?
        /// Clear Finished dismissed this definite stop, not its staged source.
        var stopCleared: Bool?
    }

    var id: UUID
    var created: Date
    var destination: ShareDestination
    var entries: [Entry]

    static func records(in inbox: URL) -> [ShareHandoff] {
        let files = (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { url in
            (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(ShareHandoff.self, from: $0) }
        }.sorted { $0.created < $1.created }
    }

    func folder(in inbox: URL) -> URL { inbox.appendingPathComponent(id.uuidString, isDirectory: true) }
    func recordURL(in inbox: URL) -> URL { inbox.appendingPathComponent(id.uuidString + ".json") }

    func write(in inbox: URL) throws {
        try JSONEncoder().encode(self).write(to: recordURL(in: inbox), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
