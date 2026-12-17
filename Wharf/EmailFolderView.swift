import Observation
import SwiftUI

/// The IMAP server name is the mailbox identity, not a file-system path.
/// Encode it into one route component so slashes and virtual folder names never collide.
struct EmailMailboxRoute: Identifiable, Sendable {
    let mailbox: String
    var id: String { Self.path(for: mailbox) }

    private static let prefix = "email-mailbox:"

    static func path(for mailbox: String) -> String {
        prefix + Data(mailbox.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-")
    }

    static func mailbox(for path: String) -> String? {
        guard path.hasPrefix(prefix) else { return nil }
        let encoded = path.dropFirst(prefix.count).replacingOccurrences(of: "_", with: "/").replacingOccurrences(of: "-", with: "+")
        guard let bytes = Data(base64Encoded: encoded), !bytes.isEmpty else { return nil }
        return String(data: bytes, encoding: .utf8)
    }
}

struct EmailSenderKey: Hashable, Sendable {
    let address: String?

    init(_ sender: String) {
        // The engine provides the parsed From address (no display name or angle brackets).
        // Preserve the potentially case-sensitive local-part; only fold the domain.
        let value = sender.trimmingCharacters(in: .whitespacesAndNewlines)
        if let at = value.lastIndex(of: "@"), at != value.startIndex, value.index(after: at) != value.endIndex {
            address = String(value[..<at]) + "@" + value[value.index(after: at)...].lowercased()
        } else {
            address = nil
        }
    }

    var title: String { address ?? String(localized: "Unknown Sender") }
}

struct EmailMailboxSnapshot: Sendable {
    let files: [EmailAttachment]
    let senders: [EmailSenderKey]
    let filesBySender: [EmailSenderKey: [EmailAttachment]]

    init(_ attachments: [EmailAttachment]) {
        files = attachments.sorted {
            if $0.sent != $1.sent {
                guard let lhs = $0.sent else { return false }
                guard let rhs = $1.sent else { return true }
                return lhs > rhs
            }
            return $0.id < $1.id
        }
        let groups = Dictionary(grouping: files) { EmailSenderKey($0.sender) }
        filesBySender = groups
        senders = groups.keys.sorted { lhs, rhs in
            let order = lhs.title.localizedStandardCompare(rhs.title)
            if order == .orderedSame { return (lhs.address ?? "") < (rhs.address ?? "") }
            return order == .orderedAscending
        }
    }
}

/// One in-session metadata owner for the mailbox and both virtual folder levels.
@MainActor @Observable
private final class EmailListing<Value: Sendable> {
    private(set) var value: Value?
    private(set) var issue: EmailBrowseIssue?
    private var request: UUID?

    func load(discardingSnapshot: Bool = false, _ fetch: @MainActor () async throws -> Value) async {
        if discardingSnapshot { value = nil }
        let token = UUID()
        request = token
        issue = nil
        defer { if request == token { request = nil } }
        do {
            try Task.checkCancellation()
            let next = try await fetch()
            guard request == token, !Task.isCancelled else { return }
            value = next
        } catch {
            guard request == token, !Task.isCancelled else { return }
            issue = EmailBrowseIssue(error)
        }
    }
}

struct EmailFolderView: View {
    let connection: Connection
    let path: String

    var body: some View {
        if path.isEmpty {
            EmailMailboxList(connection: connection)
        } else if let mailbox = EmailMailboxRoute.mailbox(for: path) {
            EmailMailboxPage(connection: connection, mailbox: mailbox)
        } else {
            WharfEmptyState(Text("Couldn’t Load Attachments"), systemImage: "exclamationmark.triangle") { EmptyView() }
                .navigationTitle(connection.name)
        }
    }
}

private struct EmailMailboxList: View {
    @EnvironmentObject private var model: AppModel
    let connection: Connection
    @State private var listing = EmailListing<[EmailMailboxRoute]>()
    @State private var editConnection: Connection?

