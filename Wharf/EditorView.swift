import SwiftUI
import UIKit
import Runestone
import TreeSitterJSONRunestone
import TreeSitterMarkdownInlineRunestone
import TreeSitterMarkdownRunestone
import TreeSitterPythonRunestone
import TreeSitterSwiftRunestone

/// The editor for the file ViewerCenter has open, full screen or in the
/// iPad column.
struct EditorViewerScreen: View {
    @EnvironmentObject private var viewer: ViewerCenter
    var inColumn = false

    var body: some View {
        if let file = viewer.editor, let session = viewer.editorSession {
            EditorView(file: file, session: session, inColumn: inColumn).id(file.id)
                .viewerActions(.editor)
        }
    }
}

struct EditorView: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AppStorage("editorLineNumbers") private var showLineNumbers = true
    @AppStorage("editorWrapLines") private var wrapLines = true
    let file: EditorFile
    let session: EditorSession?
    var inColumn = false
    @State private var controller = EditorController()
    @State private var confirmClose = false
    @State private var deferredClose = false
    @State private var closeAfterSave = false
    @State private var showChanged = false
    @State private var confirmReplace = false
    @State private var showFailed = false
    @State private var showTooLarge = false
    @State private var failure: EngineFailureSummary?
    @State private var partialTemp: String?
    @State private var partialBackup: String?
    /// A file a successful save couldn't remove, shown once.
    @State private var leftoverNotice: String?
    @State private var closeAfterNotice = false
    @State private var showReadOnly = false
    @State private var showGoToLine = false
    @State private var pendingShare: EditorDocumentID?
    @State private var showSaveCopy = false
    @State private var copyName = ""
    @State private var copyProblem: String?
    @State private var savedLocation: String?
    @State private var copyPlan: TransferPlan?
    /// The find bar's result count, shown on its own line at accessibility
    /// sizes, where the find field has no room for it.
    @State private var findCount: EditorFindCount = .hidden

    private var documentID: EditorDocumentID { session?.id ?? file.id }
    private var name: String { documentID.name }
    private var locationTitle: String { model.title(for: documentID.location) }
    private var dirty: Bool { session?.isDirty == true }
    private var isLocal: Bool { if case .connection = documentID.location { return false }; return true }
    /// The file the failed save was writing: the copy's name for a copy.
    private var failedName: String {
        if case .copy(let copy) = session?.failedRequest { return copy }
        return name
    }

    private var editorSurface: some View {
        Group {
            if inColumn {
                // The column draws its own bar, so nothing from the folder's
                // toolbar sits over the editor.
                ViewerChrome(title: name, inColumn: true, unsaved: dirty, done: requestClose) {
                    trailingActions
                } content: {
                    content.safeAreaInset(edge: .bottom, spacing: 0) { statusBar }
                }
            } else {
                NavigationStack {
                    content
                        .navigationTitle(name)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { toolbar }
                        .safeAreaInset(edge: .bottom, spacing: 0) { statusBar }
                }
            }
        }
        // Moving between the column and full screen rebuilds the text view;
        // hand the draft to the session so the new one shows it.
        .onDisappear {
            if dirty, let text = controller.text { session?.keepDraft(text) }
        }
        .onChange(of: viewer.editorCloseRequest) { requestClose() }
        .onChange(of: session?.saving == true) { _, saving in
            if deferredClose, !saving { requestClose() }
        }
        .task(id: dynamicTypeSize.isAccessibilitySize) { await followFindCount() }
        .task(id: savedLocation) {
            guard savedLocation != nil else { return }
            try? await Task.sleep(for: .seconds(4))
            savedLocation = nil
        }
        .interactiveDismissDisabled(dirty || session?.saving == true)
        .sheet(isPresented: $showGoToLine) { GoToLineSheet(controller: controller) }
        .alert("Share Saved Version?", isPresented: confirmingShare, presenting: pendingShare) { target in
            Button("Cancel", role: .cancel) { }
            Button("Share Saved Version") { requestShare(confirming: target) }
                .disabled(session?.saving == true)
        } message: { _ in
            Text("Unsaved edits won’t be included.")
        }
    }

    private var confirmingShare: Binding<Bool> {
        Binding(get: { pendingShare != nil }, set: { if !$0 { pendingShare = nil } })
    }

    private var closeTitle: Text {
        session?.needsSaveCopy == true ? Text("Save a Copy of “\(name)”?") : Text("Save Changes to “\(name)”?")
    }

    var body: some View {
        editorSurface
        .confirmationDialog(closeTitle, isPresented: $confirmClose, titleVisibility: .visible) {
            if session?.needsSaveCopy == true {
                Button("Save a Copy…") { closeAfterSave = true; beginSaveCopy() }
            } else {
                Button("Save") { closeAfterSave = true; Task { await save() } }
            }
            Button("Don't Save", role: .destructive) { viewer.closeSurface() }
            Button("Cancel", role: .cancel) { cancelClose() }
        }
        .alert("“\(name)” Has Changed", isPresented: $showChanged) {
            Button("Save a Copy…") { beginSaveCopy() }
            Button("Replace", role: .destructive) { confirmReplace = true }
            Button("Cancel", role: .cancel) { cancelClose() }
        } message: {
            Text("The version in “\(locationTitle)” changed after you opened it. Replace overwrites it with your edits.")
        }
        .alert("Replace “\(name)”?", isPresented: $confirmReplace) {
            Button("Replace", role: .destructive) { Task { await save(replace: true) } }
            Button("Cancel", role: .cancel) { cancelClose() }
        } message: {
            Text("The existing item will be overwritten.")
        }
        .alert("Draft Too Large to Save", isPresented: $showTooLarge) {
            Button("Keep Editing", role: .cancel) { cancelClose() }
        } message: {
            Text("Your edits are still open. Shorten the text to 2 MB or less, then save again.")
        }
        .alert("Couldn't Save “\(failedName)”", isPresented: $showFailed) {
            Button("Try Again") { Task { await retry() } }
            Button("Save a Copy…") { beginSaveCopy() }
            Button("Cancel", role: .cancel) { cancelClose() }
        } message: {
            if let temp = failure?.retainedTemp {
                Text("Your edits are still open. A temporary file with them, “\(temp)”, couldn't be removed from this folder. Check the connection and try again.")
            } else {
                Text("Your edits are still open. Check the connection and try again.")
            }
        }
        .alert("Couldn't Save “\(name)”", isPresented: Binding(get: { partialTemp != nil }, set: { if !$0 { partialTemp = nil; partialBackup = nil } })) {
            Button("Save a Copy…") { beginSaveCopy() }
            Button("Cancel", role: .cancel) { cancelClose() }
        } message: {
            if let partialBackup {
                Text("Your edits are still open. The new version was saved as “\(partialTemp ?? "")” and the original was kept as “\(partialBackup)”, but neither could be put back under this name.")
            } else {
                Text("Your edits are still open. The new version was saved as “\(partialTemp ?? "")”, but it couldn't replace the original.")
            }
        }
        .alert("Saved “\(name)”", isPresented: Binding(get: { leftoverNotice != nil }, set: { if !$0 { leftoverNotice = nil } })) {
            Button("OK") {
                if closeAfterNotice {
                    closeAfterNotice = false
                    if session?.mayClose(after: .saved) == true { viewer.closeSurface() } else { viewer.keepEditorOpen() }
                }
            }
        } message: {
            Text("Wharf couldn't remove “\(leftoverNotice ?? "")” from this folder afterwards. It holds an earlier version or a temporary copy, and you can delete it.")
        }
        .alert("Read Only", isPresented: $showReadOnly) {
            Button("Save a Copy…") { beginSaveCopy() }
            Button("Cancel", role: .cancel) { cancelClose() }
        } message: {
            Text("You don't have permission to change this file.")
        }
        .alert("Save a Copy", isPresented: $showSaveCopy) {
            TextField("Name", text: $copyName)
            Button("Save") { Task { await saveCopy() } }
            Button("Cancel", role: .cancel) { cancelClose() }
        } message: {
            if let copyProblem { Text(copyProblem) }
        }
        .sheet(item: $copyPlan) { plan in DestinationPicker(plan: plan).environmentObject(model) }
    }

    @ViewBuilder
    private var content: some View {
        switch session?.phase ?? .loading {
        case .loading:
            ProgressView("Opening “\(name)”…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .ready:
            if let session, let loaded = session.loaded {
                CodeEditor(
                    name: name,
                    loaded: loaded,
                    editable: !session.readOnly,
                    showLineNumbers: showLineNumbers,
                    wrapLines: wrapLines,
                    lineBreak: session.lineBreak,
                    contentSize: UIContentSizeCategory(dynamicTypeSize),
                    controller: controller,
                    onEdit: { session.markEdited() }
                )
            }
        case .tooLarge:
            unavailable("This file is too large to open in Wharf.")
        case .binary:
            unavailable("Wharf can't open this file type.")
        case .unsupportedEncoding:
            unavailable("Wharf can only edit text saved as UTF-8 or UTF-16.")
        case .failed(let failure):
            WharfEmptyState(Text("Couldn't Read “\(name)”"), systemImage: "exclamationmark.triangle",
                            description: Text(readFailureMessage(failure))) {
                Button("Try Again") { Task { await session?.open(documentID) } }
                    .buttonStyle(.wharfPrimaryInline)
            }
        }
    }

    private func unavailable(_ message: LocalizedStringKey) -> some View {
        WharfEmptyState(Text("Can't Open “\(name)”"), systemImage: "doc", description: Text(message)) {
            if viewer.canDownload(from: documentID.location) {
                Button("Download…", systemImage: "arrow.down.to.line") {
                    guard viewer.canDownload(from: documentID.location) else { return }
                    copyPlan = TransferPlan(action: "copy", name: documentID.name, source: documentID.location,
                                            sourceDirectory: documentID.directory, intent: .download)
                }
                .wharfSecondaryButton()
            }
            if let plan = viewer.copyPlan(for: documentID.file) {
                Button("Copy To…") { copyPlan = plan }
                    .wharfSecondaryButton()
            }
            if isLocal, let spec = try? model.spec(for: documentID.location, directory: documentID.directory) {
                ShareLink(item: URL(fileURLWithPath: spec.root).appendingPathComponent(documentID.name))
                    .wharfSecondaryButton()
            }
        }
    }

    private func readFailureMessage(_ failure: EngineFailureSummary) -> String {
        if failure.code == "denied" { return String(localized: "You don't have permission to open this file.") }
        let error = EngineFailure(code: failure.code, message: failure.message, data: nil)
        return FileText.listing(error, name: locationTitle, isConnection: !isLocal).message
    }

    private func requestClose() {
        guard let session, viewer.editorSession === session else { return }
        // Done and iPad navigation must not offer a second save or discard
        // while the first write can still finish. Its alert takes precedence.
        let resolvingSave = showChanged || confirmReplace || showFailed || showTooLarge || partialTemp != nil || showReadOnly || showSaveCopy
        let action = EditorCloseAction.next(for: session, resolvingSave: resolvingSave, hasNotice: leftoverNotice != nil)
        deferredClose = action == .waitForSave
        switch action {
        case .waitForSave: break
        case .afterNotice: closeAfterNotice = true
        case .afterSave: closeAfterSave = true
        case .confirm: confirmClose = true
        case .close: viewer.closeSurface()
        }
    }

    /// Ends a close that was waiting on a save; the draft stays open.
    private func cancelClose() {
        deferredClose = false
        closeAfterSave = false
        viewer.keepEditorOpen()
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("Done", action: requestClose)
        }
        ToolbarItem(placement: .principal) { titleView }
        ToolbarItemGroup(placement: .topBarTrailing) { trailingActions }
    }

    @ViewBuilder
    private var trailingActions: some View {
        if session?.canSave == true {
            Button("Save") { Task { await save() } }
                .disabled(!dirty || session?.saving == true)
                .keyboardShortcut("s", modifiers: .command)
        } else if session?.needsSaveCopy == true {
            Button("Save a Copy…", systemImage: "doc.badge.plus") { beginSaveCopy() }
                .labelStyle(.iconOnly)
                .disabled(session?.saving == true)
                .keyboardShortcut("s", modifiers: .command)
        }
        if session?.phase == .ready { moreMenu }
    }

    private var titleView: some View {
        HStack(spacing: 6) {
            Text(verbatim: name)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
            if dirty {
                Image(systemName: "circle.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: name))
        .accessibilityValue(dirty ? Text("Unsaved Changes") : Text(verbatim: ""))
        .accessibilityAddTraits(.isHeader)
    }

    private var moreMenu: some View {
        Menu {
            Button("Find", systemImage: "magnifyingglass") { controller.find(replace: false) }
                .keyboardShortcut("f", modifiers: .command)
            if session?.readOnly == false {
                Button("Replace", systemImage: "arrow.left.arrow.right") { controller.find(replace: true) }
            }
            Button("Go to Line", systemImage: "arrow.right.to.line") { showGoToLine = true }
            Toggle("Line Numbers", systemImage: "list.number", isOn: $showLineNumbers)
            Toggle("Wrap Lines", systemImage: "text.justify.left", isOn: $wrapLines)
            Divider()
            Button(dirty ? "Share Saved Version…" : "Share", systemImage: "square.and.arrow.up") {
                requestShare()
            }
            .disabled(session?.saving == true)
        } label: {
            Label("More", systemImage: "ellipsis.circle")
        }
    }

    private func requestShare(confirming target: EditorDocumentID? = nil) {
        guard let session, viewer.editorSession === session else { return }
        switch EditorShareAction.next(for: session, confirming: target) {
        case .unavailable: break
        case .confirmSaved(let id): pendingShare = id
        case .share(let id): viewer.share(id.file)
        }
    }

    /// Whether the status bar has anything to show. When it doesn't, the
    /// bar and its background are left out and the editor takes the space.
    private var hasStatus: Bool {
        guard let session, session.phase == .ready else { return false }
        return savedLocation != nil || session.readOnly || !dynamicTypeSize.isAccessibilitySize || findCount != .hidden
    }

    /// At accessibility sizes the find field is too narrow for its "1 of 1",
    /// so the count moves to the status bar while the find bar is open. The
    /// find session has no change callback; reading it a few times a second
    /// while the editor shows is cheap.
    private func followFindCount() async {
        guard dynamicTypeSize.isAccessibilitySize else {
            _ = controller.findCount(inFindBar: true)
            findCount = .hidden
            return
        }
        while !Task.isCancelled {
            let count = controller.findCount(inFindBar: false)
            if count != findCount { findCount = count }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    @ViewBuilder
    private var statusBar: some View {
        if let session, hasStatus {
            VStack(alignment: .leading, spacing: 4) {
                switch findCount {
                case .position(let current, let total):
                    Text("\(current) of \(total)").monospacedDigit()
                        .accessibilityIdentifier("editor-find-count")
                case .total(let total):
                    Text(total, format: .number).monospacedDigit()
                        .accessibilityIdentifier("editor-find-count")
                case .hidden:
                    EmptyView()
                }
                if let savedLocation {
                    Label("Saved to “\(savedLocation)”", systemImage: "checkmark.circle")
                }
                if session.sizeReadOnly {
                    Label("Read Only", systemImage: "lock")
                    Text("This file is too large to edit in Wharf. You can still view it.").foregroundStyle(WharfColor.mutedForeground)
                } else if session.permissionReadOnly {
                    Label("Read Only", systemImage: "lock")
                    Text("You don't have permission to change this file.").foregroundStyle(WharfColor.mutedForeground)
                }
                // Supplementary; yields to the editing area at accessibility sizes.
                if !dynamicTypeSize.isAccessibilitySize {
                    Text(verbatim: "\(session.language.label) · \(session.encoding.label) · \(session.lineBreak.label)")
                        .foregroundStyle(WharfColor.mutedForeground)
                        .accessibilityLabel(Text("\(session.language.label), \(session.encoding.label), \(session.lineBreak.label) line endings"))
                }
            }
            .font(.footnote)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Information, not chrome: an opaque page so the muted text stays readable.
            .background(WharfColor.page)
            .overlay(alignment: .top) { Rectangle().fill(Color(.separator)).frame(height: 0.5) }
        }
    }

    private func save(replace: Bool = false) async {
        guard let session, let text = controller.text else { cancelClose(); return }
        handle(await session.perform(.overwrite(replace: replace), text: text))
    }

    private func retry() async {
        guard let session, let text = controller.text,
              let outcome = await session.retryFailed(text: text) else { cancelClose(); return }
        handle(outcome)
    }

    private func beginSaveCopy() {
        copyName = NameRules.keepBothName(original: name, existing: [])
        copyProblem = nil
        showSaveCopy = true
    }

    private func saveCopy() async {
        guard let session, let text = controller.text else { cancelClose(); return }
        if let problem = NameRules.problem(for: copyName) {
            copyProblem = problem
            showSaveCopy = true
            return
        }
        handle(await session.perform(.copy(name: copyName), text: text))
    }

    private func handle(_ outcome: SaveOutcome) {
        switch outcome {
        case .inProgress: break
        case .saved:
            savedLocation = locationTitle
            AccessibilityNotification.Announcement(String(localized: "Saved to “\(locationTitle)”")).post()
            let mayClose = closeAfterSave && session?.mayClose(after: outcome) == true
            if closeAfterSave {
                closeAfterSave = false
                // Edits made while saving keep the editor open.
                if !mayClose { viewer.keepEditorOpen() }
            }
            if let leftover = session?.leftover {
                // Close once the person has read where the file is.
                closeAfterNotice = mayClose
                leftoverNotice = leftover
            } else if mayClose {
                viewer.closeSurface()
            }
        case .changed: showChanged = true
        case .readOnly: showReadOnly = true
        case .exists:
            copyProblem = String(localized: "An item with that name already exists here.")
            showSaveCopy = true
        case .partial(let temp, let backup):
            partialBackup = backup
            partialTemp = temp
        case .failed(let summary) where summary.code == "too-large" && summary.retainedTemp == nil:
            showTooLarge = true
        case .failed(let summary):
            failure = summary
            showFailed = true
        }
    }
}

enum EditorShareAction: Equatable {
    case unavailable, confirmSaved(EditorDocumentID), share(EditorDocumentID)

    /// Check again on confirmation: a save can finish on a different file.
    @MainActor
    static func next(for session: EditorSession, confirming target: EditorDocumentID? = nil) -> Self {
        guard session.phase == .ready, !session.saving else { return .unavailable }
        if let target {
            guard session.isDirty, session.id == target else { return .unavailable }
        } else if session.isDirty {
            return .confirmSaved(session.id)
        }
        return .share(session.id)
    }
}

enum EditorCloseAction {
    case waitForSave, afterNotice, afterSave, confirm, close

    @MainActor
    static func next(for session: EditorSession, resolvingSave: Bool, hasNotice: Bool) -> Self {
        if session.saving { return .waitForSave }
        if hasNotice { return .afterNotice }
        if resolvingSave { return .afterSave }
        return session.isDirty ? .confirm : .close
    }
}

/// VoiceOver names for the editor (a11y pass §4.2): the text view is named
/// after the file, and the system find bar's fields are "Find" and "Replace".
@MainActor
enum EditorAccessibility {
    /// Names the text-input view inside the text view, which is the element
    /// VoiceOver actually lands on. The text view itself stays unlabelled: a
    /// label makes the scroll view an element of its own, and on iPad in
    /// landscape that dropped the bar's Done, Save and More from the
    /// accessibility tree.
    static func label(_ view: UIView, as name: String) {
        func walk(_ parent: UIView) {
            for child in parent.subviews {
                if child is UITextInput { child.accessibilityLabel = name } else { walk(child) }
            }
        }
        walk(view)
    }

    /// The label for one of the system find bar's text fields, from the
    /// identifier UIKit gives it ("find.searchField", "find.replaceField").
    /// Nil for any other field.
    nonisolated static func findFieldLabel(forIdentifier identifier: String?) -> String? {
        guard let identifier = identifier?.lowercased(), identifier.hasPrefix("find.") else { return nil }
        return identifier.contains("replace") ? String(localized: "Replace") : String(localized: "Find")
    }
}

/// The find bar is system UI with unlabelled fields. When one of its fields
/// starts editing, every field in that bar gets its name.
@MainActor
final class EditorFindFieldLabeler: NSObject {
    static let shared = EditorFindFieldLabeler()
    private var installed = false

    func install() {
        guard !installed else { return }
        installed = true
        NotificationCenter.default.addObserver(self, selector: #selector(fieldDidBeginEditing(_:)),
                                               name: UITextField.textDidBeginEditingNotification, object: nil)
    }

    @objc private func fieldDidBeginEditing(_ notification: Notification) {
        guard let field = notification.object as? UITextField,
              EditorAccessibility.findFieldLabel(forIdentifier: field.accessibilityIdentifier) != nil else { return }
        var bar: UIView = field
        while let parent = bar.superview, !(parent is UIWindow) { bar = parent }
        apply(in: bar)
    }

    private func apply(in view: UIView) {
        if let field = view as? UITextField, let label = EditorAccessibility.findFieldLabel(forIdentifier: field.accessibilityIdentifier) {
            field.accessibilityLabel = label
        }
        view.subviews.forEach(apply(in:))
    }
}

/// What the find bar's result count says: "2 of 5" with a highlighted
/// result, just the total without one, nothing before a search.
enum EditorFindCount: Equatable {
    case hidden
    case total(Int)
    case position(Int, of: Int)

    static func make(query: String?, highlightedIndex: Int, resultCount: Int) -> EditorFindCount {
        guard let query, !query.isEmpty else { return .hidden }
        guard resultCount > 0 else { return .total(0) }
        guard (0..<resultCount).contains(highlightedIndex) else { return .total(resultCount) }
        return .position(highlightedIndex + 1, of: resultCount)
    }
}

/// Unlike an alert action, an unsuccessful jump leaves the input available to correct.
private struct GoToLineSheet: View {
    @Environment(\.dismiss) private var dismiss
    let controller: EditorController
    @State private var input = ""
    @State private var problem: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Line", text: $input)
                        .keyboardType(.numberPad)
                        .focused($focused)
                        .onSubmit(go)
                        .onChange(of: input) { problem = nil }
                } footer: {
                    if let problem { Text(problem) }
                }
            }
            .navigationTitle("Go to Line")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Go", action: go) }
            }
            .onAppear { focused = true }
        }
        .presentationDetents([.medium, .large])
    }

    private func go() {
        if let message = controller.goToLine(input) {
            problem = message
            AccessibilityNotification.Announcement(message).post()
        } else {
            dismiss()
        }
    }
}

