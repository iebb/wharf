import SwiftUI
import WharfTelegram

struct TransferPlan: Identifiable {
    let id = UUID()
    let action: String
    let name: String
    let source: LocationRef
    let sourceDirectory: String
    var additionalNames: [String] = []
    var sourcePaths: [String: String] = [:]
    /// Maps unique lookup keys to their exact filenames (e.g. duplicate Telegram names).
    var sourceFileNames: [String: String] = [:]
    var retryDirectory: String? = nil
    var retryName: String? = nil
    var intent: TransferIntent? = nil
    var googleDrivePDF = false
    var retryJob: TransferJob?
    var telegramDownloadSession: TelegramBrowseSession?
    /// Key by the opaque source path, never the destination or display name.
    var telegramMusic: [String: TelegramMusicDownload.Source] = [:]
    /// Ephemeral selection proof from the file browser. Never part of a transfer or retry.
    var playlistTrack: LocalPlaylistTrack? = nil
    var pendingPlaylistSource: FilePlaylistSource.Selection? = nil
    var names: [String] { [name] + additionalNames }
    /// Local identities selected in FolderView, not transferable to a later picker.
    var moveSelection: [String: DownloadFileIdentity]?
    private var hasCompleteSelection: Bool { moveSelection.map { $0.count == 1 + additionalNames.count } ?? true }

    /// Every file in a plan shares both endpoints. A remote source therefore
    /// needs no destination lookup at all, even for a mixed selection.
    func moveUnavailable(at destination: LocationRef?) -> Bool {
        guard action == "move" else { return false }
        return !source.canVerifyMove(to: destination ?? .local) || !hasCompleteSelection
    }

    /// Validate every pending source before dispatching even the first choice.
    /// Retry has a separate, persisted version checked by canStartRetry.
    @MainActor func moveSelectionIsCurrent(_ pending: [File], in model: AppModel) -> Bool {
        guard action == "move", let moveSelection else { return true }
        guard let folder = model.localTransferFolder(source, directory: sourceDirectory) else { return false }
        return pending.allSatisfy { file in
            guard let expected = moveSelection[file.name] else { return false }
            return DownloadDestination.version(at: folder.appending(path: file.name, directoryHint: .notDirectory))?.identity == expected
        }
    }

    /// Only an explicit tap may start a fresh Copy picker. No old destination,
    /// conflict approval or retry authorization is carried over.
    func explicitCopyPlan() -> TransferPlan? {
        guard action == "move", retryJob == nil, source != .shareInbox, hasCompleteSelection else { return nil }
        return TransferPlan(action: "copy", name: name, source: source, sourceDirectory: sourceDirectory,
                            additionalNames: additionalNames, sourcePaths: sourcePaths)
    }

    struct File: Equatable {
        let name: String
        let path: String?
        let suggestedName: String
    }

    var files: [File] {
        names.enumerated().map { index, key in
            let actualName = intent == .download ? sourceFileNames[key] ?? key : key
            return File(name: actualName, path: sourcePaths[key],
                        suggestedName: googleDrivePDF ? GoogleDriveSample.pdfName(actualName) : (index == 0 ? retryName ?? actualName : actualName))
        }
    }

    static func googleDriveFile(_ item: EngineItem, source: LocationRef, directory: String, pdf: Bool) -> Self {
        TransferPlan(action: "copy", name: item.name, source: source, sourceDirectory: directory,
                     sourcePaths: [item.name: item.path], intent: .download, googleDrivePDF: pdf)
    }

    @MainActor private func hasCurrentRoute(in model: AppModel) -> Bool {
        (telegramDownloadSession.map { $0 == model.telegramBrowseSession(source) } ?? true) &&
            model.allowsFolderRoute(source) && (!model.isSampleFixture(source) || (intent == .download && action == "copy"))
    }

    @MainActor func hasCurrentSource(in model: AppModel) -> Bool {
        hasCurrentRoute(in: model) && (retryJob.map { model.canStartRetry($0) } ?? true)
    }

    /// Presentation only. Reserving this retry disables every start, including
    /// our own; it must not tear down our disabled picker and discard the reply.
    @MainActor func canPresentPicker(in model: AppModel, sourceRevision: UUID?, pendingRetry: TransferJob.Attempt?) -> Bool {
        guard sourceRevision == model.placeRevisions[source], hasCurrentRoute(in: model) else { return false }
        guard let retryJob else { return true }
        guard pendingRetry == retryJob.attempt else { return model.canStartRetry(retryJob) }
        return !model.isTelegramDownload(retryJob) || model.matchesTelegramDownloadOwner(retryJob)
    }

    /// A byte budget is useful when making a new name, not proof that an
    /// existing one is invalid. Only refit a confirmed naming failure or a
    /// recognizable, overlong Keep Both proposal from an older app.
    private static func retrySuggestion(_ job: TransferJob) -> String {
        let saved = job.destinationName
        guard saved.utf8.count > 255 else { return saved }
        if job.code == "name-too-long" { return NameRules.fitted(saved) }
        guard !job.replace, !saved.utf8.elementsEqual(job.name.utf8),
              saved.utf8.allSatisfy({ $0 < 128 }) else { return saved }
        let stem = (job.name as NSString).deletingPathExtension
        let ext = (job.name as NSString).pathExtension
        let storedStem = (saved as NSString).deletingPathExtension
        guard let lastSpace = storedStem.lastIndex(of: " "),
              let index = Int(storedStem[storedStem.index(after: lastSpace)...]), index >= 2 else { return saved }
        let generated = stem + " " + String(index) + (ext.isEmpty ? "" : "." + ext)
        guard saved.utf8.elementsEqual(generated.utf8) else { return saved }
        return NameRules.fitted(job.name, counter: index)
    }

    static func retrying(_ job: TransferJob) -> TransferPlan {
        let suggestion = retrySuggestion(job)
        if EmailCopyAdapter.owns(job.id) {
            return TransferPlan(action: "copy", name: job.name, source: job.source, sourceDirectory: "",
                                sourcePaths: [job.name: job.sourcePath], retryName: suggestion, retryJob: job)
        }
        let parent = (job.sourcePath as NSString).deletingLastPathComponent
        let isDownload = job.intent == .download
        return TransferPlan(action: job.action, name: job.name, source: job.source, sourceDirectory: parent == "." ? "" : parent,
                            sourcePaths: [job.name: job.sourcePath],
                            retryDirectory: isDownload ? job.destinationDirectory : nil,
                            retryName: isDownload || !job.replace ? suggestion : nil, intent: job.intent, retryJob: job)
    }
}

/// A saved place can keep its UUID after a server, root or account edit.
/// Capture at Choose, never on reload or when a conflict sheet closes.
struct TransferPickerTarget {
    let location: LocationRef
    private let revision: UUID?
    let session: TelegramBrowseSession?

    @MainActor init(_ location: LocationRef, in model: AppModel) {
        self.location = location
        revision = model.placeRevisions[location]
        session = model.telegramBrowseSession(location)
    }

    @MainActor func isCurrent(in model: AppModel) -> Bool {
        guard revision == model.placeRevisions[location], model.isWritableDestination(location) else { return false }
        if let session { return session == model.telegramBrowseSession(location) }
        return !model.isTelegram(location)
    }

    /// Files roots and every replaceable device subfolder need a positive
    /// match. Two missing bindings are never evidence of the same folder.
    @MainActor func matches(directory: String, selected: PickedDirectoryBinding?, in model: AppModel) -> Bool {
        switch location {
        case .connection, .shareInbox: return selected == nil
        case .local where directory.isEmpty: return selected == nil
        case .local, .folder:
            guard let selected else { return false }
            return model.pickedDirectoryBinding(location, directory: directory) == selected
        }
    }
}

/// The remaining selection survives a failed start and navigation to another
/// folder. Never carry Replace approval forward or remove duplicates by name.
struct TransferBatch {
    struct Choice {
        var file: TransferPlan.File
        var destinationName: String
        var approval: TransferReplacement?
    }

    var choices: [Choice] = []
    private(set) var remaining: [TransferPlan.File]?
    private(set) var hasStarted = false
    var startError: String?

    var moveRefusal: (title: String, detail: String) {
        // Never promise nothing happened after a previous admission, even
        // when the remaining files have been taken to a different folder.
        if hasStarted { return (TransferText.moveStopped, String(localized: "Check Transfers for the other files.")) }
        return TransferText.moveUnavailable
    }

    mutating func resetDecisions() {
        choices = []
        startError = nil
    }

    /// A later conflict prompt can outlive any earlier Replace approval. Fail
    /// the entire selection before starting even its first non-conflicting file.
    @MainActor mutating func begin(from source: LocationRef, to target: TransferPickerTarget,
                                   directory: String, selected: PickedDirectoryBinding?, in model: AppModel) -> Bool {
        guard target.isCurrent(in: model), target.matches(directory: directory, selected: selected, in: model) else {
            resetDecisions()
            startError = String(localized: "The destination changed. Check this folder and try again.")
            return false
        }
        for choice in choices {
            guard let approval = choice.approval else { continue }
            guard approval.target.location == target.location,
                  approval.target.directory.utf8.elementsEqual(directory.utf8),
                  approval.target.name.utf8.elementsEqual(choice.destinationName.utf8),
                  model.replacement(for: approval.target, from: source) == approval else {
                choices = []
                startError = TransferText.changed(choice.destinationName)
                return false
            }
        }
        begin()
        return true
    }

    mutating func begin() {
        startError = nil
        remaining = choices.map {
            TransferPlan.File(name: $0.file.name, path: $0.file.path, suggestedName: $0.destinationName)
        }
    }

    mutating func admitted() {
        hasStarted = true
        remaining?.removeFirst()
    }

    mutating func failedToStart(_ name: String) {
        if let remaining, remaining.count < choices.count {
            startError = String(localized: "Wharf couldn’t start “\(name)”. Check Transfers for the other files.")
        } else {
            startError = String(localized: "Wharf couldn’t start “\(name)”.")
        }
    }
}