    var body: some View {
        List {
            if let issue = listing.issue, listing.value != nil {
                EmailIssueRow(issue: issue, retry: { Task { await reload() } }, edit: edit)
                previouslyLoaded
            }
            if let mailboxes = listing.value {
                ForEach(mailboxes) { route in
                    NavigationLink(value: FolderRoute(location: .connection(connection.id), path: route.id)) {
                        EmailBrowserRow(title: route.mailbox, symbol: "folder", type: String(localized: "Folder"), isFolder: true)
                    }
                }
            }
        }
        // Loading, error and empty states sit centred over the list, not in a row.
        .overlay {
            if let issue = listing.issue {
                if listing.value == nil {
                    EmailIssuePane(issue: issue, retry: { Task { await reload() } }, edit: edit)
                }
            } else if let mailboxes = listing.value {
                if mailboxes.isEmpty {
                    WharfEmptyState(Text("This Folder Is Empty"), systemImage: "folder") { EmptyView() }
                }
            } else {
                EmailLoadingState(title: "Loading Folders…")
            }
        }
        .emailListStyle(title: connection.name)
        .task { if listing.value == nil && listing.issue == nil { await reload() } }
        .refreshable { await reload() }
        .sheet(item: $editConnection, onDismiss: { Task { await reload(discardingSnapshot: true) } }) {
            EditConnectionView(connection: $0)
        }
    }

    private func edit() { editConnection = model.emailConnection(for: .connection(connection.id)) }

    private func reload(discardingSnapshot: Bool = false) async {
        guard let current = model.emailConnection(for: .connection(connection.id)) else { return }
        await listing.load(discardingSnapshot: discardingSnapshot) {
            let mailboxes = try await EmailEngine.mailboxes(connection: current)
            var seen = Set<String>()
            return mailboxes.filter { !$0.isEmpty }
                .map { EmailMailboxRoute(mailbox: $0) }.filter { seen.insert($0.id).inserted }
        }
    }
}

private struct EmailMailboxPage: View {
    private enum Scope {
        case mailbox, bySender, sender(EmailSenderKey)
    }

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    let connection: Connection
    let mailbox: String
    private let scope: Scope
    @State private var listing: EmailListing<EmailMailboxSnapshot>
    @State private var query = ""
    @State private var showTransfers = false
    @State private var plan: TransferPlan?
    @State private var editConnection: Connection?
    @State private var pending: FileAction?
    @State private var actionIssue: ActionIssue?

    private enum FileAction: Hashable {
        case open(EmailAttachment), share(EmailAttachment)
    }

    private struct ActionIssue {
        let issue: EmailBrowseIssue
        let action: FileAction
    }

    init(connection: Connection, mailbox: String) {
        self.init(connection: connection, mailbox: mailbox, scope: .mailbox, listing: EmailListing())
    }

    private init(connection: Connection, mailbox: String, scope: Scope, listing: EmailListing<EmailMailboxSnapshot>) {
        self.connection = connection
        self.mailbox = mailbox
        self.scope = scope
        _listing = State(initialValue: listing)
    }

    private var title: String {
        switch scope {
        case .mailbox: mailbox
        case .bySender: String(localized: "By Sender")
        case .sender(let sender): sender.title
        }
    }

    private var currentConnection: Connection? {
        model.emailConnection(for: .connection(connection.id))
    }