/// Lets SwiftUI commands reach the UIKit text view.
@MainActor
final class EditorController {
    weak var textView: TextView?

    /// Until Runestone has installed the document, an empty buffer isn't a deletion.
    private var readyTextView: TextView? {
        guard let textView, let coordinator = textView.editorDelegate as? CodeEditor.Coordinator,
              coordinator.stateReady else { return nil }
        return textView
    }

    var text: String? { readyTextView?.text }

    /// The open find bar's result count. `inFindBar` sets whether the find
    /// bar shows the count itself; when it doesn't, the editor shows it.
    func findCount(inFindBar: Bool) -> EditorFindCount {
        guard let interaction = textView?.findInteraction, let session = interaction.activeFindSession else { return .hidden }
        let style: UIFindSession.SearchResultDisplayStyle = inFindBar ? .currentAndTotal : .none
        if session.searchResultDisplayStyle != style { session.searchResultDisplayStyle = style }
        guard interaction.isFindNavigatorVisible else { return .hidden }
        return EditorFindCount.make(query: interaction.searchText, highlightedIndex: session.highlightedResultIndex,
                                    resultCount: session.resultCount)
    }

    func find(replace: Bool) {
        guard let textView else { return }
        _ = textView.becomeFirstResponder()
        textView.findInteraction?.presentFindNavigator(showingReplace: replace)
    }