/// Whether a destination folder accepts new files, as far as Wharf knows.
enum DestinationWritability: Equatable { case writable, unwritable, unknown }

/// The picker's primary (Copy Here, Move Here, Send Here, Uncompress Here).
/// Only a folder known to be unwritable disables it and shows the line;
/// unknown or loading permission keeps it enabled (Camo msg3156).
struct DestinationPrimaryState: Equatable {
    var enabled: Bool
    var showsReadOnlyLine: Bool

    static func resolve(valid: Bool, writability: DestinationWritability) -> Self {
        Self(enabled: valid && writability != .unwritable, showsReadOnlyLine: writability == .unwritable)
    }

    static let readOnlyLine = String(localized: "You can't add files to this folder.")
}

/// Transfers' From and To lines. A Telegram folder is named by its chat,
/// never by its routing path. A place's top folder is just the place's name
/// (never "Root"); folders follow it, joined with ` › `. `spoken` joins them
/// with commas instead, for VoiceOver, which reads the ` › ` sign aloud.
enum TransferText {
    static func clearFinishedTitle(for size: DynamicTypeSize) -> LocalizedStringKey {
        size.isAccessibilitySize ? "Clear" : "Clear Finished"
    }

    static func breadcrumb(label: String, directory: String, name: String? = nil, spoken: Bool = false) -> String {
        let folders = directory.split(separator: "/").map(String.init)
        return ([label] + folders + [name].compactMap { $0 }).joined(separator: spoken ? ", " : " › ")
    }

    /// No private route, cached title or saved account label before this
    /// check. The visible row and its VoiceOver label share the same gate.
    @MainActor static func telegramDownload(_ job: TransferJob, model: AppModel, spoken: Bool,
                                            resolve: (LocationRef, String) -> String) -> String? {
        guard model.isTelegramDownload(job) else { return nil }
        let name: String
        if model.matchesTelegramDownloadOwner(job) {
            name = resolve(job.source, (job.sourcePath as NSString).deletingLastPathComponent)
        } else {
            name = String(localized: "Telegram")
        }
        return source(label: name, directory: "", chat: name, spoken: spoken)
    }

    static func source(label: String, directory: String, chat: String?, spoken: Bool = false) -> String {
        if let chat { return String(localized: "From \(chat)") }
        return String(localized: "From: \(breadcrumb(label: label, directory: directory, spoken: spoken))")
    }

    static func destination(label: String, directory: String, name: String, chat: String?, spoken: Bool = false) -> String {
        if let chat { return String(localized: "To \(chat)") }
        return String(localized: "To: \(breadcrumb(label: label, directory: directory, name: name, spoken: spoken))")
    }

    static let reselectFile = String(localized: "Choose the file again from its original location.")
    static let moveUnavailable = (
        title: String(localized: "Move Unavailable"),
        detail: String(localized: "Wharf can’t verify the copy here. Nothing was moved or copied. Use Copy To… to keep the original in place.")
    )
    static let moveStopped = String(localized: "Move Stopped")

    static func showInFolder(_ job: TransferJob) -> String {
        String(localized: "Show \(job.destinationName) in Folder")
    }

    static func changed(_ name: String) -> String {
        String(localized: "“\(name)” Has Changed\nCheck the file in the destination folder before replacing it.")
    }

    /// The progress bar's VoiceOver value: "42%, 3.1 MB of 7.4 MB", or just
    /// "3.1 MB" while the total is unknown.
    static func progressValue(bytes: Int64, total: Int64?, locale: Locale = .current) -> String {
        guard let total, total > 0 else { return FileText.bytes(bytes) }
        let fraction = min(1, max(0, Double(bytes) / Double(total)))
        let percent = fraction.formatted(.percent.precision(.fractionLength(0)).locale(locale))
        return String(localized: "\(percent), \(FileText.bytes(min(bytes, total))) of \(FileText.bytes(total))")
    }
}

/// What a Transfers row is doing: its verb line (shown in every state) and
/// the word its status uses while it runs.
enum TransferKind: Equatable {
    case copy, move, download, send, exportPDF

    static func of(action: String, download: Bool, pdfExport: Bool, toTelegram: Bool) -> Self {
        // A later connection edit must not turn an old Move into a Send.
        if action == "move" { return .move }
        if pdfExport { return .exportPDF }
        if download { return .download }
        return toTelegram ? .send : .copy
    }

    var verb: String {
        switch self {
        case .copy: String(localized: "Copy")
        case .move: String(localized: "Move")
        case .download: String(localized: "Download")
        case .send: String(localized: "Send")
        case .exportPDF: String(localized: "Export as PDF")
        }
    }

    /// The status word for a job `state` (copy §2): while a job runs it names
    /// the activity of its kind.
    func status(_ state: String) -> String {
        switch state {
        case "waiting": String(localized: "Waiting")
        case "copying", "moving":
            switch self {
            case .copy: String(localized: "Copying")
            case .move: String(localized: "Moving")
            case .download: String(localized: "Downloading")
            case .send: String(localized: "Sending")
            case .exportPDF: String(localized: "Exporting")
            }
        case "completed": self == .send ? String(localized: "Sent") : String(localized: "Completed")
        case "canceled": String(localized: "Canceled")
        default: String(localized: "Failed")
        }
    }

    func outcome(_ job: TransferJob) -> (title: String, detail: String)? {
        guard job.state == "failed" else { return nil }
        if self == .send {
            let problem: TelegramProblem
            switch job.code {
            case "send-account-unverified": problem = .init(kind: .accountNotVerified)
            case "send-preparation-failed": problem = .init(kind: .preparationFailed)
            case "unconfirmed", "send-unconfirmed", "interrupted": problem = .init(kind: .unconfirmed)
            default: return nil
            }
            return (problem.title, problem.message())
        }
        if self == .move, job.action == "move" {
            if job.moveNotConfirmed {
                return (String(localized: "Move Not Confirmed"), String(localized: "Check both folders to see whether the original was removed."))
            }
            let stopped = TransferText.moveStopped
            switch job.code {
            case "move-unavailable": return TransferText.moveUnavailable
            case "source-changed":
                return (stopped, String(localized: "The original changed during the move. Wharf didn’t delete it. Check both folders before trying again."))
            case "destination-changed":
                return (stopped, String(localized: "The file in the destination folder changed. Wharf didn’t delete the original. Check both folders before trying again."))
            case "move-copy-unverified":
                // The upload finished, but verification stopped the move before removal.
                return (stopped, String(localized: "Wharf couldn’t verify the copy, so it kept the original. Check the destination folder for a copy before trying again."))
            case "verification-failed":
                return (stopped, String(localized: "Wharf couldn’t verify the copy, so it didn’t delete the original. Check both folders before trying again."))
            default: break
            }
        }
        return nil
    }

    static let canceledSymbol: (name: String, tone: WharfStatusLabel.Tone) = ("xmark.circle.fill", .neutral)

    /// §3.9: the status icon and its tint.
    func statusSymbol(_ state: String) -> (name: String, tone: WharfStatusLabel.Tone) {
        switch state {
        case "completed": ("checkmark.circle.fill", .success)
        case "failed": ("exclamationmark.circle.fill", .failure)
        case "canceled": Self.canceledSymbol
        default: (self == .download || self == .exportPDF ? "arrow.down.circle" : "doc.on.doc", .active)
        }
    }
}

struct DestinationPicker: View {
    @EnvironmentObject private var model: AppModel
    let plan: TransferPlan
    let playlistSaved: ((LocalPlaylistTrack, UUID) -> Void)?
    @State private var explicitCopy: TransferPlan?

    init(plan: TransferPlan, playlistSaved: ((LocalPlaylistTrack, UUID) -> Void)? = nil) {
        self.plan = plan
        self.playlistSaved = playlistSaved
    }

    var body: some View {
        let current = explicitCopy ?? plan
        // Starting an explicit Copy starts a new picker, not a renamed Move Here.
        DestinationBrowser(plan: current, model: model, playlistSaved: playlistSaved) { explicitCopy = $0 }
            .id(current.id)
    }
}

private struct DestinationBrowser: View {
    @ObservedObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let plan: TransferPlan
    let playlistSaved: ((LocalPlaylistTrack, UUID) -> Void)?
    let chooseCopy: (TransferPlan) -> Void
    @State private var moveRefused = false
    @State private var playlistRequest: PlaylistTrackRequest?
    @State private var verifiedSelection: LocalPlaylistTrack?
    @State private var sourceRevision: UUID?
    @State private var target: TransferPickerTarget?
    @State private var directory: String
    @AccessibilityFocusState private var destinationFocused: Bool
    @State private var items: [EngineItem] = []
    @State private var loading = false
    @State private var loaded = false
    @State private var message: String?
    @State private var sampleContentFailed = false
    @State private var terminalPDFProblem: GoogleDriveSample.PDFProblem?
    @State private var terminalDownloadIssue: DropboxSampleDownloadIssue?
    @State private var conflict: ConflictDecision?
    @State private var continueDecisions = false
    @State private var cancelBatch = false
    @State private var starting = false
    @State private var batchID: UUID?
    @State private var pendingRetry: TransferJob.Attempt?
    @State private var showingPicker = false
    @State private var batch = TransferBatch()
    @State private var retryExpired = false
    @State private var decisionIndex = 0
    @State private var reservedNames: Set<String> = []
    @State private var selectedNames: Set<String> = []
    @State private var nameRules = TransferNameRules(caseSensitive: true)
    @State private var pickedDirectory: PickedDirectoryBinding?
    @State private var listedDeviceDirectories: [Data: PickedDirectoryBinding] = [:]
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var creationError: String?
    @State private var loadID = UUID()
    @State private var confirmSend = false
    @State private var telegramRows: [TelegramRow] = []
    @State private var telegramNext: TelegramCursor?
    @State private var morePending = false
    @State private var directoryIssue: TelegramProblem?
    @State private var telegramStack: [String] = []
    /// A Telegram chat directory's List or Grid, shared with the browser.
    @State private var directoryView = FolderMediaState()
    @State private var visible = VisibleChats()
    @State private var viewportHeight: CGFloat = 0
    @State private var copyHeaderHeight: CGFloat = 0

