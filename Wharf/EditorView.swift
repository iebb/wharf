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
    @State private var closeAfterSave = false
    @State private var showChanged = false
    @State private var confirmReplace = false
    @State private var showFailed = false
    @State private var failure: EngineFailureSummary?
    @State private var partialTemp: String?
    @State private var partialBackup: String?
    /// A file a successful save couldn't remove, shown once.
    @State private var leftoverNotice: String?
    @State private var closeAfterNotice = false
    @State private var showReadOnly = false
    @State private var showGoToLine = false
    @State private var goToLineText = ""
    @State private var showSaveCopy = false
    @State private var copyName = ""
    @State private var copyProblem: String?
    @State private var savedLocation: String?
    @State private var copyPlan: TransferPlan?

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

    var body: some View {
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
        .onDisappear { if dirty { session?.keepDraft(controller.text) } }
        .onChange(of: viewer.editorCloseRequest) { confirmClose = true }
        .task(id: savedLocation) {
            guard savedLocation != nil else { return }
            try? await Task.sleep(for: .seconds(4))
            savedLocation = nil
        }
        .interactiveDismissDisabled(dirty)
        .confirmationDialog("Save Changes to “\(name)”?", isPresented: $confirmClose, titleVisibility: .visible) {
            Button("Save") { closeAfterSave = true; Task { await save() } }
            Button("Don't Save", role: .destructive) { viewer.closeSurface() }
            Button("Cancel", role: .cancel) { viewer.keepEditorOpen() }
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
        .alert("Go to Line", isPresented: $showGoToLine) {
            TextField("Line", text: $goToLineText).keyboardType(.numberPad)
            Button("Go") { if let line = Int(goToLineText) { controller.goToLine(line) } }
            Button("Cancel", role: .cancel) { }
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
            ContentUnavailableView {
                Label("Couldn't Read “\(name)”", systemImage: "exclamationmark.circle")
            } description: {
                Text(readFailureMessage(failure))
            } actions: {
                Button("Try Again") { Task { await session?.open(documentID) } }
            }
        }
    }

    private func unavailable(_ message: LocalizedStringKey) -> some View {
        ContentUnavailableView {
            Label("Can't Open “\(name)”", systemImage: "doc")
        } description: {
            Text(message)
        } actions: {
            if viewer.canDownload(from: documentID.location) {
                Button("Download…", systemImage: "arrow.down.to.line") {
                    guard viewer.canDownload(from: documentID.location) else { return }
                    copyPlan = TransferPlan(action: "copy", name: documentID.name, source: documentID.location,
                                            sourceDirectory: documentID.directory, intent: .download)
                }
            }
            Button("Copy To…") {
                copyPlan = TransferPlan(action: "copy", name: documentID.name, source: documentID.location, sourceDirectory: documentID.directory)
            }
            if isLocal, let spec = try? model.spec(for: documentID.location, directory: documentID.directory) {
                ShareLink(item: URL(fileURLWithPath: spec.root).appendingPathComponent(documentID.name))
            }
        }
    }

    private func readFailureMessage(_ failure: EngineFailureSummary) -> String {
        if failure.code == "denied" { return String(localized: "You don't have permission to open this file.") }
        let error = EngineFailure(code: failure.code, message: failure.message, data: nil)
        return FileText.listing(error, name: locationTitle, isConnection: !isLocal).message
    }

    private func requestClose() {
        if dirty { confirmClose = true } else { viewer.closeSurface() }
    }

    /// Ends a close that was waiting on a save; the draft stays open.
    private func cancelClose() {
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
            Button("Go to Line", systemImage: "arrow.right.to.line") { goToLineText = ""; showGoToLine = true }
            Toggle("Line Numbers", systemImage: "list.number", isOn: $showLineNumbers)
            Toggle("Wrap Lines", systemImage: "text.justify.left", isOn: $wrapLines)
            Divider()
            // Shares the file as last saved, not the unsaved draft.
            Button("Share", systemImage: "square.and.arrow.up") {
                viewer.share(FileRef(location: documentID.location, directory: documentID.directory, name: documentID.name, size: nil))
            }
        } label: {
            Label("More", systemImage: "ellipsis.circle")
        }
    }

    /// Whether the status bar has anything to show. When it doesn't, the
    /// bar and its background are left out and the editor takes the space.
    private var hasStatus: Bool {
        guard let session, session.phase == .ready else { return false }
        return savedLocation != nil || session.readOnly || !dynamicTypeSize.isAccessibilitySize
    }

    @ViewBuilder
    private var statusBar: some View {
        if let session, hasStatus {
            VStack(alignment: .leading, spacing: 4) {
                if let savedLocation {
                    Label("Saved to “\(savedLocation)”", systemImage: "checkmark.circle")
                }
                if session.sizeReadOnly {
                    Label("Read Only", systemImage: "lock")
                    Text("This file is too large to edit in Wharf. You can still view it.").foregroundStyle(.secondary)
                } else if session.permissionReadOnly {
                    Label("Read Only", systemImage: "lock")
                    Text("You don't have permission to change this file.").foregroundStyle(.secondary)
                }
                // Supplementary; yields to the editing area at accessibility sizes.
                if !dynamicTypeSize.isAccessibilitySize {
                    Text(verbatim: "\(session.language.label) · \(session.encoding.label) · \(session.lineBreak.label)")
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(Text("\(session.language.label), \(session.encoding.label), \(session.lineBreak.label) line endings"))
                }
            }
            .font(.footnote)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
        }
    }

    private func save(replace: Bool = false) async {
        guard let session else { return }
        handle(await session.perform(.overwrite(replace: replace), text: controller.text))
    }

    private func retry() async {
        guard let session, let outcome = await session.retryFailed(text: controller.text) else { return }
        handle(outcome)
    }

    private func beginSaveCopy() {
        copyName = NameRules.keepBothName(original: name, existing: [])
        copyProblem = nil
        showSaveCopy = true
    }

    private func saveCopy() async {
        guard let session else { return }
        if let problem = NameRules.problem(for: copyName) {
            copyProblem = problem
            showSaveCopy = true
            return
        }
        handle(await session.perform(.copy(name: copyName), text: controller.text))
    }

    private func handle(_ outcome: SaveOutcome) {
        switch outcome {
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
        case .failed(let summary):
            failure = summary
            showFailed = true
        }
    }
}