    /// Returns a problem to show, or nil if Runestone accepted the jump.
    func goToLine(_ input: String) -> String? {
        guard let line = Int(input.trimmingCharacters(in: .whitespacesAndNewlines)), line > 0 else {
            return String(localized: "Enter a whole number starting at 1.")
        }
        guard let textView = readyTextView else {
            return String(localized: "The editor isn’t ready yet. Try again in a moment.")
        }
        guard textView.goToLine(line - 1) else {
            return String(localized: "That line wasn’t found. Check the line number and try again.")
        }
        // The jump raises the keyboard, which then covers the line. Scroll again
        // once the editor has been resized for it.
        Task { [weak textView] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let textView else { return }
            textView.scrollRangeToVisible(textView.selectedRange)
        }
        return nil
    }
}

struct CodeEditor: UIViewRepresentable {
    /// The file name: VoiceOver's name for the text view.
    let name: String
    let loaded: LoadedText
    let editable: Bool
    let showLineNumbers: Bool
    let wrapLines: Bool
    let lineBreak: TextLineBreak
    let contentSize: UIContentSizeCategory
    let controller: EditorController
    let onEdit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> TextView {
        let view = TextView()
        view.backgroundColor = .systemBackground
        view.editorDelegate = context.coordinator
        view.isFindInteractionEnabled = true
        view.isEditable = false
        view.lineHeightMultiplier = 1.65
        // About 42 pt for three digits with the 13 pt line-number font.
        view.gutterLeadingPadding = 9
        view.gutterTrailingPadding = 9
        view.gutterMinimumCharacterCount = 3
        view.textContainerInset = UIEdgeInsets(top: 14, left: 8, bottom: 14, right: 16)
        view.lineSelectionDisplayType = .line
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.smartInsertDeleteType = .no
        view.spellCheckingType = .no
        view.alwaysBounceVertical = true
        view.keyboardDismissMode = .interactive
        view.accessibilityIdentifier = "editor-text"
        EditorAccessibility.label(view, as: name)
        context.coordinator.labelledName = name
        EditorFindFieldLabeler.shared.install()
        controller.textView = view
        return view
    }

