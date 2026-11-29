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
    var names: [String] { [name] + additionalNames }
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let plan: TransferPlan
    @State private var location: LocationRef?
    @State private var directory = ""
    @State private var items: [EngineItem] = []
    @State private var loading = false
    @State private var loaded = false
    @State private var message: String?
    @State private var conflict: ConflictDecision?
    @State private var continueDecisions = false
    @State private var cancelBatch = false
    @State private var starting = false
    @State private var remainingNames: [String]?
    @State private var choices: [TransferChoice] = []
    @State private var decisionIndex = 0
    @State private var reservedNames: Set<String> = []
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
    private var emailSource: Bool { model.isEmail(plan.source) }
    private var validEmailPlan: Bool {
        guard emailSource else { return true }
        return plan.action == "copy" && plan.names.count == 1 && EmailCopyAdapter.isSafeLeaf(plan.name)
            && plan.sourcePaths[plan.name].map(EmailCopyAdapter.isExactHandle) == true
    }
    private func accepts(_ target: LocationRef) -> Bool {
        !model.isEmail(target) && (!(emailSource || plan.action == "move") || !model.isTelegram(target))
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
        let valid = location.map(accepts) == true && validEmailPlan && loaded && !loading && !starting && !(sameParent && plan.action == "move") && (!telegram || telegramScope.isChat)
        return .resolve(valid: valid, writability: writability)
    }
    private var sendTitle: String {
        pendingNames.count == 1 ? String(localized: "Send “\(pendingNames.first ?? plan.name)” to “\(destinationTitle)”?") : String(localized: "Send \(pendingNames.count) Files to “\(destinationTitle)”?")
    }

    private struct ConflictDecision: Identifiable {
        let id = UUID()
        let sourceName: String
        let proposedName: String
        let canReplace: Bool
        let index: Int
    }

    private struct TransferChoice {
        var sourceName: String
        var destinationName: String
        var replace: Bool
    }
    private var pendingNames: [String] { remainingNames ?? plan.names }
    private var pickerTitle: String {
        let verb = plan.action == "move" ? "Move" : "Copy"
        return plan.names.count == 1 ? "\(verb) “\(plan.name)” To" : "\(verb) \(plan.names.count) Items To"
    }

    private var sameParent: Bool { location == plan.source && directory == plan.sourceDirectory }

    var body: some View {
        NavigationStack {
            pickerContents
            .safeAreaInset(edge: .top) {
                if !validEmailPlan {
                    Text("This attachment can't be copied. Open it again and check that its name is valid.")
                        .font(.footnote).foregroundStyle(.secondary).padding()
                }
            }
            .navigationTitle(pickerTitle)
            .disabled(starting || loading)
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
                    Button {
                        if telegram { confirmSend = true } else { prepareDecisions() }
                    } label: {
                        Text(telegram ? "Send Here" : (plan.action == "move" ? "Move Here" : "Copy Here"))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!primary.enabled)
                    .accessibilityHint(primary.showsReadOnlyLine ? Text(DestinationPrimaryState.readOnlyLine) : Text(verbatim: ""))
                }
                .padding().frame(maxWidth: .infinity).background(.bar)
            }
            .confirmationDialog(sendTitle, isPresented: $confirmSend, titleVisibility: .visible) {
                Button(pendingNames.count == 1 ? "Send File" : "Send \(pendingNames.count) Files") {
                    choices = pendingNames.map { TransferChoice(sourceName: $0, destinationName: $0, replace: false) }
                    Task { await startBatch() }
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text(destinationChat?.kind == .savedMessages
                    ? "This sends the selected files to Saved Messages in your Telegram account."
                    : "This sends the selected files as documents in “\(destinationTitle)”. People who can read this chat can access them.")
            }
            .interactiveDismissDisabled(starting)
            .sheet(item: $conflict, onDismiss: {
                if cancelBatch { dismiss() }
                else if continueDecisions { continueDecisions = false; advanceDecisions() }
            }) { decision in
                FileConflictSheet(name: decision.sourceName, proposedName: decision.proposedName, canReplace: decision.canReplace) { answer in
                    switch answer {
                    case .replace: decide(decision, name: decision.sourceName, replace: true)
                    case .keepBoth: decide(decision, name: decision.proposedName, replace: false)
                    case .skip: skip(decision)
                    case .cancel: choices = []; cancelBatch = true; conflict = nil
                    }
                }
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
                        Button("Choose Another Location") { self.location = nil; loaded = false; message = nil }
                        if !telegram && !primary.showsReadOnlyLine { Button("New Folder", systemImage: "folder.badge.plus") { newFolderName = ""; showNewFolder = true } }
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
                    if loading { ProgressView("Loading Files…") }
                    if let message {
                        Text(message).foregroundStyle(.red)
                        Button("Try Again") { Task { await load() } }
                    }
                    if telegram {
                        telegramDestinations
                    } else {
                        ForEach(items.filter { $0.isDir && (!emailSource || EmailCopyAdapter.isSafeLeaf($0.name)) }) { item in
                            Button { directory = joined(directory, item.name); Task { await load() } } label: {
                                Label(item.name, systemImage: "folder")
                            }
                        }
                        if loaded && items.filter(\.isDir).isEmpty { Text("No Folders").foregroundStyle(.secondary) }
                    }
                    if sameParent {
                        Text(plan.action == "move" ? "Choose a different folder. Moving files to their current folder makes no change." : "Keep Both creates a second copy here. Replacing the source file with itself isn't available.").font(.footnote)
                    }
                } else {
                    Section("Locations") {
                        Button(model.deviceName) { choose(.local) }
                        ForEach(model.pickedFolders) { folder in Button(folder.name) { choose(.folder(folder.id)) } }
                    }
                    Section("Connections") {
                        ForEach(model.connections.filter { accepts(.connection($0.id)) }) { connection in Button(connection.name) { choose(.connection(connection.id)) } }
                    }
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
        guard let location else { return }
        let requestID = UUID()
        loadID = requestID
        let requestedDirectory = directory
        loading = true; loaded = false; message = nil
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
            let result = try await model.list(location: location, path: requestedDirectory)
            guard loadID == requestID else { return }
            items = FileSort.apply(result, key: .name, direction: .ascending)
            loaded = true
        } catch {
            guard loadID == requestID else { return }
            items = []; telegramRows = []; telegramNext = nil
            message = model.isTelegram(location) ? TelegramProblem.from(error).message() : FileText.listing(error, name: model.title(for: location), isConnection: true).message
        }
    }

    private func prepareDecisions() {
        guard primary.enabled else { return }
        choices = []; decisionIndex = 0
        continueDecisions = false; cancelBatch = false
        reservedNames = Set(items.map(\.name))
        advanceDecisions()
    }

    private func advanceDecisions() {
        while decisionIndex < pendingNames.count {
            let name = pendingNames[decisionIndex]
            if reservedNames.contains(name) {
                conflict = ConflictDecision(
                    sourceName: name,
                    proposedName: NameRules.keepBothName(original: name, existing: reservedNames),
                    canReplace: !sameParent && items.first(where: { $0.name == name })?.isDir == false,
                    index: decisionIndex
                )
                return
            }
            choices.append(TransferChoice(sourceName: name, destinationName: name, replace: false))
            reservedNames.insert(name)
            decisionIndex += 1
        }
        starting = true
        Task { await startBatch() }
    }

    private func decide(_ decision: ConflictDecision, name: String, replace: Bool) {
        guard conflict?.id == decision.id, decisionIndex == decision.index else { return }
        choices.append(TransferChoice(sourceName: decision.sourceName, destinationName: name, replace: replace))
        reservedNames.insert(name)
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

    private func startBatch() async {
        defer { starting = false }
        guard let location, accepts(location), validEmailPlan else { return }
        guard !emailSource || directory.isEmpty || directory.split(separator: "/", omittingEmptySubsequences: false)
            .allSatisfy({ EmailCopyAdapter.isSafeLeaf(String($0)) }) else { return }
        starting = true
        // Keep only unstarted files after a partial start failure; retry never duplicates queued jobs.
        remainingNames = choices.map(\.sourceName)
        for choice in choices {
            do {
                if emailSource && !EmailCopyAdapter.isSafeLeaf(choice.destinationName) {
                    throw EngineFailure(code: "invalid-name", message: "", data: nil)
                }
                try await model.startTransfer(action: plan.action, name: choice.sourceName, source: plan.source, sourceDirectory: plan.sourceDirectory, destination: location, destinationDirectory: directory, replace: choice.replace, destinationName: choice.destinationName, sourcePath: plan.sourcePaths[choice.sourceName], destinationChat: telegram ? destinationTitle : nil)
                remainingNames?.removeAll { $0 == choice.sourceName }
            } catch {
                message = "“\(choice.sourceName)” couldn't start. Previously started files remain in Transfers. Try again for the remaining files, or cancel and keep your selection."
                // Refresh before a retry so newly created conflicts get a fresh decision.
                if let refreshed = try? await model.list(location: location, path: directory) { items = refreshed }
                return
            }
        }
        dismiss()
    }

    private func createFolder() async {
        guard let location else { return }
        let name = newFolderName
        let destinationDirectory = directory
        if let problem = NameRules.problem(for: name) { creationError = problem; return }
        loading = true
        do {
            try await model.mutate(op: "mkdir", location: location, path: joined(destinationDirectory, name), isDir: true)
            directory = joined(destinationDirectory, name)
            await load()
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
        model.transfers.filter { isActive($0) } + model.transfers.filter { !isActive($0) }
    }
    private func isActive(_ job: TransferJob) -> Bool { ["waiting", "copying", "moving"].contains(job.state) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Keep Wharf open while transferring. Retry starts a new copy from the beginning.").font(.footnote).foregroundStyle(.secondary)
                }
                if model.transfers.isEmpty {
                    ContentUnavailableView("No Transfers", systemImage: "arrow.left.arrow.right", description: Text("Copies and moves appear here."))
                }
                ForEach(orderedJobs) { job in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(job.name).font(.headline)
                        Text(model.isTelegram(job.destination) ? "Sending “\(job.name)”" : (job.action == "move" ? "Move" : "Copy")).font(.subheadline)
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
                        if job.state == "completed" || job.code == "source-delete" {
                            NavigationLink(value: CompletedFileRoute(folder: FolderRoute(location: job.destination, path: job.destinationDirectory), name: job.destinationName)) {
                                Label("Show in Folder", systemImage: "folder").frame(minHeight: 44)
                            }
                        }
                        if job.code == "source-delete" {
                            Text("Copied to “\(job.destinationLabel)”, but the original couldn't be deleted.").font(.footnote)
                        } else if let reason = FileText.transferFailure(code: job.code, message: job.message, toTelegram: model.isTelegram(job.destination)) {
                            Text(reason).font(.footnote)
                        }
                        if job.state == "canceled" {
                            if job.sourcePresent == true { Text("The original is still in its source folder.").font(.footnote) }
                            if job.destinationExists == true { Text("A file remains at the destination. Check it before retrying.").font(.footnote) }
                        }
                        if ["failed", "canceled"].contains(job.state) && job.code != "source-delete" && !model.isTelegram(job.destination)
                            && (!EmailCopyAdapter.owns(job.id) || model.isEmail(job.source)) {
                            Button("Retry") {
                                if EmailCopyAdapter.owns(job.id) {
                                    retryPlan = TransferPlan(action: "copy", name: job.name, source: job.source, sourceDirectory: "",
                                                             sourcePaths: [job.name: job.sourcePath])
                                } else {
                                    let parent = (job.sourcePath as NSString).deletingLastPathComponent
                                    retryPlan = TransferPlan(action: job.action, name: job.name, source: job.source, sourceDirectory: parent == "." ? "" : parent)
                                }
                            }
                        }
                    }.padding(.vertical, 6)
                }
            }
            .navigationTitle("Transfers")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Clear Finished") { model.clearFinished() }.disabled(model.transfers.isEmpty) }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .navigationDestination(for: CompletedFileRoute.self) { route in
                FolderView(location: route.folder.location, path: route.folder.path, highlightedName: route.name)
            }
            .navigationDestination(for: FolderRoute.self) { route in
                FolderView(location: route.location, path: route.path)
            }
            .sheet(item: $retryPlan) { plan in DestinationPicker(plan: plan) }
        }
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
    }

    private func sourceLine(_ job: TransferJob) -> String {
        if EmailCopyAdapter.owns(job.id) { return String(localized: "From: \(job.sourceLabel)") }
        if job.source == .shareInbox { return String(localized: "From Save to Wharf") }
        let parent = (job.sourcePath as NSString).deletingLastPathComponent
        let directory = parent == "." ? "" : parent
        let chat = model.isTelegram(job.source) ? model.telegramDestinationSummary(location: job.source, path: directory) : nil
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
}
