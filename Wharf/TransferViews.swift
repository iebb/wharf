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
    var names: [String] { [name] + additionalNames }

    struct File: Equatable {
        let name: String
        let path: String?
        let suggestedName: String
    }

    var files: [File] {
        names.enumerated().map { index, key in
            let actualName = intent == .download ? sourceFileNames[key] ?? key : key
            return File(name: actualName, path: sourcePaths[key],
                        suggestedName: googleDrivePDF ? GoogleDriveSample.pdfName(actualName) : (intent == .download && index == 0 ? retryName ?? actualName : actualName))
        }
    }

    static func googleDriveFile(_ item: EngineItem, source: LocationRef, directory: String, pdf: Bool) -> Self {
        TransferPlan(action: "copy", name: item.name, source: source, sourceDirectory: directory,
                     sourcePaths: [item.name: item.path], intent: .download, googleDrivePDF: pdf)
    }

    static func retrying(_ job: TransferJob) -> TransferPlan {
        if EmailCopyAdapter.owns(job.id) {
            return TransferPlan(action: "copy", name: job.name, source: job.source, sourceDirectory: "",
                                sourcePaths: [job.name: job.sourcePath])
        }
        let parent = (job.sourcePath as NSString).deletingLastPathComponent
        let isDownload = job.intent == .download
        return TransferPlan(action: job.action, name: job.name, source: job.source, sourceDirectory: parent == "." ? "" : parent,
                            sourcePaths: isDownload ? [job.name: job.sourcePath] : [:],
                            retryDirectory: isDownload ? job.destinationDirectory : nil,
                            retryName: isDownload ? job.destinationName : nil, intent: job.intent)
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
/// never by its routing path.
enum TransferText {
    static func source(label: String, directory: String, chat: String?) -> String {
        if let chat { return String(localized: "From \(chat)") }
        return String(localized: "From: \(label) / \(directory.isEmpty ? String(localized: "Root") : directory)")
    }

    static func destination(label: String, directory: String, name: String, chat: String?) -> String {
        if let chat { return String(localized: "To \(chat)") }
        return String(localized: "To: \(label) / \(directory.isEmpty ? String(localized: "Root") : directory) / \(name)")
    }
}

struct DestinationPicker: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let plan: TransferPlan
    @State private var location: LocationRef?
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
    @State private var showingPicker = false
    @State private var remainingFiles: [TransferPlan.File]?
    @State private var choices: [TransferChoice] = []
    @State private var decisionIndex = 0
    @State private var reservedNames: Set<String> = []
    @State private var selectedNames: Set<String> = []
    @State private var caseSensitiveNames = true
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var creationError: String?
    @State private var loadID = UUID()
    @State private var confirmSend = false
    @State private var telegramRows: [TelegramRow] = []
    @State private var telegramNext: TelegramCursor?
    @State private var telegramStack: [String] = []
    /// A Telegram chat directory's List or Grid, shared with the browser.
    @State private var directoryView = FolderMediaState()
    @State private var visible = VisibleChats()
    @State private var viewportHeight: CGFloat = 0
    init(plan: TransferPlan) {
        self.plan = plan
        _location = State(initialValue: plan.intent == .download ? .local : nil)
        _directory = State(initialValue: plan.intent == .download ? plan.retryDirectory ?? "" : "")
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
        model.allowsFolderRoute(plan.source) && (!sampleSource || (downloading && plan.action == "copy"))
    }
    private func accepts(_ target: LocationRef) -> Bool {
        (!downloading || target == .local) && model.isWritableDestination(target)
            && (!(emailSource || plan.action == "move") || !model.isTelegram(target))
    }
    private var telegram: Bool { location.map(model.isTelegram) ?? false }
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
    private var primary: DestinationPrimaryState {
        // Send Here only inside a chat or topic.
        let valid = location.map(accepts) == true && validEmailPlan && validSource && loaded && !loading && !starting && terminalDownloadIssue == nil && terminalPDFProblem == nil && conflict == nil && !(sameParent && plan.action == "move") && (!telegram || telegramScope.isChat)
        return .resolve(valid: valid, writability: writability)
    }
    private var sendTitle: String {
        pendingFiles.count == 1 ? String(localized: "Send “\(pendingFiles.first?.name ?? plan.name)” to “\(destinationTitle)”?") : String(localized: "Send \(pendingFiles.count) Files to “\(destinationTitle)”?")
    }

    private struct ConflictDecision: Identifiable {
        let id = UUID()
        let name: String
        let proposedName: String
        let canReplace: Bool
        let index: Int
    }

    private struct TransferChoice {
        var file: TransferPlan.File
        var destinationName: String
        var replace: Bool
    }
    private var pendingFiles: [TransferPlan.File] { remainingFiles ?? plan.files }
    private var pickerTitle: String {
        if plan.googleDrivePDF { return String(localized: "Export PDF To") }
        if downloading { return String(localized: "Download To") }
        let verb = plan.action == "move" ? "Move" : "Copy"
        return plan.names.count == 1 ? "\(verb) “\(plan.name)” To" : "\(verb) \(plan.names.count) Items To"
    }

    private var primaryTitle: LocalizedStringKey {
        if plan.googleDrivePDF { return "Export Here" }
        if downloading { return "Download Here" }
        return telegram ? "Send Here" : (plan.action == "move" ? "Move Here" : "Copy Here")
    }

    private var primaryHint: Text {
        if primary.showsReadOnlyLine { return Text(DestinationPrimaryState.readOnlyLine) }
        if downloading { return directory.isEmpty ? Text(model.deviceName) : Text("\(model.deviceName) / \(directory)") }
        return Text(verbatim: "")
    }

    private var usesDownloadActionColors: Bool { downloading && primary.enabled }

    private var primaryButton: some View {
        Button {
            if telegram { confirmSend = true } else { prepareDecisions() }
        } label: {
            Group {
                if usesDownloadActionColors {
                    Text(primaryTitle).foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
                } else {
                    Text(primaryTitle)
                }
            }
            .frame(maxWidth: .infinity, minHeight: downloading ? 44 : nil)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!primary.enabled)
        .accessibilityHint(primaryHint)
        .accessibilityIdentifier("google-drive-sample-export-here", isEnabled: plan.googleDrivePDF)
    }

    private var sameParent: Bool { location == plan.source && directory == plan.sourceDirectory }

    var body: some View {
        if validSource {
            activePicker
        } else {
            NavigationStack {
                ContentUnavailableView("Connection Unavailable", systemImage: "folder")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                    }
            }
        }
    }

    private var activePicker: some View {
        NavigationStack {
            pickerContents
            .safeAreaInset(edge: .top) {
                if !validEmailPlan {
                    Text("This attachment can't be copied. Open it again and check that its name is valid.")
                        .font(.footnote).foregroundStyle(.secondary).padding()
                }
            }
            .disabled(starting || loading)
            .navigationTitle(pickerTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() }.disabled(starting) }
                // Changing the layout never chooses, sends or dismisses.
                if telegramDirectory && directoryView.isDirectory {
                    ToolbarItem(placement: .topBarTrailing) {
                        ViewOptionsButton(state: directoryView, items: [], fallback: .list, listSort: { EmptyView() }, allowedChoices: DirectoryView.choices)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    if primary.showsReadOnlyLine {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Image(systemName: "lock.fill").font(.system(size: 12))
                            Text(DestinationPrimaryState.readOnlyLine).fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: .infinity)
                        // Read once, as the primary's hint.
                        .accessibilityHidden(true)
                    }
                    if usesDownloadActionColors {
                        primaryButton.tint(colorScheme == .dark ? WharfColor.accent : WharfColor.primaryAction)
                    } else {
                        primaryButton
                    }
                }
                .padding().frame(maxWidth: .infinity).background(.bar)
            }
            .confirmationDialog(sendTitle, isPresented: $confirmSend, titleVisibility: .visible) {
                Button(pendingFiles.count == 1 ? "Send File" : "Send \(pendingFiles.count) Files") {
                    choices = pendingFiles.map { TransferChoice(file: $0, destinationName: $0.name, replace: false) }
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
                FileConflictSheet(name: decision.name, proposedName: decision.proposedName, canReplace: decision.canReplace, keepBothOrCancel: plan.googleDrivePDF) { answer in
                    switch answer {
                    case .replace: decide(decision, name: decision.name, replace: true)
                    case .keepBoth: decide(decision, name: decision.proposedName, replace: false)
                    case .skip: skip(decision)
                    case .cancel: choices = []; cancelBatch = true; conflict = nil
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

    /// Both representations share the loaded destinations and pending files.
    /// Grid is an unboxed ScrollView on the system background; List keeps the
    /// picker's own style. Each has its own reader for the anchor.
    private var pickerContents: some View {
        ZStack {
            if telegramGrid {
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

    @ViewBuilder
    private var pickerRows: some View {
        if let location {
            Section {
                if downloading {
                    downloadSummary
                    if !sampleSource && !primary.showsReadOnlyLine { newFolderButton }
                    if !directory.isEmpty { Button("Go Up", systemImage: "chevron.up") { openLocalFolder(parent(directory)) } }
                } else {
                    Button("Choose Another Location") { self.location = nil; loaded = false; message = nil }
                    if !sampleSource && !telegram && !primary.showsReadOnlyLine { newFolderButton }
                    Text(model.title(for: location)).font(.headline)
                    if telegram {
                        if !directory.isEmpty {
                            Text(verbatim: destinationTitle).font(.footnote).foregroundStyle(.secondary)
                            Button("Go Up") { directory = telegramStack.popLast() ?? ""; Task { await load() } }
                        }
                    } else if !directory.isEmpty {
                        Text(directory).font(.footnote).foregroundStyle(.secondary)
                        Button("Go Up") { directory = parent(directory); Task { await load() } }
                    }
                }
            }
            if loading { ProgressView("Loading Files…") }
            if let message {
                Text(message).foregroundStyle(.red)
                if sampleContentFailed && loaded {
                    Button("Try Again") { prepareDecisions() }.disabled(!primary.enabled)
                } else if !downloading || !loaded { Button("Try Again") { Task { await load() } } }
            }
            if telegram {
                telegramDestinations
            } else {
                let folders = items.filter { $0.isDir && (!emailSource || EmailCopyAdapter.isSafeLeaf($0.name)) }
                ForEach(folders) { item in
                    Button {
                        let path = joined(directory, item.name)
                        if downloading { openLocalFolder(path) } else { directory = path; Task { await load() } }
                    } label: {
                        if downloading {
                            HStack {
                                Label(item.name, systemImage: "folder").frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
                            }
                        } else { Label(item.name, systemImage: "folder") }
                    }
                }
                if loaded && folders.isEmpty {
                    if downloading { Text("No Folders").foregroundStyle(WharfColor.mutedForeground) }
                    else { Text("No Folders").foregroundStyle(.secondary) }
                }
            }
            if sameParent && !downloading {
                Text(plan.action == "move" ? "Choose a different folder. Moving files to their current folder makes no change." : "Keep Both creates a second copy here. Replacing the source file with itself isn't available.").font(.footnote)
            }
        } else if !downloading {
            Section("Locations") {
                Button(model.deviceName) { choose(.local) }
                ForEach(model.pickedFolders) { folder in Button(folder.name) { choose(.folder(folder.id)) } }
            }
            Section("Connections") {
                ForEach(model.visibleConnections.filter { accepts(.connection($0.id)) }) { connection in Button(connection.name) { choose(.connection(connection.id)) } }
            }
        }
    }

    private var newFolderButton: some View {
        Button("New Folder", systemImage: "folder.badge.plus") { newFolderName = ""; showNewFolder = true }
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
                if let retryName = plan.retryName, retryName != pendingFiles[0].name {
                    Text("Save as “\(retryName)”.").font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
                }
            } else {
                Text("Wharf saves copies on this device. The originals stay where they are.").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                Text("\(pendingFiles.count) files").font(.subheadline)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func openLocalFolder(_ path: String) {
        directory = path
        items = []; loaded = false; loading = true; message = nil
        Task {
            await load()
            destinationFocused = true
        }
    }

    private func choose(_ target: LocationRef) {
        guard accepts(target) else { return }
        location = target; directory = ""; telegramStack = []
        Task {
            await load()
            // Saved Messages is the proposed Telegram target; Go Up reaches the other chats.
            if model.isTelegram(target), location == target, directory.isEmpty,
               let saved = telegramRows.first(where: { $0.kind == .saved }) {
                openTelegram(saved)
            }
        }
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
        if telegramNext != nil {
            Button("Loading More…") { Task { await loadMoreTelegram() } }
                .task(id: telegramNext) { await loadMoreTelegram() }
        }
    }

    /// Buttons use the same stable IDs in List and Grid. The geometry test
    /// tracks the first visible chat rather than LazyVGrid's preloaded cells.
    private func destinationButton(_ row: TelegramRow, grid: Bool) -> some View {
        Button { openTelegram(row) } label: { TelegramChatLabel(row: row, location: location, tile: grid) }
            .buttonStyle(.plain)
            .id(row.id)
            .onGeometryChange(for: Bool.self) { geometry in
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

    private func loadMoreTelegram() async {
        guard let location, let cursor = telegramNext, !loading else { return }
        let requestID = loadID
        let requestedDirectory = directory
        do {
            let page = try await model.telegramPage(location: location, path: requestedDirectory, query: "", cursor: cursor)
            guard loadID == requestID, directory == requestedDirectory else { return }
            var seen = Set(telegramRows.map(\.id))
            telegramRows.append(contentsOf: page.rows.filter { seen.insert($0.id).inserted })
            telegramNext = page.next
        } catch {
            guard loadID == requestID else { return }
            telegramNext = nil
            message = TelegramProblem.from(error).message()
        }
    }

    private func load() async {
        guard let location, accepts(location) else { return }
        let requestID = UUID()
        loadID = requestID
        let requestedDirectory = directory
        loading = true; loaded = false; message = nil; sampleContentFailed = false
        defer { if loadID == requestID { loading = false } }
        do {
            if model.isTelegram(location) {
                if !((try? TelegramScope(path: requestedDirectory))?.isChat ?? false) {
                    directoryView.begin(model: model, location: location, path: requestedDirectory, directory: true)
                }
                let page = try await model.telegramPage(location: location, path: requestedDirectory, query: "", cursor: nil)
                guard loadID == requestID else { return }
                telegramRows = page.rows; telegramNext = page.next
                items = page.rows.map(\.item)
                loaded = true
                return
            }
            if downloading {
                guard location == .local, let folder = DownloadDestination.directoryURL(root: model.localRoot, path: requestedDirectory) else {
                    throw EngineFailure(code: "notfound", message: "", data: nil)
                }
                caseSensitiveNames = (try? folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) != false
            }
            let result = try await model.list(location: location, path: requestedDirectory)
            guard loadID == requestID else { return }
            items = FileSort.apply(result, key: .name, direction: .ascending)
            loaded = true
        } catch {
            guard loadID == requestID else { return }
            items = []; telegramRows = []; telegramNext = nil
            message = model.isTelegram(location) ? TelegramProblem.from(error).message() : FileText.listing(error, name: model.title(for: location), isConnection: !downloading).message
        }
    }

    private func nameKey(_ name: String) -> String {
        if downloading && !caseSensitiveNames {
            return name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        }
        return name
    }

    private func prepareDecisions() {
        guard primary.enabled else { return }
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
        choices = []; decisionIndex = 0
        continueDecisions = false; cancelBatch = false
        reservedNames = Set(items.map { nameKey($0.name) })
        if downloading, let folder = DownloadDestination.directoryURL(root: model.localRoot, path: directory),
           let entries = try? FileManager.default.contentsOfDirectory(atPath: folder.path) {
            reservedNames.formUnion(entries.map(nameKey))
        }
        selectedNames = []
        advanceDecisions()
    }

    private func advanceDecisions() {
        guard showingPicker, !starting, !cancelBatch, validSource else { return }
        while decisionIndex < pendingFiles.count {
            let file = pendingFiles[decisionIndex]
            let name = file.suggestedName
            let key = nameKey(name)
            if reservedNames.contains(key) {
                let canReplace: Bool
                if sampleSource {
                    canReplace = false
                } else if downloading {
                    canReplace = !selectedNames.contains(key) && model.canReplaceDownloadFile(named: name, directory: directory)
                } else {
                    let existing = items.first { nameKey($0.name) == key }
                    canReplace = !sameParent && existing?.isDir == false
                }
                conflict = ConflictDecision(name: name, proposedName: keepBothName(name), canReplace: canReplace, index: decisionIndex)
                return
            }
            choices.append(TransferChoice(file: file, destinationName: name, replace: false))
            reservedNames.insert(key)
            selectedNames.insert(key)
            decisionIndex += 1
        }
        scheduleBatch()
    }

    private func scheduleBatch() {
        guard showingPicker, !starting, validSource else { return }
        let id = UUID()
        batchID = id
        starting = true
        Task { await startBatch(id) }
    }

    private func keepBothName(_ name: String) -> String {
        if !downloading || caseSensitiveNames { return NameRules.keepBothName(original: name, existing: reservedNames) }
        // Match the volume's name lookup but keep the original case in the new filename.
        var existing = reservedNames
        var candidate = NameRules.keepBothName(original: name, existing: existing)
        while existing.contains(nameKey(candidate)), existing.insert(candidate).inserted {
            candidate = NameRules.keepBothName(original: name, existing: existing)
        }
        return candidate
    }

    private func decide(_ decision: ConflictDecision, name: String, replace: Bool) {
        guard conflict?.id == decision.id, decisionIndex == decision.index, validSource,
              pendingFiles.indices.contains(decision.index), !replace || (!sampleSource && decision.canReplace) else { return }
        choices.append(TransferChoice(file: pendingFiles[decision.index], destinationName: name, replace: replace))
        let key = nameKey(name)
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
        guard batchID == id, !Task.isCancelled, let location, accepts(location), validEmailPlan, validSource else { return }
        guard !emailSource || directory.isEmpty || directory.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy({ EmailCopyAdapter.isSafeLeaf(String($0)) }) else { return }
        let targetDirectory = directory
        let sampleDownload = downloading && sampleSource
        // Remove only the finished position, not all entries with the same name.
        remainingFiles = choices.map(\.file)
        for choice in choices {
            guard batchID == id, !Task.isCancelled, validSource else { return }
            do {
                if emailSource && !EmailCopyAdapter.isSafeLeaf(choice.destinationName) {
                    throw EngineFailure(code: "invalid-name", message: "", data: nil)
                }
                try await model.startTransfer(action: plan.action, name: choice.file.name, source: plan.source,
                                              sourceDirectory: plan.sourceDirectory, destination: location, destinationDirectory: targetDirectory,
                                              replace: choice.replace, destinationName: choice.destinationName, sourcePath: choice.file.path,
                                              destinationChat: telegram ? destinationTitle : nil, intent: plan.intent, googleDrivePDF: plan.googleDrivePDF)
                guard batchID == id else { return }
                remainingFiles?.removeFirst()
            } catch is CancellationError where sampleDownload {
                return
            } catch let issue as DropboxSampleDownloadIssue {
                guard batchID == id else { return }
                // The file may already be present. End this picker rather than
                // feeding the committed item back into the conflict/retry flow.
                terminalDownloadIssue = issue
                return
            } catch {
                // Refresh before a retry so newly created conflicts get a fresh decision.
                if downloading {
                    if sampleDownload {
                        guard showingPicker, batchID == id, !Task.isCancelled, validSource else { return }
                    }
                    await load()
                    if sampleDownload {
                        guard showingPicker, batchID == id, !Task.isCancelled, validSource else { return }
                    }
                    showDownloadStartFailure(choice.file.name, error: error)
                } else {
                    message = "“\(choice.file.name)” couldn't start. Previously started files remain in Transfers. Try again for the remaining files, or cancel and keep your selection."
                    if let refreshed = try? await model.list(location: location, path: targetDirectory) { items = refreshed }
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
        guard validSource, !sampleSource, let location else { return }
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
            directory = joined(destinationDirectory, name)
            await load()
            if downloading { destinationFocused = true }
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var orderedJobs: [TransferJob] {
        model.visibleTransfers.filter { isActive($0) } + model.visibleTransfers.filter { !isActive($0) }
    }
    private func isActive(_ job: TransferJob) -> Bool { ["waiting", "copying", "moving"].contains(job.state) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Keep Wharf open while transferring. Retry starts a new copy from the beginning.").font(.footnote).foregroundStyle(.secondary)
                }
                if model.visibleTransfers.isEmpty && model.offlineCacheJob == nil {
                    ContentUnavailableView("No Transfers", systemImage: "arrow.left.arrow.right", description: Text("Copies and moves appear here."))
                }
                if let job = model.offlineCacheJob, job.active { cacheRow(job) }
                ForEach(orderedJobs) { job in
                    VStack(alignment: .leading, spacing: 8) {
                        let pdfExport = job.id.hasPrefix(GoogleDriveSample.exportPrefix)
                        Text(pdfExport ? job.destinationName : job.name).font(.headline)
                        if pdfExport {
                            if isActive(job) { Text("Exporting “\(job.destinationName)”").font(.subheadline) }
                        } else if job.intent == .download {
                            if isActive(job) { Text("Downloading “\(job.name)”").font(.subheadline) }
                        } else {
                            Text(model.isTelegram(job.destination) ? "Sending “\(job.name)”" : (job.action == "move" ? "Move" : "Copy")).font(.subheadline)
                        }
                        Text(verbatim: sourceLine(job)).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Text(verbatim: destinationLine(job)).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Label(model.isTelegram(job.destination) && job.state == "completed" ? "Sent" : label(job.state), systemImage: stateSymbol(job.state))
                        if ["waiting", "copying", "moving"].contains(job.state) {
                            if let total = job.total, total > 0 {
                                ProgressView(value: min(Double(job.bytes), Double(total)), total: Double(total))
                                Text("\(FileText.bytes(job.bytes)) of \(FileText.bytes(total))").font(.caption)
                            } else { ProgressView(); Text(FileText.bytes(job.bytes)).font(.caption) }
                            if job.state != "moving" {
                                Button("Cancel Transfer", role: .destructive) { Task { await model.cancel(job) } }
                                    .frame(minHeight: 44).accessibilityLabel("Cancel Transfer for \(job.name)")
                            } else { Text("Copy confirmed. Removing the original…").font(.footnote) }
                        }
                        if canShowInFolder(job) {
                            NavigationLink(value: CompletedFileRoute(folder: FolderRoute(location: job.destination, path: job.destinationDirectory),
                                                                     name: job.destinationName, downloadJobID: job.intent == .download ? job.id : nil)) {
                                Label("Show in Folder", systemImage: "folder").frame(minHeight: 44)
                            }
                        }
                        if job.code == "source-delete" {
                            Text("Copied to “\(job.destinationLabel)”, but the original couldn't be deleted.").font(.footnote)
                        } else if let reason = transferFailure(job) {
                            Text(reason).font(.footnote)
                        }
                        if job.state == "canceled" {
                            if job.sourcePresent == true { Text("The original is still in its source folder.").font(.footnote) }
                            if job.destinationExists == true { Text("A file remains at the destination. Check it before retrying.").font(.footnote) }
                        }
                        if ["failed", "canceled"].contains(job.state) && job.code != "source-delete" && !model.isTelegram(job.destination)
                            && (!EmailCopyAdapter.owns(job.id) || model.isEmail(job.source))
                            && !model.isSampleHistory(job) {
                            Button("Retry") { retryPlan = .retrying(job) }
                        }
                    }.padding(.vertical, 6)
                }
                if let job = model.offlineCacheJob, !job.active { cacheRow(job) }
            }
            .navigationTitle("Transfers")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Clear Finished") { model.clearFinished() }
                        .disabled(model.visibleTransfers.isEmpty && model.offlineCacheJob?.active != false)
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .navigationDestination(for: CompletedFileRoute.self) { route in
                if let id = route.downloadJobID {
                    // Recheck on navigation as well; the file can change after the link was rendered.
                    let reveal = model.visibleTransfers.first(where: { $0.id == id }).map { canShowInFolder($0) } ?? false
                    FolderView(location: route.folder.location, path: route.folder.path,
                               highlightedName: reveal ? route.name : nil, revealDownloadedFile: reveal)
                } else {
                    FolderView(location: route.folder.location, path: route.folder.path, highlightedName: route.name)
                }
            }
            .navigationDestination(for: FolderRoute.self) { route in
                FolderView(location: route.location, path: route.path)
            }
            .sheet(item: $retryPlan) { plan in DestinationPicker(plan: plan) }
        }
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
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
                if job.state == .waiting && !job.canceling { Label("Waiting", systemImage: "clock") }
                if job.state == .copying && !job.canceling {
                    ProgressView(value: Double(job.copied), total: Double(job.fixture.bytes))
                    Text("\(FileText.bytes(job.copied)) of \(FileText.bytes(job.fixture.bytes))").font(.caption)
                } else { ProgressView() }
                Button("Cancel Transfer", role: .destructive) { model.suspendOfflineFill() }
                    .frame(minHeight: 44).disabled(job.canceling).accessibilityLabel("Cancel Transfer for \(job.name)")
            } else if job.state == .completed {
                if model.offlinePlayback.contains(scope: job.scope, revision: job.fixture.sha256) {
                    Label("Ready to Play Offline", systemImage: "checkmark.circle")
                } else { Label("Completed", systemImage: "checkmark.circle") }
            } else {
                if job.state == .canceled { Label("Canceled", systemImage: "xmark.circle") }
                if let failure = job.failure, job.state == .failed {
                    Text(verbatim: OfflineCacheIssue.make(failure, limit: model.offlinePlayback.limitBytes).message)
                        .font(.footnote)
                }
                if job.failure != "status-unknown", let file = job.file, model.canCacheForOffline(file) {
                    Button("Retry") { model.retryOfflineFill(job) }.frame(minHeight: 44)
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func canShowInFolder(_ job: TransferJob) -> Bool {
        if job.intent == .download { return DownloadDestination.completedFile(job, root: model.localRoot) != nil }
        return job.state == "completed" || job.code == "source-delete"
    }

    private func transferFailure(_ job: TransferJob) -> String? {
        if job.intent == .download {
            return FileText.downloadFailure(code: job.code, message: job.message)
                ?? (job.state == "failed" ? String(localized: "Try again.") : nil)
        }
        return FileText.transferFailure(code: job.code, message: job.message, toTelegram: model.isTelegram(job.destination))
    }

    private func sourceLine(_ job: TransferJob) -> String {
        if EmailCopyAdapter.owns(job.id) || job.id.hasPrefix(OneDriveSample.downloadPrefix) || job.id.hasPrefix(GoogleDriveSample.downloadPrefix) {
            return String(localized: "From: \(job.sourceLabel)")
        }
        if job.source == .shareInbox { return String(localized: "From Save to Wharf") }
        let parent = (job.sourcePath as NSString).deletingLastPathComponent
        let directory = parent == "." ? "" : parent
        let chat: String?
        if model.isTelegram(job.source) {
            chat = model.telegramDestinationSummary(location: job.source, path: directory)
        } else if job.intent == .download, (try? TelegramRoute.decode(job.sourcePath))?.media != nil {
            chat = job.sourceLabel
        } else {
            chat = nil
        }
        return TransferText.source(label: job.sourceLabel, directory: directory, chat: chat)
    }

    private func destinationLine(_ job: TransferJob) -> String {
        let chat = model.isTelegram(job.destination)
            ? (job.destinationChat ?? model.telegramDestinationSummary(location: job.destination, path: job.destinationDirectory)) : nil
        return TransferText.destination(label: job.destinationLabel, directory: job.destinationDirectory, name: job.destinationName, chat: chat)
    }

    private func stateSymbol(_ state: String) -> String {
        switch state {
        case "completed": "checkmark.circle"
        case "failed": "exclamationmark.circle"
        case "canceled": "xmark.circle"
        default: "arrow.up.arrow.down"
        }
    }

    private func label(_ state: String) -> String {
        switch state {
        case "waiting": "Waiting"
        case "copying": "Copying"
        case "moving": "Moving"
        case "completed": "Completed"
        case "canceled": "Canceled"
        default: "Failed"
        }
    }
}

private struct CompletedFileRoute: Hashable {
    var folder: FolderRoute
    var name: String
    var downloadJobID: String?
}