    func updateUIView(_ view: TextView, context: Context) {
        let coordinator = context.coordinator
        if coordinator.labelledName != name {
            coordinator.labelledName = name
            EditorAccessibility.label(view, as: name)
        }
        coordinator.onEdit = onEdit
        coordinator.editable = editable
        if coordinator.contentSize != contentSize || coordinator.theme == nil {
            coordinator.contentSize = contentSize
            let theme = WharfEditorTheme(contentSize: contentSize)
            coordinator.theme = theme
            view.theme = theme
        }
        if view.showLineNumbers != showLineNumbers { view.showLineNumbers = showLineNumbers }
        if view.isLineWrappingEnabled != wrapLines { view.isLineWrappingEnabled = wrapLines }
        let ending: LineEnding = switch lineBreak { case .lf: .lf; case .crlf: .crlf; case .cr: .cr }
        if view.lineEndings != ending { view.lineEndings = ending }
        if coordinator.appliedRevision != loaded.revision {
            coordinator.apply(loaded, to: view)
        }
        let canEdit = editable && coordinator.stateReady
        if view.isEditable != canEdit { view.isEditable = canEdit }
    }

    @MainActor
    final class Coordinator {
        var onEdit: () -> Void = {}
        var editable = false
        var contentSize: UIContentSizeCategory?
        var theme: WharfEditorTheme?
        var appliedRevision: Int?
        var stateReady = false
        /// The file name the text-input view was last named after.
        var labelledName: String?