    init(plan: TransferPlan, model: AppModel, playlistSaved: ((LocalPlaylistTrack, UUID) -> Void)?, chooseCopy: @escaping (TransferPlan) -> Void) {
        self.model = model
        self.plan = plan
        self.playlistSaved = playlistSaved
        self.chooseCopy = chooseCopy
        _sourceRevision = State(initialValue: model.placeRevisions[plan.source])
        _target = State(initialValue: plan.intent == .download ? TransferPickerTarget(.local, in: model) : nil)
        let initialDirectory = plan.intent == .download ? plan.retryDirectory ?? "" : ""
        _directory = State(initialValue: initialDirectory)
        _pickedDirectory = State(initialValue: model.pickedDirectoryBinding(.local, directory: initialDirectory))
    }

    private var downloading: Bool { plan.intent == .download }

    private var emailSource: Bool { model.isEmail(plan.source) }
    private var validEmailPlan: Bool {
        guard emailSource else { return true }
        return plan.action == "copy" && plan.names.count == 1 && EmailCopyAdapter.isSafeLeaf(plan.name)
            && plan.sourcePaths[plan.name].map(EmailCopyAdapter.isExactHandle) == true
    }
    private var sampleSource: Bool { model.isSampleFixture(plan.source) }
    private var validSource: Bool {
        !retryExpired && sourceRevision == model.placeRevisions[plan.source] && plan.hasCurrentSource(in: model)
    }

    /// A file can change on disk without an observable model update. If an
    /// action detects that, redraw the picker with the same recovery as a relink.
    private func checkSource() -> Bool {
        if validSource { return true }
        if plan.retryJob != nil { retryExpired = true }
        return false
    }
    private func accepts(_ target: LocationRef) -> Bool {
        (!downloading || target == .local) && model.isWritableDestination(target)
            && (!(emailSource || plan.action == "move") || !model.isTelegram(target))
    }
    private var telegram: Bool { location.map(model.isTelegram) ?? false }
    private var copyDestination: Bool { plan.usesCopyDestination(sending: telegram) }
    private var location: LocationRef? { target?.location }
    private var targetIsCurrent: Bool { target?.isCurrent(in: model) ?? true }
    private var destinationTitle: String {
        guard let location else { return "" }
        return model.telegramDestinationSummary(location: location, path: directory)
    }
    private var destinationChat: TelegramChat? { location.flatMap { model.telegramCachedChat($0, path: directory) } }
    private var telegramScope: TelegramScope { (try? TelegramScope(path: directory)) ?? .root }
    private var telegramDirectory: Bool { telegram && !telegramScope.isChat }
    private var telegramGrid: Bool {
        telegramDirectory && directoryView.isDirectory
            && DirectoryView.effective(saved: directoryView.choice, accessibilitySize: dynamicTypeSize.isAccessibilitySize) == .grid
    }
    private var writability: DestinationWritability {
        guard let location, loaded, !loading else { return .unknown }
        if telegram {
            guard telegramScope.isChat, let canSend = model.telegramCanSendMedia(location, path: directory) else { return .unknown }
            return canSend ? .writable : .unwritable
        }
        return model.isKnownUnwritable(location, path: directory) ? .unwritable : .unknown
    }
    private var moveUnavailable: Bool { moveRefused || plan.moveUnavailable(at: location) }

    private func checkMoveSelection(_ files: [TransferPlan.File]) -> Bool {
        guard plan.moveSelectionIsCurrent(files, in: model) else {
            moveRefused = true
            return false
        }
        return true
    }

    private var primary: DestinationPrimaryState {
        if moveUnavailable { return .resolve(valid: false, writability: .unknown) }
        // Send Here only inside a chat or topic.
        let valid = location.map(accepts) == true && targetIsCurrent && validEmailPlan && validSource && loaded && !loading && !starting
            && terminalDownloadIssue == nil && terminalPDFProblem == nil && conflict == nil && playlistRequest == nil
            && !(sameParent && plan.action == "move") && (!telegram || telegramScope.isChat)
        return .resolve(valid: valid, writability: writability)
    }
    private var sendTitle: String {
        pendingFiles.count == 1 ? String(localized: "Send “\(pendingFiles.first?.name ?? plan.name)” to “\(destinationTitle)”?") : String(localized: "Send \(pendingFiles.count) Files to “\(destinationTitle)”?")
    }

    private struct ConflictDecision: Identifiable {
        let id = UUID()
        let name: String
        let proposedName: String
        let approval: TransferReplacement?
        let index: Int
    }

    private var pendingFiles: [TransferPlan.File] { batch.remaining ?? plan.files }
    private var pickerTitle: String {
        if copyDestination { return String(localized: "Copy To") }
        if plan.googleDrivePDF { return String(localized: "Export PDF To") }
        if downloading { return String(localized: "Download To") }
        let verb = plan.action == "move" ? "Move" : "Copy"
        let files = pendingFiles
        return files.count == 1 ? "\(verb) “\(files[0].name)” To" : "\(verb) \(files.count) Items To"
    }

    private var primaryTitle: LocalizedStringKey {
        if plan.googleDrivePDF { return "Export Here" }
        if downloading { return "Download Here" }
        return telegram ? "Send Here" : (plan.action == "move" ? "Move Here" : "Copy Here")
    }

    private var readOnlyLine: String {
        telegram ? String(localized: "You can’t send files to this chat.") : DestinationPrimaryState.readOnlyLine
    }

    private var primaryHint: Text {
        if primary.showsReadOnlyLine { return Text(readOnlyLine) }
        if downloading { return directory.isEmpty ? Text(model.deviceName) : Text("\(model.deviceName) / \(directory)") }
        return Text(verbatim: "")
    }

    private var copyDestinationValue: String {
        guard copyDestination, let location else { return "" }
        return TransferText.breadcrumb(label: model.title(for: location), directory: directory, spoken: true)
    }

    private var primaryButton: some View {
        Button {
            if telegram { confirmSend = true } else { prepareDecisions() }
        } label: {
            Text(primaryTitle)
        }
        .buttonStyle(.wharfPrimary)
        .disabled(!primary.enabled)
        .accessibilityHint(primaryHint)
        .accessibilityValue(Text(verbatim: copyDestinationValue), isEnabled: copyDestination && location != nil)
        .accessibilityIdentifier("copy-here", isEnabled: copyDestination)
        .accessibilityIdentifier("google-drive-sample-export-here", isEnabled: plan.googleDrivePDF)
    }

    private var sameParent: Bool { location == plan.source && directory == plan.sourceDirectory }