    var body: some View {
        List {
            if case .mailbox = scope {
                NavigationLink {
                    EmailMailboxPage(connection: connection, mailbox: mailbox, scope: .bySender, listing: listing)
                } label: {
                    EmailBrowserRow(title: String(localized: "By Sender"), symbol: "folder", type: String(localized: "Folder"), isFolder: true)
                }
                .disabled(listing.value == nil && listing.issue == nil)
            }
            if let issue = listing.issue, listing.value != nil {
                EmailIssueRow(issue: issue, retry: { Task { await reload() } }, edit: edit)
                previouslyLoaded
            }
            if case .some(.share(_)) = pending {
                VStack(spacing: 8) {
                    ProgressView("Preparing to Share…")
                    Button("Cancel", role: .cancel) { pending = nil }.frame(minHeight: 44)
                }
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)
            }
            if let listing = listing.value {
                snapshotContent(listing)
            }
        }
        // Loading, error, empty and no-results states sit centred over the list.
        .overlay {
            if let issue = listing.issue {
                if listing.value == nil {
                    EmailIssuePane(issue: issue, retry: { Task { await reload() } }, edit: edit)
                }
            } else if let snapshot = listing.value {
                if isEmpty(snapshot) { emptyState }
            } else {
                EmailLoadingState(title: "Loading Attachments…")
            }
        }
        .emailListStyle(title: title)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            BrowserDock(query: $query, prompt: String(localized: "Search This Folder"), showTransfers: $showTransfers, background: WharfColor.page)
        }
        .task {
            if case .mailbox = scope, listing.value == nil, listing.issue == nil { await reload() }
        }
        .task(id: pending) {
            if let pending { await perform(pending) }
        }
        .onDisappear { pending = nil }
        .refreshable { await reload() }
        .sheet(item: $plan) { DestinationPicker(plan: $0) }
        .sheet(isPresented: $showTransfers) { TransfersView() }
        .sheet(item: $editConnection, onDismiss: { Task { await reload(discardingSnapshot: true) } }) {
            EditConnectionView(connection: $0)
        }
        .alert(actionIssue?.issue.title ?? "", isPresented: Binding(get: { actionIssue != nil }, set: { if !$0 { actionIssue = nil } }), presenting: actionIssue) { failure in
            if failure.issue.unavailable {
                Button("OK") { Task { await reload(discardingSnapshot: true) } }
            } else {
                if failure.issue.retry { Button("Try Again") { pending = failure.action } }
                if failure.issue.edit { Button("Edit Connection", action: edit) }
                Button("Cancel", role: .cancel) { }
            }
        } message: { failure in
            Text(failure.issue.message)
        }
    }

    @ViewBuilder
    private func snapshotContent(_ snapshot: EmailMailboxSnapshot) -> some View {
        switch scope {
        case .bySender:
            ForEach(senders(in: snapshot), id: \.self) { sender in
                NavigationLink {
                    EmailMailboxPage(connection: connection, mailbox: mailbox, scope: .sender(sender), listing: listing)
                } label: {
                    EmailBrowserRow(title: sender.title, symbol: "folder", type: String(localized: "Folder"), isFolder: true)
                }
            }
        case .mailbox, .sender:
            ForEach(files(in: snapshot)) { attachment in
                attachmentRow(attachment)
            }
        }
    }

    private func senders(in snapshot: EmailMailboxSnapshot) -> [EmailSenderKey] {
        snapshot.senders.filter { matches($0.title) }
    }

    private func files(in snapshot: EmailMailboxSnapshot) -> [EmailAttachment] {
        attachments(in: snapshot).filter { matches($0.name) || matches(EmailSenderKey($0.sender).title) }
    }

    private func isEmpty(_ snapshot: EmailMailboxSnapshot) -> Bool {
        if case .bySender = scope { return senders(in: snapshot).isEmpty }
        return files(in: snapshot).isEmpty
    }

    private func attachments(in snapshot: EmailMailboxSnapshot) -> [EmailAttachment] {
        if case .sender(let sender) = scope { return snapshot.filesBySender[sender] ?? [] }
        return snapshot.files
    }

    private func matches(_ label: String) -> Bool { query.isEmpty || label.localizedStandardContains(query) }

    @ViewBuilder private var emptyState: some View {
        if query.isEmpty {
            WharfEmptyState(Text("No Attachments"), systemImage: "paperclip",
                            description: Text("No files are attached to the email in this folder.")) { EmptyView() }
        } else {
            WharfEmptyState(Text("No Results"), systemImage: "magnifyingglass",
                            description: Text("No items in this folder match “\(query)”.")) { EmptyView() }
        }
    }

    private func attachmentRow(_ attachment: EmailAttachment) -> some View {
        let filename = attachment.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? String(localized: "Attachment") : attachment.name
        let sender = EmailSenderKey(attachment.sender).title
        let date = attachment.sent?.formatted(date: .abbreviated, time: .shortened)
        let metadata = date.map { String(localized: "\($0) · \(sender)") } ?? sender
        let file = EngineItem(name: attachment.name, path: attachment.id, isDir: false, size: 0, hasSize: false)
        let symbol = FileText.symbol(for: file)
        return Button { pending = .open(attachment) } label: {
            EmailBrowserRow(title: filename, subtitle: metadata, symbol: symbol == "doc" ? mimeSymbol(attachment.mimeType) : symbol, type: FileSort.kind(file))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Open", systemImage: "doc") { pending = .open(attachment) }
            Button("Copy To…", systemImage: "document.on.document") { copy(attachment) }
            Button("Share", systemImage: "square.and.arrow.up") { pending = .share(attachment) }
        }
        .accessibilityAction(named: Text("Copy To…")) { copy(attachment) }
        .accessibilityAction(named: Text("Share")) { pending = .share(attachment) }
        .disabled(pending != nil || viewer.fetching != nil)
        .listRowBackground(Color.clear)
    }

    private func mimeSymbol(_ mime: String) -> String {
        switch mime.lowercased().split(separator: "/").first {
        case "image": "photo"
        case "audio": "waveform"
        case "video": "film"
        default: "doc"
        }
    }

    private func copy(_ attachment: EmailAttachment) {
        guard currentConnection != nil else { return }
        // The picker uses one name for display and the proposed destination.
        // Only adjust malformed leaves; the opaque source is never adjusted.
        let leaf = EmailCopyAdapter.isSafeLeaf(attachment.name) ? attachment.name : EmailEngine.safeLeaf(attachment.name)
        plan = TransferPlan(action: "copy", name: leaf, source: .connection(connection.id), sourceDirectory: "", sourcePaths: [leaf: attachment.id])
    }

    private func perform(_ action: FileAction) async {
        defer { if pending == action && !Task.isCancelled { pending = nil } }
        guard let currentConnection, !Task.isCancelled else { return }
        do {
            switch action {
            case .open(let attachment):
                try await EmailEngine.open(attachment: attachment, from: currentConnection, using: viewer)
            case .share(let attachment):
                let staged = try await EmailEngine.materialize(connectionID: currentConnection.id, route: attachment.id, displayName: attachment.name)
                let preview = EmailPreviewFile(staged)
                guard pending == action, !Task.isCancelled else { return }
                viewer.shareFile = ShareFile(url: preview.url, emailPreview: preview, emailSource: .connection(currentConnection.id))
            }
        } catch {
            guard pending == action, !Task.isCancelled, (error as? EngineFailure)?.code != "canceled" else { return }
            let failureTitle: String = if case .open = action { String(localized: "Couldn’t Open Attachment") } else { String(localized: "Couldn’t Share Attachment") }
            actionIssue = ActionIssue(issue: EmailBrowseIssue(error, actionFailureTitle: failureTitle), action: action)
        }
    }

    private func edit() { editConnection = currentConnection }

    private func reload(discardingSnapshot: Bool = false) async {
        guard let currentConnection else { return }
        await listing.load(discardingSnapshot: discardingSnapshot) {
            EmailMailboxSnapshot(try await EmailEngine.attachments(connection: currentConnection, mailbox: mailbox))
        }
    }
}