        /// Parses on a background queue; only the latest revision is applied.
        func apply(_ loaded: LoadedText, to view: TextView) {
            let revision = loaded.revision
            appliedRevision = revision
            stateReady = false
            view.isEditable = false
            let job = StateJob(text: loaded.text, theme: theme ?? WharfEditorTheme(contentSize: .large), language: loaded.highlighted ? loaded.language : .plainText)
            Task { [weak self, weak view] in
                let state = await Task.detached(priority: .userInitiated) { job.makeState() }.value
                guard let self, let view, self.appliedRevision == revision else { return }
                view.setState(state.value)
                if let theme = self.theme { view.theme = theme }
                self.stateReady = true
                view.isEditable = self.editable
            }
        }
    }
}

extension CodeEditor.Coordinator: @preconcurrency TextViewDelegate {
    func textViewDidChange(_ textView: TextView) { onEdit() }
}

/// Carries non-Sendable Runestone values to and from the parsing queue.
/// Each value is used by one thread at a time.
private struct StateJob: @unchecked Sendable {
    let text: String
    let theme: WharfEditorTheme
    let language: EditorLanguage

    func makeState() -> StateBox {
        if let treeSitter = language.treeSitterLanguage {
            return StateBox(value: TextViewState(text: text, theme: theme, language: treeSitter, languageProvider: EditorLanguageProvider()))
        }
        return StateBox(value: TextViewState(text: text, theme: theme))
    }
}