    var body: some View {
        if !retryExpired && targetIsCurrent &&
            plan.canPresentPicker(in: model, sourceRevision: sourceRevision, pendingRetry: pendingRetry) {
            activePicker
                .task(id: plan.id) {
                    verifiedSelection = nil
                    if let source = plan.pendingPlaylistSource {
                        verifiedSelection = await source.verify(in: model)
                    }
                }
                .playlistTrackSheet($playlistRequest, onSaved: { receipt in
                    if let receipt { playlistSaved?(receipt.track, receipt.playlistID) }
                    dismiss()
                })
                .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramSessionChanged)) { note in
                    guard let session = target?.session, note.object as? UUID == session.connection else { return }
                    loadID = UUID(); telegramRows = []; items = []; telegramNext = nil
                    directoryIssue = nil; loaded = false; loading = false; morePending = false
                }
        } else {
            NavigationStack {
                Group {
                    if plan.retryJob != nil {
                        ContentUnavailableView("Retry Unavailable", systemImage: "doc",
                                               description: Text(verbatim: TransferText.reselectFile))
                    } else {
                        ContentUnavailableView("Connection Unavailable", systemImage: "folder")
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                }
            }
        }
    }

    private var activePicker: some View {
        NavigationStack {
            pickerContents
            .safeAreaInset(edge: .top, spacing: copyDestination ? 0 : nil) {
                if !validEmailPlan {
                    Text("This attachment can't be copied. Open it again and check that its name is valid.")
                        .font(.footnote).foregroundStyle(WharfColor.mutedForeground).padding()
                }
            }
            .disabled(starting || loading)
            .navigationTitle(pickerTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(starting) }
                if copyDestination, let location, accepts(location), !sampleSource, !primary.showsReadOnlyLine {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("New Folder", systemImage: "folder.badge.plus", action: promptForFolder)
                            .labelStyle(.iconOnly).font(.system(size: 21, weight: .medium))
                            .accessibilityLabel("New Folder")
                            .disabled(starting || loading || !loaded)
                            .accessibilityIdentifier("copy-new-folder")
                    }
                }
                if !copyDestination && !downloading && pendingFiles.count == 1 {
                    // Keep the version and extension in view for long, similar names.
                    ToolbarItem(placement: .principal) {
                        Text(verbatim: pickerTitle).font(.headline)
                            .lineLimit(1).truncationMode(.middle)
                            .accessibilityLabel(Text(verbatim: pickerTitle))
                            .accessibilityAddTraits(.isHeader)
                    }
                }
                // Changing the layout never chooses, sends or dismisses.
                if telegramDirectory && directoryView.isDirectory {
                    ToolbarItem(placement: .topBarTrailing) {
                        ViewOptionsButton(state: directoryView, items: [], fallback: .list, listSort: { EmptyView() }, allowedChoices: DirectoryView.choices)
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: copyDestination ? 0 : nil) {
                if !copyDestination || location != nil { pickerFooter }
            }
            .confirmationDialog(sendTitle, isPresented: $confirmSend, titleVisibility: .visible) {
                Button(pendingFiles.count == 1 ? "Send File" : "Send \(pendingFiles.count) Files") {
                    guard primary.enabled, telegram, telegramScope.isChat, targetIsCurrent else { return }
                    batch.choices = pendingFiles.map { .init(file: $0, destinationName: $0.name) }
                    scheduleBatch()
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text(destinationChat?.kind == .savedMessages
                    ? "This sends the selected files to Saved Messages in your Telegram account."
                    : "This sends the selected files as documents in “\(destinationTitle)”. People who can read this chat can access them.")
            }
            .interactiveDismissDisabled(starting)
            .onAppear { showingPicker = true }
            .onDisappear {
                showingPicker = false
                pendingRetry = nil
                batchID = nil
                starting = false
            }
            .task {
                if downloading && !loaded && !loading { await load() }
            }
            .sheet(item: $conflict, onDismiss: {
                if cancelBatch { dismiss() }
                else if continueDecisions { continueDecisions = false; advanceDecisions() }
            }) { decision in
                FileConflictSheet(name: decision.name, proposedName: decision.proposedName, canReplace: decision.approval != nil, keepBothOrCancel: plan.googleDrivePDF) { answer in
                    switch answer {
                    case .replace: decide(decision, name: decision.name, replace: true)
                    case .keepBoth: decide(decision, name: decision.proposedName, replace: false)
                    case .skip: skip(decision)
                    case .cancel: batch.choices = []; cancelBatch = true; conflict = nil
                    }
                }
            }
            .alert(terminalDownloadIssue?.title ?? "", isPresented: Binding(
                get: { terminalDownloadIssue != nil }, set: { if !$0 { terminalDownloadIssue = nil; dismiss() } }
            ), presenting: terminalDownloadIssue) { _ in
                Button("Done") { dismiss() }
            } message: { issue in
                Text(issue.message)
            }
            .alert(GoogleDriveSample.pdfExportFailure, isPresented: Binding(
                get: { terminalPDFProblem != nil }, set: { if !$0 { terminalPDFProblem = nil; dismiss() } }
            ), presenting: terminalPDFProblem) { _ in
                Button("Done") { dismiss() }
            } message: { problem in
                Text(problem.message)
            }
            .alert("New Folder", isPresented: $showNewFolder) {
                TextField("Name", text: $newFolderName)
                Button("Create") { Task { await createFolder() } }
                Button("Cancel", role: .cancel) { }
            }
            .alert("Couldn't Create Folder", isPresented: Binding(get: { creationError != nil }, set: { if !$0 { creationError = nil } })) {
                Button("OK") { creationError = nil }
            } message: { Text(creationError ?? "") }

        }
    }

    private var pickerFooter: some View {
        VStack(spacing: 8) {
            if primary.showsReadOnlyLine {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "lock.fill").font(.system(size: 12))
                    Text(readOnlyLine).fixedSize(horizontal: false, vertical: true)
                }
                .font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                // Read once, as the primary's hint.
                .accessibilityHidden(true)
            }
            if telegram, case .topics = telegramScope {
                Text("Choose a topic to send files.").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
            } else if !telegramDirectory { primaryButton }
        }
        .padding(.horizontal, copyDestination ? 20 : nil)
        .padding(.vertical, copyDestination ? 12 : nil)
        .frame(maxWidth: .infinity).background(.bar)
    }

    /// Copy uses a folder browser. The Telegram directory keeps its existing
    /// list/grid and scroll anchor; the other transfer types retain their list.
    private var pickerContents: some View {
        ZStack {
            if copyDestination {
                copyContents
            } else if telegramGrid {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) { pickerRows }
                            .padding(.horizontal, 20).padding(.bottom, 8)
                    }
                    .coordinateSpace(name: "telegram-picker")
                    .background(Color(.systemBackground))
                    .onAppear { keepFirstVisibleChat(proxy, grid: true) }
                }
                .transition(.opacity)
            } else {
                ScrollViewReader { proxy in
                    List { pickerRows }
                        .coordinateSpace(name: "telegram-picker")
                        .onAppear { keepFirstVisibleChat(proxy, grid: false) }
                }
                .transition(.opacity)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewportHeight = $0 }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: telegramGrid)
    }

    private func keepFirstVisibleChat(_ proxy: ScrollViewProxy, grid: Bool) {
        guard telegramDirectory, let id = visible.takeAnchor(entering: grid, order: telegramRows.map(\.id)) else { return }
        Task { @MainActor in
            await Task.yield()
            proxy.scrollTo(id, anchor: .top)
        }
    }

    private var destinationFolders: [EngineItem] {
        items.filter { $0.isDir && (!emailSource || EmailCopyAdapter.isSafeLeaf($0.name)) }
    }

    @ViewBuilder
    private var copyContents: some View {
        if let location {
            // The outer proposal already excludes the toolbar and the footer.
            // Scroll content insets can include both again on a sheet.
            GeometryReader { viewport in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        copyHeader(location)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { copyHeaderHeight = $0 }
                        copyFolderRows(availableHeight: viewport.size.height - copyHeaderHeight)
                    }
                    .padding(.horizontal, 20)
                }
                .background(Color(.systemBackground))
                // Enter each folder at its heading, even from a long, scrolled list.
                .id(FolderRoute(location: location, path: directory))
            }
        } else {
            List {
                copySource
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                    .listRowSeparator(.hidden)
                locationRows
            }
            .listStyle(.plain)
            .contentMargins(.top, 0, for: .scrollContent)
        }
    }

    private var copySource: some View {
        let summary = CopySourceSummary(files: pendingFiles, offersPlaylist: playlistShortcut != nil,
                                        showingPlaylist: playlistRequest != nil) { choosePlaylist() }
        return summary.padding(.vertical, 14).overlay(alignment: .bottom) { CopyDivider() }
    }

    private var playlistShortcut: LocalPlaylistTrack? {
        guard batch.remaining == nil, !sampleSource, !emailSource else { return nil }
        var selected = plan
        if selected.playlistTrack == nil { selected.playlistTrack = verifiedSelection }
        return selected.copyPlaylistTrack(in: model, sending: telegram)
    }

    private func choosePlaylist() {
        // Revalidate the original selection at the tap, not just when the row appeared.
        guard !starting, !loading, conflict == nil, playlistRequest == nil, validSource, targetIsCurrent,
              let track = playlistShortcut else { return }
        playlistRequest = PlaylistTrackRequest(destination: .choose, track: track)
    }

    private func copyHeader(_ location: LocationRef) -> some View {
        let path = CopyDestinationPath(location: model.title(for: location), directory: directory)
        return VStack(alignment: .leading, spacing: 0) {
            copySource
            CopyDestinationBreadcrumbs(path: path, chooseLocation: {
                self.target = nil
                loaded = false
                message = nil
            }, openFolder: openFolder)
            .padding(.top, 10)
            Text(verbatim: path.current.name)
                .font(.title.bold()).fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("Destination folder, \(path.current.name)")
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("copy-destination")
                .accessibilityFocused($destinationFocused)
            if sameParent {
                Text("Keep Both creates a second copy here. Replacing the source file with itself isn't available.")
                    .font(.footnote).foregroundStyle(WharfColor.mutedForeground).padding(.top, 8)
            }
        }
        .privacySensitive()
    }

    @ViewBuilder
    private func copyFolderRows(availableHeight: CGFloat) -> some View {
        if let startError = batch.startError {
            WharfInlineErrorRow(title: Text(verbatim: startError), message: nil) { EmptyView() }
                .padding(.top, 10)
        }
        if loading {
            ProgressView("Loading Files…").frame(maxWidth: .infinity).padding(.vertical)
        } else if let message {
            WharfInlineErrorRow(title: Text(verbatim: message), message: nil) {
                Button("Reload Folder") { reloadFolder() }.buttonStyle(.wharfRowAction)
            }
            .padding(.top, 10)
        } else if loaded {
            let folders = destinationFolders
            if folders.isEmpty {
                if !primary.showsReadOnlyLine {
                    CopyEmptyFolder(availableHeight: availableHeight)
                }
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(folders) { item in
                        Button { openFolder(joined(directory, item.name)) } label: {
                            WharfDestinationRow(title: item.name) { WharfFolderGlyph().frame(minWidth: 30) }
                                .destinationRowLabel().frame(minHeight: 54).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text(verbatim: item.name))
                        .overlay(alignment: .bottom) {
                            if item.id != folders.last?.id { CopyDivider().padding(.leading, dynamicTypeSize.isAccessibilitySize ? 0 : 44) }
                        }
                    }
                }
                .padding(.top, 10)
            }
        }
    }

    private var unavailableMoveRows: some View {
        let notice = batch.moveRefusal
        return Section {
            WharfInlineErrorRow(title: Text(verbatim: notice.title), message: Text(verbatim: notice.detail)) { EmptyView() }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: notice.title))
                .accessibilityValue(Text(verbatim: notice.detail))
                .accessibilityIdentifier("move-unavailable")
                .accessibilityFocused($destinationFocused)
                .onAppear { destinationFocused = true }
            if !moveRefused, !plan.moveUnavailable(at: nil) {
                Button("Choose Another Location") { target = nil; loaded = false; message = nil }
                    .buttonStyle(.wharfRowAction)
            }
            if !moveRefused, batch.remaining == nil, !emailSource, !sampleSource, !model.isTelegram(plan.source),
               let copy = plan.explicitCopyPlan() {
                Button("Copy To…") {
                    guard checkSource(), checkMoveSelection(pendingFiles) else { return }
                    chooseCopy(copy)
                }
                .buttonStyle(.wharfRowAction)
                .accessibilityHint("Opens the destination picker.")
                .accessibilityIdentifier("move-choose-copy")
            }
        }
    }

    @ViewBuilder
    private var pickerRows: some View {
        if moveUnavailable {
            unavailableMoveRows
        } else if let location {
            Section {
                if downloading {
                    downloadSummary
                    if !sampleSource && !primary.showsReadOnlyLine { newFolderButton }
                    if !directory.isEmpty {
                        Button("Go Up", systemImage: "chevron.up") { openFolder(parent(directory)) }.buttonStyle(.wharfRowAction)
                    }
                } else {
                    Button("Choose Another Location") { self.target = nil; loaded = false; message = nil }.buttonStyle(.wharfRowAction)
                    if !sampleSource && !telegram && !primary.showsReadOnlyLine { newFolderButton }
                    Text(model.title(for: location)).font(.headline).accessibilityAddTraits(.isHeader)
                    if !telegram, pendingFiles.count == 1, let file = pendingFiles.first, file.suggestedName != file.name {
                        Text("Save as “\(file.suggestedName)”.").font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
                    }
                    if telegram {
                        if !directory.isEmpty {
                            Text(verbatim: destinationTitle).font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                            Button("Go Up") { directory = telegramStack.popLast() ?? ""; Task { await load() } }.buttonStyle(.wharfRowAction)
                        }
                    } else if !directory.isEmpty {
                        Text(directory).font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                        Button("Go Up") { openFolder(parent(directory)) }.buttonStyle(.wharfRowAction)
                    }
                }
            }
            if loading { ProgressView("Loading Files…") }
            if let startError = batch.startError { Text(verbatim: startError).foregroundStyle(WharfColor.error) }
            if let message {
                Text(message).foregroundStyle(WharfColor.error)
                if sampleContentFailed && loaded {
                    Button("Try Again") { prepareDecisions() }.buttonStyle(.wharfRowAction).disabled(!primary.enabled)
                } else if !downloading || !loaded { Button("Reload Folder") { reloadFolder() }.buttonStyle(.wharfRowAction) }
            }
            if telegram {
                if let issue = directoryIssue {
                    Text(issue.retryMessage).foregroundStyle(WharfColor.error)
                    TelegramRetryButton(problem: issue) {
                        Task {
                            guard directoryIssue != nil else { return }
                            if telegramNext != nil { await loadMoreTelegram(retry: true) }
                            else { await load(retry: true) }
                        }
                    }.buttonStyle(.wharfRowAction)
                }
                telegramDestinations
            } else {
                let folders = destinationFolders
                ForEach(folders) { item in
                    Button {
                        let path = joined(directory, item.name)
                        openFolder(path)
                    } label: {
                        WharfDestinationRow(title: item.name) { WharfFolderGlyph() }.destinationRowLabel()
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                }
                if loaded && folders.isEmpty {
                    Text("No Folders").foregroundStyle(WharfColor.mutedForeground)
                }
            }
            if sameParent && !downloading {
                Text(plan.action == "move" ? "Choose a different folder. Moving files to their current folder makes no change." : "Keep Both creates a second copy here. Replacing the source file with itself isn't available.").font(.footnote)
            }
        } else if !downloading {
            locationRows
        }
    }

    @ViewBuilder
    private var locationRows: some View {
        Section {
            Button { choose(.local) } label: {
                WharfDestinationRow(title: model.deviceName) { PlaceIconView(icon: model.deviceIcon(), kind: .device) }.destinationRowLabel()
            }
            .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
            ForEach(model.pickedFolders) { folder in
                Button { choose(.folder(folder.id)) } label: {
                    WharfDestinationRow(title: folder.name) { PlaceIconView(icon: model.placeIcon(folder: folder.id), kind: .files) }.destinationRowLabel()
                }
                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
            }
        } header: { WharfSectionHeader("Locations") }
        let connections = model.visibleConnections.filter { accepts(.connection($0.id)) }
        if !copyDestination || !connections.isEmpty {
            Section {
                ForEach(connections) { connection in
                    Button { choose(.connection(connection.id)) } label: {
                        WharfDestinationRow(title: connection.name) {
                            PlaceIconView(icon: model.placeIcon(connection: connection), kind: PlaceKind(connection.service))
                        }
                        .destinationRowLabel()
                    }
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                }
            } header: { WharfSectionHeader("Connections") }
        }
    }

    private func promptForFolder() {
        newFolderName = ""
        showNewFolder = true
    }

    private var newFolderButton: some View {
        Button("New Folder", systemImage: "folder.badge.plus", action: promptForFolder)
            .buttonStyle(.wharfRowAction)
    }

    private var downloadSummary: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(model.deviceName).font(.headline).accessibilityAddTraits(.isHeader)
                if !directory.isEmpty { Text(verbatim: directory).font(.subheadline).foregroundStyle(WharfColor.mutedForeground) }
            }
            .accessibilityElement(children: .combine)
            .accessibilityFocused($destinationFocused)
            if plan.googleDrivePDF, let file = pendingFiles.first {
                Text("Wharf saves a PDF copy on this device. The Google Doc stays unchanged.").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                Text(verbatim: file.suggestedName).font(.subheadline)
                    .accessibilityIdentifier("google-drive-sample-export-filename")
            } else if pendingFiles.count == 1 {
                Text("Wharf saves a copy on this device. The original stays where it is.").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                Text(verbatim: pendingFiles[0].name).font(.subheadline)
                if pendingFiles[0].suggestedName != pendingFiles[0].name {
                    Text("Save as “\(pendingFiles[0].suggestedName)”.").font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
                }
            } else {
                Text("Wharf saves copies on this device. The originals stay where they are.").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                Text("\(pendingFiles.count) files").font(.subheadline)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func reloadFolder() {
        // A deliberate reload can select a new occupant. Never rebind on an
        // automatic conflict refresh, after a prompt, or between files.
        if let location, location.usesLocalTransferEngine { openFolder(directory) }
        else { Task { await load() } }
    }

    private func checkPickedDirectory() -> Bool {
        guard let target else { return false }
        guard target.matches(directory: directory, selected: pickedDirectory, in: model) else {
            loaded = false
            items = []
            message = String(localized: "The destination changed. Check this folder and try again.")
            return false
        }
        return true
    }

    private func showListing(_ result: [EngineItem], at location: LocationRef, directory: String) {
        // Bind device children when their rows are offered, not when a tap
        // on an old row finally arrives. No provider lookups for server rows.
        var bindings: [Data: PickedDirectoryBinding] = [:]
        if location == .local {
            for item in result where item.isDir {
                let path = joined(directory, item.name)
                bindings[Data(path.utf8)] = model.pickedDirectoryBinding(location, directory: path)
            }
        }
        listedDeviceDirectories = bindings
        items = FileSort.apply(result, key: .name, direction: .ascending)
    }

    private func openFolder(_ path: String) {
        guard targetIsCurrent else { return }
        let descending = !path.isEmpty && (directory.isEmpty || path.hasPrefix(directory + "/"))
        if descending, !checkPickedDirectory() { return }
        directory = path
        if let location, location.usesLocalTransferEngine {
            pickedDirectory = location == .local && descending ? listedDeviceDirectories[Data(path.utf8)]
                : model.pickedDirectoryBinding(location, directory: path)
        } else if !downloading && !copyDestination {
            Task { await load() }
            return
        }
        items = []; loaded = false; loading = true; message = nil
        Task {
            await load()
            destinationFocused = true
        }
    }

    private func choose(_ target: LocationRef) {
        guard accepts(target) else { return }
        self.target = TransferPickerTarget(target, in: model)
        directory = ""; telegramStack = []
        // Do not list messages in any chat until the person selects it.
        telegramRows = []; telegramNext = nil; items = []
        pickedDirectory = nil
        if plan.moveUnavailable(at: target) {
            // No listing, mkdir, conflict decision or provider requests on this route.
            loadID = UUID(); loaded = false; loading = false
            return
        }
        openFolder("")
    }

    @ViewBuilder
    private var telegramDestinations: some View {
        let folders = telegramRows.filter(\.item.isDir)
        // Read-only chats stay browsable; Send Here says why inside them.
        if telegramGrid {
            // The Telegram root's tile rhythm (build 5 §4).
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 16, alignment: .top)], spacing: 16) {
                ForEach(folders) { row in
                    destinationButton(row, grid: true)
                }
            }
            .padding(.vertical, 12)
        } else {
            ForEach(folders) { row in
                destinationButton(row, grid: false)
                    .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 16))
            }
        }
        if case .directory = telegramNext, directoryIssue == nil {
            Button("Load More") { Task { await loadMoreTelegram() } }
                .buttonStyle(.wharfRowAction)
                .disabled(loading || morePending)
        } else if telegramNext != nil, directoryIssue == nil {
            // Deliberately opened topic and media listings retain their own paging.
            HStack(spacing: 8) {
                ProgressView()
                Text("Loading More…").foregroundStyle(WharfColor.mutedForeground)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .accessibilityElement(children: .combine)
            .task(id: telegramNext) { await loadMoreTelegram() }
        }
    }

    /// Buttons use the same stable IDs in List and Grid. The geometry test
    /// tracks the first visible chat rather than LazyVGrid's preloaded cells.
    private func destinationButton(_ row: TelegramRow, grid: Bool) -> some View {
        Button { openTelegram(row) } label: { TelegramChatLabel(row: row, location: location, tile: grid) }
            .buttonStyle(.plain)
            .id(row.id)
            .onGeometryChange(for: Bool.self) { [viewportHeight] geometry in
                let bounds = geometry.frame(in: .named("telegram-picker"))
                return bounds.maxY > 0 && bounds.minY < viewportHeight
            } action: { visible.report(row.id, grid: grid, visible: $0) }
            .onDisappear { visible.report(row.id, grid: grid, visible: false) }
    }

    private func openTelegram(_ row: TelegramRow) {
        telegramStack.append(directory)
        directory = row.item.path
        Task { await load() }
    }

    private func loadMoreTelegram(retry: Bool = false) async {
        guard let location, let cursor = telegramNext, !loading, !morePending, targetIsCurrent else { return }
        let requestID = loadID
        let requestedDirectory = directory
        morePending = true; directoryIssue = nil
        defer { if loadID == requestID { morePending = false } }
        do {
            let page = try await model.telegramPage(location: location, path: requestedDirectory, query: "", cursor: cursor, retry: retry,
                                                    isCurrent: { loadID == requestID && directory == requestedDirectory && targetIsCurrent })
            guard loadID == requestID, directory == requestedDirectory, targetIsCurrent else { return }
            if case .directory = cursor { telegramRows = page.rows }
            else {
                var seen = Set(telegramRows.map(\.id))
                telegramRows.append(contentsOf: page.rows.filter { seen.insert($0.id).inserted })
            }
            telegramNext = page.next
        } catch {
            guard loadID == requestID, targetIsCurrent else { return }
            if case .directory = cursor { directoryIssue = TelegramProblem.from(error) }
            else { telegramNext = nil; message = TelegramProblem.from(error).message() }
        }
    }

    private func load(retry: Bool = false) async {
        guard let location, accepts(location), targetIsCurrent, !moveUnavailable else { return }
        let requestID = UUID()
        loadID = requestID
        let requestedDirectory = directory
        loading = true; loaded = false; message = nil; batch.resetDecisions(); sampleContentFailed = false
        morePending = false; directoryIssue = nil
        defer { if loadID == requestID { loading = false } }
        do {
            if model.isTelegram(location) {
                if !((try? TelegramScope(path: requestedDirectory))?.isChat ?? false) {
                    directoryView.begin(model: model, location: location, path: requestedDirectory, directory: true)
                }
                guard targetIsCurrent else { return }
                let section: TelegramChatListScope? = switch telegramScope {
                case .root: .main
                case .archived: .archived
                default: nil
                }
                let known = section.flatMap { model.telegramKnownPage(location, section: $0) }
                telegramRows = known?.rows ?? []; telegramNext = known?.next
                items = telegramRows.map(\.item)
                let page = try await model.telegramPage(location: location, path: requestedDirectory, query: "", cursor: nil,
                                                        retry: retry, isCurrent: { loadID == requestID && directory == requestedDirectory && targetIsCurrent })
                guard loadID == requestID, targetIsCurrent else { return }
                telegramRows = page.rows; telegramNext = page.next
                if section != nil { directoryIssue = model.telegramDirectoryWait(location) }
                items = page.rows.map(\.item)
                loaded = true
                return
            }
            if downloading && (location != .local || model.localTransferFolder(location, directory: requestedDirectory) == nil) {
                throw EngineFailure(code: "notfound", message: "", data: nil)
            }
            guard checkPickedDirectory() else { return }
            nameRules = model.nameRules(for: location, directory: requestedDirectory)
            let result = try await model.list(location: location, path: requestedDirectory)
            guard loadID == requestID, directory == requestedDirectory, targetIsCurrent, checkPickedDirectory() else { return }
            showListing(result, at: location, directory: requestedDirectory)
            loaded = true
        } catch {
            guard loadID == requestID, targetIsCurrent else { return }
            if telegramDirectory, telegramScope == .root || telegramScope == .archived {
                directoryIssue = TelegramProblem.from(error)
                return
            }
            items = []; telegramRows = []; telegramNext = nil
            message = model.isTelegram(location) ? TelegramProblem.from(error).message() : FileText.listing(error, name: model.title(for: location), isConnection: !downloading).message
        }
    }

    private func prepareDecisions() {
        guard primary.enabled, let location else {
            if plan.retryJob != nil { _ = checkSource() }
            return
        }
        guard checkPickedDirectory(), checkMoveSelection(pendingFiles) else { return }
        sampleContentFailed = false
        if downloading {
            // Validate the complete planned selection before deciding conflicts;
            // known blocked items must not be silently omitted from a batch.
            for file in pendingFiles {
                do { try model.validateDownloadFile(source: plan.source, directory: plan.sourceDirectory, name: file.name, sourcePath: file.path, googleDrivePDF: plan.googleDrivePDF) }
                catch { showDownloadStartFailure(file.name, error: error); return }
            }
        }
        message = nil
        batch.resetDecisions(); decisionIndex = 0
        continueDecisions = false; cancelBatch = false
        reservedNames = model.reservedNames(at: location, directory: directory, rules: nameRules)
        reservedNames.formUnion(items.map { nameRules.key($0.name) })
        if let folder = model.localTransferFolder(location, directory: directory),
           let entries = try? FileManager.default.contentsOfDirectory(atPath: folder.path) {
            reservedNames.formUnion(entries.map(nameRules.key))
        }
        selectedNames = []
        advanceDecisions()
    }

    private func advanceDecisions() {
        guard showingPicker, !starting, !cancelBatch, !moveUnavailable, checkSource(), let location, targetIsCurrent, checkPickedDirectory() else { return }
        while decisionIndex < pendingFiles.count {
            let file = pendingFiles[decisionIndex]
            let name = file.suggestedName
            let key = nameRules.key(name)
            if reservedNames.contains(key) {
                // A reservation from an earlier choice is never replaceable,
                // even if there was also an existing file with that basename.
                let listedFile = items.contains { !$0.isDir && $0.name.utf8.elementsEqual(name.utf8) }
                let eligible = !sampleSource && !selectedNames.contains(key) && (downloading || (!sameParent && listedFile))
                let target = TransferTarget(location: location, directory: directory, name: name)
                conflict = ConflictDecision(name: name, proposedName: nameRules.keepBoth(name, reserved: reservedNames),
                                            approval: eligible ? model.replacement(for: target, from: plan.source) : nil, index: decisionIndex)
                return
            }
            batch.choices.append(.init(file: file, destinationName: name))
            reservedNames.insert(key)
            selectedNames.insert(key)
            decisionIndex += 1
        }
        scheduleBatch()
    }

    private func scheduleBatch() {
        guard showingPicker, !starting, !moveUnavailable, checkSource(), targetIsCurrent else { return }
        let id = UUID()
        batchID = id
        starting = true
        Task { await startBatch(id) }
    }

    private func decide(_ decision: ConflictDecision, name: String, replace: Bool) {
        guard conflict?.id == decision.id, decisionIndex == decision.index, checkSource(),
              pendingFiles.indices.contains(decision.index), !replace || (!sampleSource && decision.approval != nil) else { return }
        guard targetIsCurrent, checkPickedDirectory() else { conflict = nil; return }
        if replace, let approval = decision.approval, model.replacement(for: approval.target, from: plan.source) != approval {
            batch.choices = []
            conflict = nil
            batch.startError = TransferText.changed(name)
            return
        }
        batch.choices.append(.init(file: pendingFiles[decision.index], destinationName: name,
                                   approval: replace ? decision.approval : nil))
        let key = nameRules.key(name)
        reservedNames.insert(key)
        selectedNames.insert(key)
        finishDecision(decision)
    }

    private func skip(_ decision: ConflictDecision) {
        guard conflict?.id == decision.id, decisionIndex == decision.index else { return }
        finishDecision(decision)
    }

    private func finishDecision(_ decision: ConflictDecision) {
        decisionIndex = decision.index + 1
        continueDecisions = true
        conflict = nil
    }

    private func startBatch(_ id: UUID) async {
        defer {
            if batchID == id { batchID = nil; starting = false }
        }
        guard batchID == id, !Task.isCancelled, let target, accepts(target.location), validEmailPlan, checkSource(), targetIsCurrent,
              !moveUnavailable, checkPickedDirectory(), checkMoveSelection(batch.choices.map(\.file)) else { return }
        let location = target.location
        let sendOwner = target.session?.ownerID
        guard !emailSource || directory.isEmpty || directory.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy({ EmailCopyAdapter.isSafeLeaf(String($0)) }) else { return }
        let targetDirectory = directory
        let selectedDirectory = pickedDirectory
        let sampleDownload = downloading && sampleSource
        guard batch.begin(from: plan.source, to: target, directory: targetDirectory, selected: selectedDirectory, in: model) else { return }
        for choice in batch.choices {
            guard batchID == id, !Task.isCancelled, checkSource(), target.isCurrent(in: model), checkPickedDirectory() else { return }
            do {
                if emailSource && !EmailCopyAdapter.isSafeLeaf(choice.destinationName) {
                    throw EngineFailure(code: "invalid-name", message: "", data: nil)
                }
                pendingRetry = plan.retryJob?.attempt
                defer { if batchID == id { pendingRetry = nil } }
                try await model.startTransfer(action: plan.action, name: choice.file.name, source: plan.source,
                                              sourceDirectory: plan.sourceDirectory, destination: location, destinationDirectory: targetDirectory,
                                              replace: choice.approval != nil, destinationName: choice.destinationName, sourcePath: choice.file.path,
                                              destinationChat: telegram ? destinationTitle : nil, intent: plan.intent, googleDrivePDF: plan.googleDrivePDF,
                                              retrying: plan.retryJob, approval: choice.approval,
                                              expectedMoveSource: plan.moveSelection?[choice.file.name], expectedTelegramAccountID: sendOwner,
                                              telegramDownloadSession: plan.telegramDownloadSession,
                                              telegramMusic: choice.file.path.flatMap { plan.telegramMusic[$0] },
                                              pickedDirectory: selectedDirectory)
                guard batchID == id else { return }
                batch.admitted()
            } catch is CancellationError {
                return
            } catch let issue as DropboxSampleDownloadIssue {
                guard batchID == id else { return }
                // The file may already be present. End this picker rather than
                // feeding the committed item back into the conflict/retry flow.
                terminalDownloadIssue = issue
                return
            } catch {
                if plan.action == "move", (error as? EngineFailure)?.code == "move-unavailable" {
                    moveRefused = true
                    return
                }
                if plan.retryJob != nil, !checkSource() { return }
                guard batchID == id, target.isCurrent(in: model), checkPickedDirectory() else { return }
                // Refresh before a retry so newly created conflicts get a fresh decision.
                if choice.approval != nil, (error as? EngineFailure)?.code == "exists" {
                    await load()
                    batch.startError = TransferText.changed(choice.destinationName)
                } else if downloading {
                    if sampleDownload {
                        guard showingPicker, batchID == id, !Task.isCancelled, validSource else { return }
                    }
                    await load()
                    if sampleDownload {
                        guard showingPicker, batchID == id, !Task.isCancelled, validSource else { return }
                    }
                    showDownloadStartFailure(choice.file.name, error: error)
                } else {
                    batch.failedToStart(choice.file.name)
                    do {
                        let refreshed = try await model.list(location: location, path: targetDirectory)
                        guard batchID == id, target.isCurrent(in: model), checkPickedDirectory() else { return }
                        showListing(refreshed, at: location, directory: targetDirectory)
                    } catch {
                        guard batchID == id, target.isCurrent(in: model), copyDestination else { return }
                        loaded = false
                        items = []
                        message = FileText.listing(error, name: model.title(for: location), isConnection: true).message
                    }
                }
                return
            }
        }
        dismiss()
    }

    private func showDownloadStartFailure(_ filename: String, error: Error) {
        let failure = error as? EngineFailure
        if plan.googleDrivePDF {
            if let problem = error as? GoogleDriveSample.PDFProblem {
                terminalPDFProblem = problem
                return
            }
            let code = failure?.code == "low-space" ? "disk-full" : failure?.code ?? ""
            let detail = FileText.downloadFailure(code: code, message: failure?.message ?? "") ?? DropboxSample.errorDetail
            message = "\(GoogleDriveSample.pdfExportFailure)\n\(detail)"
            sampleContentFailed = true
            return
        }
        if failure?.code == "sample-content", model.sampleService(for: plan.source) == .oneDriveSample {
            sampleContentFailed = true
            message = OneDriveSample.openTitle(filename)
            return
        }
        let reason = FileText.downloadFailure(code: failure?.code ?? "", message: failure?.message ?? "")
            ?? String(localized: "Try again for the remaining files, or cancel and keep your selection.")
        message = String(localized: "Couldn’t Download “\(filename)”\n\(reason)")
    }

    private func createFolder() async {
        guard checkSource(), !sampleSource, let location, targetIsCurrent, !moveUnavailable,
              checkPickedDirectory(), checkMoveSelection(pendingFiles) else { return }
        let name = newFolderName
        let destinationDirectory = directory
        if let problem = NameRules.problem(for: name) { creationError = problem; return }
        if downloading && (location != .local || DownloadDestination.directoryURL(root: model.localRoot, path: destinationDirectory) == nil) {
            creationError = String(localized: "Choose a folder on this device and try again.")
            return
        }
        loading = true
        do {
            try await model.mutate(op: "mkdir", location: location, path: joined(destinationDirectory, name), isDir: true)
            guard targetIsCurrent, checkPickedDirectory() else { loading = false; return }
            directory = joined(destinationDirectory, name)
            pickedDirectory = model.pickedDirectoryBinding(location, directory: directory)
            await load()
            if downloading || copyDestination { destinationFocused = true }
        } catch {
            loading = false
            creationError = FileText.change(error, fallback: "The folder couldn't be created. Check the name and your access to this location.")
        }
    }

    private func joined(_ parent: String, _ name: String) -> String { parent.isEmpty ? name : parent + "/" + name }
    private func parent(_ path: String) -> String { let result = (path as NSString).deletingLastPathComponent; return result == "." ? "" : result }
}