/// Lets SwiftUI commands reach the UIKit text view.
@MainActor
final class EditorController {
    weak var textView: TextView?

    var text: String { textView?.text ?? "" }

    func find(replace: Bool) {
        guard let textView else { return }
        _ = textView.becomeFirstResponder()
        textView.findInteraction?.presentFindNavigator(showingReplace: replace)
    }

    @discardableResult
    func goToLine(_ line: Int) -> Bool {
        guard let textView, textView.goToLine(max(line, 1) - 1) else { return false }
        // The jump raises the keyboard, which then covers the line. Scroll again
        // once the editor has been resized for it.
        Task { [weak textView] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let textView else { return }
            textView.scrollRangeToVisible(textView.selectedRange)
        }
        return true
    }
}

struct CodeEditor: UIViewRepresentable {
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
        controller.textView = view
        return view
    }

    func updateUIView(_ view: TextView, context: Context) {
        let coordinator = context.coordinator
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
    let lineNumberColor = UIColor.secondaryLabel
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

    init(contentSize: UIContentSizeCategory) {
        let traits = UITraitCollection(preferredContentSizeCategory: contentSize)
        let metrics = UIFontMetrics(forTextStyle: .body)
        font = metrics.scaledFont(for: .monospacedSystemFont(ofSize: 14, weight: .regular), compatibleWith: traits)
        lineNumberFont = metrics.scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular), compatibleWith: traits)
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