private struct StateBox: @unchecked Sendable {
    let value: TextViewState
}

/// Checks of Runestone's real output, used by tests.
enum EditorProbe {
    /// The color Runestone renders at the first occurrence of `token`.
    static func color(of token: String, in text: String, language: EditorLanguage) -> UIColor? {
        guard let treeSitter = language.treeSitterLanguage else { return nil }
        let highlighter = StringSyntaxHighlighter(theme: WharfEditorTheme(contentSize: .large), language: treeSitter, languageProvider: EditorLanguageProvider())
        let attributed = highlighter.syntaxHighlight(text)
        let range = (text as NSString).range(of: token)
        guard range.location != NSNotFound else { return nil }
        return attributed.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? UIColor
    }

    /// Time to build the editor state (the parse) for a text, as the editor does.
    static func stateCreationTime(text: String, language: EditorLanguage) -> Duration {
        ContinuousClock().measure {
            _ = StateJob(text: text, theme: WharfEditorTheme(contentSize: .large), language: language).makeState()
        }
    }
}

extension EditorLanguage {
    var treeSitterLanguage: TreeSitterLanguage? {
        switch self {
        case .swift: .swift
        case .python: .python
        case .json: .json
        case .markdown: .markdown
        case .plainText: nil
        }
    }
}