struct TransfersView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var retryPlan: TransferPlan?
    @State private var retryUnavailable = false
    @State private var path = NavigationPath()
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var orderedJobs: [TransferJob] {
        model.visibleTransfers.filter(\.isActive) + model.visibleTransfers.filter { !$0.isActive }
    }
    private var isEmpty: Bool { model.visibleTransfers.isEmpty && model.offlineCacheJob == nil }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    Text("Keep Wharf open during transfers.").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                        .listRowBackground(WharfColor.card)
                }
                // At accessibility sizes the info card fills most of the
                // sheet, so the empty state follows it in the list's flow and
                // scrolls with it instead of being drawn over it.
                if isEmpty && dynamicTypeSize.isAccessibilitySize {
                    Section {
                        ContentUnavailableView {
                            Label("No Transfers", systemImage: "arrow.left.arrow.right")
                        } description: {
                            Text("Files you copy, move, download or send appear here.").foregroundStyle(WharfColor.mutedForeground)
                        }
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets())
                    }
                }
                if let job = model.offlineCacheJob, job.active { cacheRow(job) }
                ForEach(orderedJobs) { job in jobRow(job) }
                if let job = model.offlineCacheJob, !job.active { cacheRow(job) }
            }
            .listStyle(.insetGrouped)
            .wharfEmptyState(when: isEmpty && !dynamicTypeSize.isAccessibilitySize) {
                WharfEmptyState("No Transfers", systemImage: "arrow.left.arrow.right",
                                description: Text("Files you copy, move, download or send appear here."))
            }
            .navigationTitle("Transfers")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(TransferText.clearFinishedTitle(for: dynamicTypeSize)) { model.clearFinished() }
                        .accessibilityLabel("Clear Finished")
                        .disabled(!model.hasFinishedTransfers)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .navigationDestination(for: CompletedFileRoute.self) { route in
                let current = route.isOffered(in: model)
                if current || route.isDownload {
                    // For Files, recheck the directory on navigation, not when rendering history.
                    FolderView(location: route.folder.location, path: route.folder.path,
                               highlightedName: current ? route.highlightedName : nil, revealDownloadedFile: current && route.isDownload,
                               pickedReveal: route.pickedDirectory == nil ? nil : route)
                } else {
                    ContentUnavailableView("Folder Unavailable", systemImage: "folder",
                                           description: Text(verbatim: TransferFolderLink.unlinkedMessage))
                }
            }
            .navigationDestination(for: FolderRoute.self) { route in
                FolderView(location: route.location, path: route.path)
            }
            .sheet(item: $retryPlan) { plan in DestinationPicker(plan: plan) }
            .alert("Retry Unavailable", isPresented: $retryUnavailable) {
                Button("OK") { }
            } message: { Text(verbatim: TransferText.reselectFile) }
        }
        .environment(\.pushFolder, PushFolderAction(stack: "transfers") { path.append($0) })
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        // Opaque at both detents: on glass the rows' grey text fell to 3.9:1.
        .presentationBackground(WharfColor.page)
    }

    private var retryTip: some View {
        Text("Retry starts the transfer over.")
            .font(.footnote).foregroundStyle(WharfColor.mutedForeground)
    }

    private func jobRow(_ job: TransferJob) -> some View {
        let pdfExport = job.id.hasPrefix(GoogleDriveSample.exportPrefix)
        let kind = TransferKind.of(action: job.action, download: job.intent == .download, pdfExport: pdfExport,
                                   toTelegram: model.isTelegramSend(job))
        let title = pdfExport ? job.destinationName : job.name
        let status = kind.statusSymbol(job.state)
        let outcome = kind.outcome(job)
        let statusTitle = Text(verbatim: outcome?.title ?? kind.status(job.state))
        return VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: title).font(.headline)
                .accessibilityIdentifier("transfer-job-name")
            Text(verbatim: kind.verb).font(.subheadline)
            Text(verbatim: sourceLine(job)).font(.footnote).foregroundStyle(WharfColor.mutedForeground).fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(Text(verbatim: sourceLine(job, spoken: true)))
            Text(verbatim: destinationLine(job)).font(.footnote).foregroundStyle(WharfColor.mutedForeground).fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(Text(verbatim: destinationLine(job, spoken: true)))
            if kind == .move, let outcome {
                // Give VoiceOver one warning, including what to check, before any actions.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: status.name).foregroundStyle(WharfColor.error).accessibilityHidden(true)
                    statusTitle.foregroundStyle(Color.primary)
                        .accessibilityValue(Text(verbatim: outcome.detail))
                }
            } else {
                WharfStatusLabel(statusTitle, systemImage: status.name, tone: status.tone)
                    .labelStyle(TransferLabelStyle())
                    .accessibilityLabel(statusTitle, isEnabled: outcome != nil)
            }
            if job.isActive {
                Group {
                    if let total = job.total, total > 0 {
                        ProgressView(value: min(Double(job.bytes), Double(total)), total: Double(total))
                    } else { ProgressView() }
                }
                .tint(WharfColor.accent)
                .accessibilityLabel(Text(verbatim: title))
                .accessibilityValue(Text(verbatim: TransferText.progressValue(bytes: job.bytes, total: job.total)))
                Group {
                    if let total = job.total, total > 0 {
                        Text("\(FileText.bytes(job.bytes)) of \(FileText.bytes(total))")
                    } else { Text(FileText.bytes(job.bytes)) }
                }
                .font(.caption).foregroundStyle(WharfColor.mutedForeground)
                // Spoken as the progress bar's value.
                .accessibilityHidden(true)
                if job.canCancel { cancelAction(job, title: title) }
                else { Text("Copy confirmed. Removing the original…").font(.footnote) }
            }
            if let reason = outcome?.detail ?? transferFailure(job) {
                Text(verbatim: reason).font(.footnote).foregroundStyle(WharfColor.error)
                    .accessibilityHidden(kind == .move && outcome != nil) // Spoken with the status.
            }
            switch TransferFolderLink.offer(job, in: model) {
            case .hidden: EmptyView()
            case .unlinked:
                Text(verbatim: TransferFolderLink.unlinkedMessage).font(.footnote).foregroundStyle(WharfColor.mutedForeground)
            case .available(let route):
                NavigationLink(value: route) {
                    Label { Text("Show in Folder") } icon: {
                        Image(systemName: "folder").foregroundStyle(WharfColor.accent)
                    }
                        .labelStyle(TransferLabelStyle())
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                // One element with the link's full 44 pt frame, not the text's.
                .accessibilityElement(children: .combine)
                .accessibilityLabel(Text(verbatim: TransferText.showInFolder(job)))
            }
            if job.state == "canceled", kind != .send {
                if kind != .move, job.sourcePresent == true { Text("The original is still in its source folder.").font(.footnote) }
                if job.destinationExists == true { Text("A file remains at the destination. Check it before retrying.").font(.footnote) }
            }
            if model.canStartRetry(job) {
                retryTip
                Button("Retry") {
                    if let plan = model.retry(job) { retryPlan = plan }
                    else { retryUnavailable = true }
                }
                .buttonStyle(.wharfRowAction)
                .accessibilityLabel("Retry \(title)")
                .accessibilityHint("Opens the destination picker.")
            } else if ["failed", "canceled"].contains(job.state), kind != .send, outcome == nil,
                      job.retryRestriction != .superseded, !model.isSampleHistory(job) {
                if model.isTelegramDownload(job) || model.isTelegram(job.source) || job.id.hasPrefix("telegram-") {
                    Text("Choose the file again in the original chat.").font(.footnote)
                } else {
                    Text(verbatim: TransferText.reselectFile).font(.footnote)
                }
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .listRowBackground(WharfColor.card)
    }

    private func cacheRow(_ job: OfflineCacheJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if job.active {
                Text("Caching “\(job.name)”").font(.headline)
            } else if job.state == .failed {
                Text("Couldn’t Cache “\(job.name)”").font(.headline)
            } else {
                Text(verbatim: job.name).font(.headline)
            }
            Text("Offline Playback").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
            if job.active {
                if job.state == .waiting && !job.canceling { WharfStatusLabel("Waiting", systemImage: "clock", tone: .active).labelStyle(TransferLabelStyle()) }
                if job.state == .copying && !job.canceling {
                    ProgressView(value: Double(job.copied), total: Double(job.fixture.bytes))
                        .tint(WharfColor.accent)
                        .accessibilityLabel(Text(verbatim: job.name))
                        .accessibilityValue(Text(verbatim: TransferText.progressValue(bytes: job.copied, total: job.fixture.bytes)))
                    Text("\(FileText.bytes(job.copied)) of \(FileText.bytes(job.fixture.bytes))").font(.caption)
                        .foregroundStyle(WharfColor.mutedForeground)
                        .accessibilityHidden(true)
                } else { ProgressView().accessibilityLabel(Text(verbatim: job.name)) }
                Button("Cancel Transfer", role: .destructive) { model.suspendOfflineFill() }
                    .buttonStyle(.wharfRowAction)
                    .disabled(job.canceling).accessibilityLabel("Cancel Transfer for \(job.name)")
            } else if job.state == .completed {
                if model.offlinePlayback.contains(scope: job.scope, revision: job.fixture.sha256) {
                    WharfStatusLabel("Ready to Play Offline", systemImage: "checkmark.circle.fill", tone: .success).labelStyle(TransferLabelStyle())
                } else { WharfStatusLabel("Completed", systemImage: "checkmark.circle.fill", tone: .success).labelStyle(TransferLabelStyle()) }
            } else {
                if job.state == .canceled {
                    let status = TransferKind.canceledSymbol
                    WharfStatusLabel("Canceled", systemImage: status.name, tone: status.tone).labelStyle(TransferLabelStyle())
                }
                if let failure = job.failure, job.state == .failed {
                    Text(verbatim: OfflineCacheIssue.make(failure, limit: model.offlinePlayback.limitBytes).message)
                        .font(.footnote).foregroundStyle(WharfColor.error)
                }
                if job.failure != "status-unknown", let file = job.file, model.canCacheForOffline(file) {
                    retryTip
                    Button("Retry") { model.retryOfflineFill(job) }
                        .buttonStyle(.wharfRowAction)
                        .accessibilityLabel("Retry \(job.name)")
                }
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .listRowBackground(WharfColor.card)
    }

    @ViewBuilder
    private func cancelAction(_ job: TransferJob, title: String) -> some View {
        let cancellation = model.transferCancellations[job.attempt]
        if cancellation == .requesting || cancellation == .awaitingStatus {
            Text("Canceling…").font(.footnote)
                .accessibilityLabel("Canceling transfer for \(title)")
        } else {
            if cancellation == .failed {
                Text("Wharf couldn’t confirm cancellation. Try again.").font(.footnote).foregroundStyle(WharfColor.error)
            }
            Button("Cancel Transfer", role: .destructive) { Task { await model.cancel(job) } }
                .buttonStyle(.wharfRowAction)
                .accessibilityLabel("Cancel Transfer for \(title)")
        }
    }

    private func transferFailure(_ job: TransferJob) -> String? {
        guard job.state == "failed" else { return nil }
        if job.intent == .download {
            return FileText.downloadFailure(code: job.code, message: job.message)
                ?? (job.state == "failed" ? String(localized: "Try again.") : nil)
        }
        return FileText.transferFailure(code: job.code, message: job.message, toTelegram: model.isTelegramSend(job), moving: job.action == "move")
    }

    private func sourceLine(_ job: TransferJob, spoken: Bool = false) -> String {
        if let source = TransferText.telegramDownload(job, model: model, spoken: spoken, resolve: { location, path in
            model.telegramDestinationSummary(location: location, path: path)
        }) { return source }
        if EmailCopyAdapter.owns(job.id) || job.id.hasPrefix(OneDriveSample.downloadPrefix) || job.id.hasPrefix(GoogleDriveSample.downloadPrefix) {
            return String(localized: "From: \(job.sourceLabel)")
        }
        if job.source == .shareInbox { return String(localized: "From Save to Wharf") }
        let parent = (job.sourcePath as NSString).deletingLastPathComponent
        let directory = parent == "." ? "" : parent
        let chat: String?
        if model.isTelegram(job.source) {
            chat = model.telegramDestinationSummary(location: job.source, path: directory)
        } else if (job.id.hasPrefix("telegram-") && !model.isTelegramSend(job)) || (try? TelegramRoute.decode(job.sourcePath))?.media != nil {
            chat = job.sourceLabel
        } else {
            chat = nil
        }
        return TransferText.source(label: job.sourceLabel, directory: directory, chat: chat, spoken: spoken)
    }

    private func destinationLine(_ job: TransferJob, spoken: Bool = false) -> String {
        let chat: String?
        if model.isTelegramSend(job) {
            chat = model.telegramSendLabel(job)
        } else {
            chat = nil
        }
        return TransferText.destination(label: job.destinationLabel, directory: job.destinationDirectory, name: job.destinationName, chat: chat, spoken: spoken)
    }
}

/// At accessibility sizes the list's wide icon slot squeezed the status word
/// until it hyphenated ("Complet-ed"); there the icon sits 8 pt before the
/// text instead. Other sizes keep the list's own label layout.
private struct TransferLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View { Content(configuration: configuration) }

    private struct Content: View {
        let configuration: LabelStyleConfiguration
        @Environment(\.dynamicTypeSize) private var dynamicTypeSize

        var body: some View {
            if dynamicTypeSize.isAccessibilitySize {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    configuration.icon
                    configuration.title
                }
            } else {
                Label(configuration)
            }
        }
    }
}