private struct EmailBrowseIssue {
    let title: String
    let message: String
    var edit = false
    var retry = true
    var unavailable = false

    init(_ error: Error, actionFailureTitle: String? = nil) {
        switch (error as? EngineFailure)?.code {
        case "email_auth", "auth":
            title = String(localized: "Can’t Sign In")
            message = String(localized: "Check your user name and app password.")
            edit = true
            retry = false
        case "email_tls", "trust":
            title = String(localized: "Can’t Verify Mail Server")
            message = String(localized: "Check the server address or ask your mail provider for help.")
            edit = true
            retry = false
        case "email_offline", "offline":
            title = String(localized: "You’re Offline")
            message = String(localized: "Connect to a network, then try again.")
        case "email_timeout", "timeout":
            title = String(localized: "Connection Timed Out")
            message = String(localized: "The mail server didn’t respond. Check the server address and port, then try again.")
            edit = true
        case "email_gone" where actionFailureTitle != nil,
             "email_stale" where actionFailureTitle != nil,
             "notfound" where actionFailureTitle != nil:
            title = String(localized: "Attachment No Longer Available")
            message = String(localized: "The email or attachment may have been moved or deleted.")
            unavailable = true
        case "email_connect":
            title = String(localized: "Couldn’t Connect")
            message = String(localized: "Check your connection settings, then try again.")
            edit = true
        default:
            title = actionFailureTitle ?? String(localized: "Couldn’t Load Attachments")
            message = String(localized: "Try again.")
        }
    }
}