/// Languages embedded in Markdown: inline formatting and fenced code.
final class EditorLanguageProvider: TreeSitterLanguageProvider {
    func treeSitterLanguage(named languageName: String) -> TreeSitterLanguage? {
        switch languageName.lowercased() {
        case "markdown_inline": .markdownInline
        case "markdown", "md": .markdown
        case "swift": .swift
        case "python", "py": .python
        case "json": .json
        default: nil
        }
    }
}

/// SF Mono 14 pt scaled with Dynamic Type, and the design's semantic syntax colors.
final class WharfEditorTheme: Runestone.Theme {
    let font: UIFont
    let lineNumberFont: UIFont
    let textColor = UIColor.label
    let gutterBackgroundColor = UIColor.systemBackground
    let gutterHairlineColor = UIColor.separator
    let lineNumberColor = WharfColor.mutedForegroundUIColor
    let selectedLineBackgroundColor = UIColor.secondarySystemBackground
    let selectedLinesLineNumberColor = UIColor.label
    let selectedLinesGutterBackgroundColor = UIColor.secondarySystemBackground
    let invisibleCharactersColor = UIColor.tertiaryLabel
    let pageGuideHairlineColor = UIColor.separator
    let pageGuideBackgroundColor = UIColor.secondarySystemBackground
    let markedTextBackgroundColor = UIColor.systemFill