private extension View {
    /// Inside a List button the row's chevron would take the button tint
    /// (`.tertiary` of the accent); keep it the system's grey.
    func destinationRowLabel() -> some View { foregroundStyle(Color.primary) }
}

enum TransferFolderLink: Equatable {
    case hidden, unlinked, available(CompletedFileRoute)

    static let unlinkedMessage = String(localized: "The original destination is no longer linked.")

    /// A visible/spoken offer is not permission to open a picked folder.
    /// Rendering history must not resolve bookmarks or probe Files providers.
    @MainActor static func offer(_ job: TransferJob, in model: AppModel) -> Self {
        guard job.state == "completed" || job.code == "source-delete" else { return .hidden }
        if model.isTelegramSend(job) {
            guard model.allowsFolderRoute(job.destination), model.currentSendDestination(job) else { return .hidden }
        } else if case .connection = job.destination {
            guard model.allowsFolderRoute(job.destination), job.retryRestriction != .staleLocation else { return .unlinked }
        }
        if job.intent == .download, DownloadDestination.completedFile(job, root: model.localRoot) == nil { return .hidden }
        let digest = model.destinationFolderDigest(job.destination)
        if case .folder = job.destination {
            guard let digest, job.destinationFolderDigest == digest, job.pickedDirectory != nil,
                  job.retryRestriction != .staleLocation else { return .unlinked }
        }
        return .available(CompletedFileRoute(attempt: job.attempt,
                                             folder: FolderRoute(location: job.destination, path: job.destinationDirectory),
                                             name: job.destinationName, folderDigest: digest, isDownload: job.intent == .download,
                                             pickedDirectory: job.pickedDirectory))
    }