/// The error state over an empty list: Try Again prominent, Edit Connection
/// secondary (prominent when it is the only way forward). It is an overlay,
/// not a List row, so each button is its own tap target.
private struct EmailIssuePane: View {
    let issue: EmailBrowseIssue
    let retry: () -> Void
    let edit: () -> Void

    var body: some View {
        WharfEmptyState(issue.title, systemImage: "exclamationmark.triangle", description: Text(issue.message)) {
            if issue.retry { Button("Try Again", action: retry).buttonStyle(.wharfPrimaryInline) }
            if issue.edit {
                if issue.retry {
                    Button("Edit Connection", action: edit).wharfSecondaryButton()
                } else {
                    Button("Edit Connection", action: edit).buttonStyle(.wharfPrimaryInline)
                }
            }
        }
    }
}

/// The same error above previously loaded rows: one row whose text actions
/// each have their own hit area.
private struct EmailIssueRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let issue: EmailBrowseIssue
    let retry: () -> Void
    let edit: () -> Void

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 24))
        WharfInlineErrorRow(title: Text(issue.title), message: Text(issue.message)) {
            layout {
                if issue.retry { Button("Try Again", action: retry).buttonStyle(.wharfRowAction) }
                if issue.edit { Button("Edit Connection", action: edit).buttonStyle(.wharfRowAction) }
            }
        }
        .listRowSeparator(.hidden)
    }
}

private struct EmailLoadingState: View {
    let title: LocalizedStringKey

    var body: some View {
        ProgressView { Text(title).foregroundStyle(WharfColor.mutedForeground) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct EmailBrowserRow: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let title: String
    var subtitle: String?
    let symbol: String
    let type: String
    var isFolder = false
    @ScaledMetric(relativeTo: .title2) private var glyphSlot: CGFloat = 32

    var body: some View {
        // At accessibility sizes the glyph lines up with the first line of the
        // title, in a slot that grows with it (spec §6.14).
        HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .firstTextBaseline : .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.title2).frame(width: glyphSlot)
                .foregroundStyle(isFolder ? WharfColor.accent : WharfColor.mutedForeground)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.body).foregroundStyle(.primary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1).truncationMode(.middle)
                if let subtitle { Text(subtitle).font(.footnote).foregroundStyle(WharfColor.mutedForeground) }
            }
            Spacer(minLength: 0)
        }
        .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 76 : 64)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(title))
        .accessibilityValue(Text([type, subtitle].compactMap { $0 }.joined(separator: ", ")))
    }
}

private var previouslyLoaded: some View {
    Text("Previously loaded files. Refresh to check availability.")
        .font(.footnote).foregroundStyle(WharfColor.mutedForeground)
        .listRowSeparator(.hidden)
}

private extension View {
    func emailListStyle(title: String) -> some View {
        self.listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(WharfColor.page)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
    }
}