    static let keyword = UIColor(light: 0x8B2CA3, dark: 0xD89BEA)
    static let type = UIColor(light: 0x005AC1, dark: 0x88BAFF)
    static let string = UIColor(light: 0xA13024, dark: 0xFFB299)
    static let comment = UIColor(light: 0x626267, dark: 0xAEB0B8)
    // Keep the Find fill bright behind black text even when Increase Contrast darkens system yellow.
    private static let findYellow = UIColor(light: 0xFFCC00, dark: 0xFFD600)

    init(contentSize: UIContentSizeCategory) {
        let traits = UITraitCollection(preferredContentSizeCategory: contentSize)
        let metrics = UIFontMetrics(forTextStyle: .body)
        font = metrics.scaledFont(for: .monospacedSystemFont(ofSize: 14, weight: .regular), compatibleWith: traits)
        lineNumberFont = metrics.scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular), compatibleWith: traits)
    }

    func highlightedRange(forFoundTextRange foundTextRange: NSRange, ofStyle style: UITextSearchFoundTextStyle) -> HighlightedRange? {
        // Override syntax colors only inside matches. Other results sit on a tint of the editor background.
        switch style {
        case .highlighted:
            return HighlightedRange(range: foundTextRange, color: Self.findYellow, foregroundColor: .black,
                                    cornerRadius: 5, presentationRole: .selectedSearchResult)
        case .found:
            return HighlightedRange(range: foundTextRange, color: Self.findYellow.withAlphaComponent(0.2), foregroundColor: textColor,
                                    cornerRadius: 3, presentationRole: .foundSearchResult)
        case .normal: return nil
        @unknown default: return nil
        }
    }

    func textColor(for highlightName: String) -> UIColor? {
        switch Self.role(for: highlightName) {
        case .keyword: Self.keyword
        case .type: Self.type
        case .string: Self.string
        case .comment: Self.comment
        case nil: nil
        }
    }

    func fontTraits(for highlightName: String) -> FontTraits {
        if highlightName.hasPrefix("text.title") || highlightName.hasPrefix("text.strong") { return .bold }
        if highlightName.hasPrefix("text.emphasis") { return .italic }
        return []
    }

    enum Role { case keyword, type, string, comment }

    /// Maps tree-sitter capture names to the four palette roles. Unlisted
    /// captures use the primary text color.
    static func role(for name: String) -> Role? {
        if name.hasPrefix("comment") || name.hasPrefix("punctuation.special") { return .comment }
        if name.hasPrefix("string.special.key") || name.hasPrefix("text.uri") || name.hasPrefix("text.reference") { return .type }
        if name.hasPrefix("string") || name.hasPrefix("text.literal") || name.hasPrefix("character") || name.hasPrefix("escape") { return .string }
        if name.hasPrefix("keyword") || name.hasPrefix("include") || name.hasPrefix("constant.builtin") || name.hasPrefix("text.title") || name.hasPrefix("boolean") {
            return .keyword
        }
        if name.hasPrefix("type") || name.hasPrefix("constructor") || name.hasPrefix("attribute") { return .type }
        return nil
    }
}

private extension UIColor {
    convenience init(light: UInt32, dark: UInt32) {
        self.init { traits in
            let value = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((value >> 16) & 0xFF) / 255,
                green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255,
                alpha: 1
            )
        }
    }
}