    /// Only at user-initiated open. Legacy records never learn a new binding.
    @MainActor static func resolve(_ job: TransferJob, in model: AppModel) -> Self {
        let candidate = offer(job, in: model)
        guard case .available(let route) = candidate, case .folder = route.folder.location else { return candidate }
        guard let expected = route.pickedDirectory,
              model.pickedDirectoryBinding(route.folder.location, directory: route.folder.path) == expected else { return .unlinked }
        return candidate
    }
}

struct CompletedFileRoute: Hashable {
    let attempt: TransferJob.Attempt
    let folder: FolderRoute
    let name: String
    let folderDigest: Data?
    let isDownload: Bool
    let pickedDirectory: PickedDirectoryBinding?

    /// The engine doesn't return an installed leaf identity for Files. Even
    /// in the original directory a namesake is not proof of the copied file.
    var highlightedName: String? {
        if case .folder = folder.location { return nil }
        return name
    }

    @MainActor func isOffered(in model: AppModel) -> Bool {
        guard let job = model.visibleTransfers.first(where: { $0.attempt == attempt }) else { return false }
        return TransferFolderLink.offer(job, in: model) == .available(self)
    }

    /// Navigation can outlive both the row and the binding that produced it.
    @MainActor func isCurrent(in model: AppModel) -> Bool {
        guard let job = model.visibleTransfers.first(where: { $0.attempt == attempt }) else { return false }
        return TransferFolderLink.resolve(job, in: model) == .available(self)
    }
}
