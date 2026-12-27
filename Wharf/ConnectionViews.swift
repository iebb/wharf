import SwiftUI
import UniformTypeIdentifiers

struct AddConnectionView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var model: AppModel
    @State private var query = ""
    @State private var service: Service?

    var body: some View {
        NavigationStack {
            ScrollView {
                let storage = services.filter { $0 != .telegram }
                let messaging = services.filter { $0 == .telegram }
                if storage.isEmpty && messaging.isEmpty {
                    // Keep the empty state in the keyboard-resized scroll content.
                    ContentUnavailableView("No Matching Services", systemImage: "magnifyingglass")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 14)
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        if !storage.isEmpty { section("Servers & Storage", storage) }
                        if !messaging.isEmpty { section("Messaging", messaging) }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 14)
                }
            }
            // The bottom search bar's safe-area inset keeps the last tile
            // above it; this is only the breathing room below the grid.
            .contentMargins(.bottom, 24, for: .scrollContent)
            .background(WharfColor.page.ignoresSafeArea())
            .navigationTitle("Add Connection")
            .navigationBarTitleDisplayMode(.inline)
            .modifier(AddConnectionSubtitle())
            .searchable(text: $query, prompt: "Search Services")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .navigationDestination(item: $service) { item in
                ConnectionEditor(service: item, existing: nil, onSampleConnected: { dismiss() })
            }
        }
        .onChange(of: model.savedConnectionID) { _, id in if id != nil { dismiss() } }
    }

    private func section(_ title: LocalizedStringKey, _ items: [Service]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(WharfColor.mutedForeground)
                .accessibilityAddTraits(.isHeader)
                .padding(.leading, 4)
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(items) { item in tile(item) }
            }
        }
    }

    private var columns: [GridItem] {
        dynamicTypeSize.isAccessibilitySize
            ? [GridItem(.flexible())]
            : [GridItem(.adaptive(minimum: 136), spacing: 12)]
    }

    private func tile(_ item: Service) -> some View {
        Button { service = item } label: {
            VStack(alignment: .leading, spacing: 8) {
                KindSquare(kind: PlaceKind(item), size: 40)
                Text(item.title).font(.body.weight(.semibold)).foregroundStyle(.primary).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                Text(item.detail).font(.footnote).foregroundStyle(WharfColor.mutedForeground).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
                Spacer(minLength: 0)
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
            .wharfCard()
            .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("service-\(item.rawValue)")
    }

    private var services: [Service] {
        ServiceSearch.matching(SampleConnectionCatalogue.services, query: query)
    }
}

enum SampleConnectionCatalogue {
    static var services: [Service] { DropboxSample.catalogue + (OneDriveSample.enabled ? [.oneDriveSample] : []) + (GoogleDriveSample.enabled ? [.googleDriveSample] : []) }
}

/// "Choose where your files live." under the title (iOS 26), in the muted
/// text colour (the system subtitle grey is 3.33:1 on the sheet).
private struct AddConnectionSubtitle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            // The navigation bar draws `navigationSubtitle` in its own grey and
            // ignores a Text colour, so the subtitle is a toolbar item.
            content.toolbar {
                ToolbarItem(placement: .subtitle) {
                    Text("Choose where your files live.")
                        .font(.footnote)
                        .foregroundStyle(WharfColor.mutedForeground)
                }
            }
        } else {
            content
        }
    }
}

struct EditConnectionView: View {
    @Environment(\.dismiss) private var dismiss
    var connection: Connection

    var body: some View {
        NavigationStack {
            ConnectionEditor(service: connection.service, existing: connection)
        }
    }
}

struct ConnectionEditor: View {
    let service: Service
    let existing: Connection?
    var onSampleConnected: (() -> Void)? = nil

    var body: some View {
        if !EmailEngine.permits(service) || !DropboxSample.permits(service) || (service == .oneDriveSample && !OneDriveSample.enabled) || (service == .googleDriveSample && !GoogleDriveSample.enabled) {
            ContentUnavailableView("Connection Unavailable", systemImage: "folder")
        } else if service.isSampleFixture {
            if existing == nil, let onSampleConnected {
                SampleConnectionSetup(service: service, onConnected: onSampleConnected)
            } else {
                ContentUnavailableView("Connection Unavailable", systemImage: "folder")
            }
        } else if service == .telegram {
            TelegramConnectionView(existing: existing)
        } else if service == .email {
            EmailConnectionView(existing: existing)
        } else if service == .smb || service == .sftp {
            ConnectionFormView(service: service, existing: existing)
        } else {
            StorageConnectionForm(service: service, existing: existing)
        }
    }
}

/// Gives a one-line text field (about 22 pt tall) a 44 pt tall touch area
/// and accessibility frame (spec §9) without moving anything: the extra
/// height overlaps the space above and below the field instead of adding
/// to the row, and a tap in it focuses the field.
struct FieldTarget: ViewModifier {
    @State private var height: CGFloat = 44
    @FocusState private var focused: Bool

    func body(content: Content) -> some View {
        content
            .focused($focused)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .onTapGesture { focused = true }
            .padding(.vertical, -max(0, 44 - height) / 2)
    }
}

/// The values a person can edit in the SMB/SFTP form. The form counts as
/// changed only when these differ from the values it opened with, so loading
/// a saved connection into the fields never marks it changed (Ato 5506).
struct ConnectionFormFields: Equatable {
    var name = ""
    var address = ""
    var portText = ""
    var user = ""
    var share = ""
    var startFolder = ""
    var guest = false
    var usesPrivateKey = false
    var password = ""
    var passphrase = ""
    var keyReplaced = false
}

extension ConnectionFormFields {
    /// What the form shows when it opens: the saved connection, or a new form's defaults.
    /// Saved passwords, keys and passphrases stay in the Keychain and are never shown.
    init(service: Service, existing: Connection?) {
        portText = service == .sftp ? "22" : "445"
        guard let existing else { return }
        name = existing.name
        address = existing.address
        if let port = existing.port { portText = String(port) }
        user = existing.user
        share = existing.share
        startFolder = existing.startFolder
        guest = existing.guest
        usesPrivateKey = existing.usesPrivateKey
    }
}

/// New forms are pushed, whereas Edit is the root of its own sheet. Keep
/// native Back (and the pop gesture) until there's a draft to protect.
struct ConnectionDraftGuard: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDiscard = false
    private let isNew: Bool
    let dirty: Bool
    var guardsBack: Bool { isNew && dirty }

    init<Fields: Equatable>(isNew: Bool, original: Fields?, current: Fields) {
        self.isNew = isNew
        dirty = original.map { $0 != current } ?? false
    }

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden(guardsBack)
            .interactiveDismissDisabled(dirty)
            .toolbar {
                if guardsBack {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Back", systemImage: "chevron.backward") { confirmDiscard = true }
                    }
                } else if !isNew {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { if dirty { confirmDiscard = true } else { dismiss() } }
                    }
                }
            }
            .confirmationDialog("Discard Changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            }
    }
}

struct ConnectionFormView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    var service: Service
    var existing: Connection?

    @State private var name = ""
    @State private var address = ""
    @State private var portText = ""
    @State private var user = ""
    @State private var password = ""
    @State private var share = ""
    @State private var startFolder = ""
    @State private var guest = false
    @State private var usesPrivateKey = false
    @State private var passphrase = ""
    @State private var keyPEM = ""
    @State private var keyChosen = false
    @State private var keyReplaced = false
    @State private var hostKey = ""
    @State private var fingerprint = ""
    @State private var testStatus = ConnectionTestStatus()
    @State private var validation = ""
    @State private var showTrust = false
    @State private var trustChanged = false
    @State private var offeredFingerprint = ""
    @State private var offeredHostKey = ""
    @State private var chooseKey = false
    @State private var original: ConnectionFormFields?

    private var fields: ConnectionFormFields {
        ConnectionFormFields(name: name, address: address, portText: portText, user: user, share: share,
                             startFolder: startFolder, guest: guest, usesPrivateKey: usesPrivateKey,
                             password: password, passphrase: passphrase, keyReplaced: keyReplaced)
    }

    private var testing: Bool { testStatus.attempt != nil }

    var body: some View {
        Form {
            Section {
                labeled("Name", hint: "Choose a name for this connection.") {
                    TextField(text: $name, prompt: Text("Name")) { Text("Name") }
                        .textContentType(.name)
                        .accessibilityIdentifier("connection-name")
                }
                Text("Choose a name for this connection.")
                    .font(.footnote)
                    .foregroundStyle(WharfColor.mutedForeground)
                    .accessibilityHidden(true)
            }
            Section {
                labeled("Address") {
                    TextField(text: $address, prompt: Text(verbatim: service == .smb ? "nas.local" : "server.example.com")) { Text("Address") }
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .accessibilityIdentifier("connection-address")
                }
                if service == .sftp {
                    labeled("Port") { TextField(text: $portText, prompt: Text("Port")) { Text("Port") }.keyboardType(.numberPad) }
                }
                if service == .smb {
                    labeled("Share") { TextField(text: $share, prompt: Text("Share")) { Text("Share") }.textInputAutocapitalization(.never).autocorrectionDisabled() }
                    Toggle("Sign In as Guest", isOn: $guest)
                }
                if !guest {
                    labeled("User Name") {
                        TextField(text: $user, prompt: Text("User Name")) { Text("User Name") }.textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityIdentifier("connection-user")
                    }
                    if service == .sftp {
                        Picker("Authentication", selection: $usesPrivateKey) {
                            Text("Password").tag(false)
                            Text("Private Key").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .listRowSeparator(.hidden)
                    }
                    if service == .sftp && usesPrivateKey {
                        Button("Choose Key File…") { chooseKey = true }
                            .accessibilityIdentifier("choose-key")
                        if keyChosen || (existing?.usesPrivateKey == true && keyPEM.isEmpty) {
                            Text(keyChosen ? "Key Selected" : "Using Saved Key")
                                .font(.footnote)
                                .foregroundStyle(WharfColor.mutedForeground)
                        }
                        labeled("Passphrase", hint: "Optional.") { SecureField(text: $passphrase, prompt: Text("Passphrase")) { Text("Passphrase") } }
                        Text("Optional")
                            .font(.footnote)
                            .foregroundStyle(WharfColor.mutedForeground)
                            .accessibilityHidden(true)
                    } else {
                        labeled("Password") {
                            SecureField(text: $password, prompt: Text("Password")) { Text("Password") }.accessibilityIdentifier("connection-password")
                        }
                    }
                }
            }
            Section {
                labeled("Start in Folder", hint: "Optional.") {
                    TextField(text: $startFolder, prompt: Text("Start in Folder")) { Text("Start in Folder") }.textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                Text("Optional")
                    .font(.footnote)
                    .foregroundStyle(WharfColor.mutedForeground)
                    .accessibilityHidden(true)
                if service == .smb {
                    labeled("Port", hint: "Optional.") { TextField(text: $portText, prompt: Text("Port")) { Text("Port") }.keyboardType(.numberPad) }
                    Text("Optional")
                        .font(.footnote)
                        .foregroundStyle(WharfColor.mutedForeground)
                        .accessibilityHidden(true)
                }
            }
            Section {
                Text("Wharf stores saved passwords and keys in this device's Keychain.")
                    .font(.footnote)
                    .foregroundStyle(WharfColor.mutedForeground)
                Button {
                    Task { await test() }
                } label: {
                    HStack {
                        Text(testing ? "Testing…" : "Test Connection")
                        if testing { Spacer(); ProgressView() }
                    }
                }
                .disabled(testing)
                .accessibilityIdentifier("test-connection")
                if let result = testStatus.result { ConnectionTestFeedback(result: result) }
                if !validation.isEmpty {
                    Text(validation)
                        .font(.footnote)
                        .foregroundStyle(WharfColor.error)
                }
            }
        }
        .disabled(testing)
        .navigationTitle(existing == nil ? service.title : "Edit Connection")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(testing)
                    .accessibilityIdentifier("save-connection")
            }
        }
        .alert("Check Connection Details", isPresented: Binding(get: { !validation.isEmpty }, set: { if !$0 { validation = "" } })) {
            Button("OK", role: .cancel) { validation = "" }
        } message: { Text(validation) }
        .onAppear { if original == nil { load() } }
        .onDisappear { testStatus.invalidate() }
        .onChange(of: fields) { _, _ in testStatus.invalidate() }
        .onChange(of: testStatus.result) { _, result in
            if let result { ConnectionTestAnnouncement.post(result.announcement) }
        }
        .modifier(ConnectionDraftGuard(isNew: existing == nil, original: original, current: fields))
        .fileImporter(isPresented: $chooseKey, allowedContentTypes: [.data, .item]) { result in
            guard let url = try? result.get() else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) {
                keyPEM = text
                keyChosen = true
                keyReplaced = true
                usesPrivateKey = true
                // A second import doesn't change the keyReplaced flag.
                testStatus.invalidate()
            }
        }
        .sheet(isPresented: $showTrust) {
            FingerprintSheet(
                address: address.trimmingCharacters(in: .whitespaces),
                fingerprint: offeredFingerprint,
                changed: trustChanged,
                onTrust: {
                    hostKey = offeredHostKey
                    fingerprint = offeredFingerprint
                    showTrust = false
                    Task { await testAfterTrust() }
                },
                onCancel: { showTrust = false }
            )
        }
    }

    /// The caption is visible but not read on its own: it is the field's
    /// label, and the helper line under the field is its hint (spec §4.1).
    private func labeled<Content: View>(_ title: LocalizedStringKey, hint: LocalizedStringKey? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.footnote).foregroundStyle(WharfColor.mutedForeground).accessibilityHidden(true)
            content().modifier(FieldTarget())
                .accessibilityLabel(Text(title)).accessibilityHint(hint.map { Text($0) } ?? Text(verbatim: ""))
        }.padding(.vertical, 3)
    }

    private func load() {
        let loaded = ConnectionFormFields(service: service, existing: existing)
        portText = loaded.portText
        defer { original = loaded }
        guard let existing else { return }
        name = loaded.name
        address = loaded.address
        user = loaded.user
        share = loaded.share
        startFolder = loaded.startFolder
        guest = loaded.guest
        usesPrivateKey = loaded.usesPrivateKey
        hostKey = existing.hostKey
        fingerprint = existing.fingerprint
        keyChosen = existing.usesPrivateKey
    }

    private func validatedPort() -> Int? {
        let trimmed = portText.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return service == .sftp ? 22 : 445 }
        guard let port = Int(trimmed), (1...65535).contains(port) else { return nil }
        return port
    }

    private func validate() -> Bool {
        validation = ""
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            validation = "Enter a name."
            return false
        }
        if address.trimmingCharacters(in: .whitespaces).isEmpty {
            validation = "Enter an address."
            return false
        }
        if validatedPort() == nil {
            validation = "Enter a port from 1 to 65535."
            return false
        }
        if service == .smb && share.trimmingCharacters(in: .whitespaces).isEmpty && !guest {
            validation = "Enter a share."
            return false
        }
        if service == .smb && share.trimmingCharacters(in: .whitespaces).isEmpty {
            validation = "Enter a share."
            return false
        }
        if !guest && user.trimmingCharacters(in: .whitespaces).isEmpty {
            validation = "Enter a user name."
            return false
        }
        if service == .sftp && usesPrivateKey && keyPEM.isEmpty && existing?.usesPrivateKey != true {
            validation = "Choose a key file."
            return false
        }
        return true
    }

    private func draft() -> Connection {
        Connection(
            id: existing?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            service: service,
            address: address.trimmingCharacters(in: .whitespaces),
            port: validatedPort(),
            user: user.trimmingCharacters(in: .whitespaces),
            share: share.trimmingCharacters(in: .whitespaces),
            startFolder: startFolder.trimmingCharacters(in: CharacterSet(charactersIn: "/")),
            guest: guest,
            usesPrivateKey: service == .sftp && usesPrivateKey,
            hostKey: hostKey,
            fingerprint: fingerprint
        )
    }

    private func save() {
        guard validate() else { return }
        let connection = draft()
        let newPassword = password.isEmpty ? nil : password
        let newKey = keyPEM.isEmpty ? nil : keyPEM
        let newPhrase = keyReplaced ? passphrase : (passphrase.isEmpty ? nil : passphrase)
        do {
            try model.upsert(connection, password: newPassword, keyPEM: newKey, passphrase: newPhrase)
            dismiss()
        } catch { validation = "The sign-in details couldn't be saved. Try again." }
    }

    private func test() async {
        guard validate() else { return }
        let attempt = testStatus.begin()
        if service == .sftp {
            let probe = await probe(attempt)
            if probe == .needsTrust || probe == .changed {
                return
            }
            if probe == .failed { return }
        }
        await listTest(attempt)
    }

    private enum ProbeResult { case ready, needsTrust, changed, failed }

    private func probe(_ attempt: UUID) async -> ProbeResult {
        do {
            let response = try await EngineClient.call(EngineRequest(
                op: "probe",
                host: address.trimmingCharacters(in: .whitespaces),
                port: String(validatedPort() ?? 22),
                trustedHostKey: hostKey.isEmpty ? nil : hostKey
            ))
            guard testStatus.attempt == attempt else { return .failed }
            if let key = response.data?.hostKey { hostKey = key }
            if let value = response.data?.fingerprint { fingerprint = value }
            return .ready
        } catch let error as EngineFailure {
            guard testStatus.attempt == attempt else { return .failed }
            offeredFingerprint = error.data?.fingerprint ?? ""
            offeredHostKey = error.data?.hostKey ?? ""
            if error.code == "fingerprint" || error.code == "fingerprint-changed" {
                trustChanged = error.code == "fingerprint-changed"
                showTrust = true
                testStatus.invalidate()
                return error.code == "fingerprint" ? .needsTrust : .changed
            }
            testStatus.fail(attempt, error: error, service: service)
            return .failed
        } catch {
            testStatus.fail(attempt, error: error, service: service)
            return .failed
        }
    }

    private func testAfterTrust() async {
        let attempt = testStatus.begin()
        await listTest(attempt)
    }

    private func listTest(_ attempt: UUID) async {
        let connection = draft()
        let savedPassword = existing.flatMap { KeychainStore.get(account: KeychainStore.passwordAccount($0.id)) } ?? ""
        let savedKey = existing.flatMap { KeychainStore.get(account: KeychainStore.keyAccount($0.id)) } ?? ""
        let savedPhrase = existing.flatMap { KeychainStore.get(account: KeychainStore.passphraseAccount($0.id)) } ?? ""
        let spec: EngineSpec
        if service == .sftp {
            spec = EngineSpec(
                kind: "sftp",
                root: connection.startFolder,
                host: connection.address,
                port: String(connection.port ?? 22),
                user: connection.user,
                pass: connection.usesPrivateKey ? "" : (password.isEmpty ? savedPassword : password),
                keyPEM: connection.usesPrivateKey ? (keyPEM.isEmpty ? savedKey : keyPEM) : "",
                keyPass: connection.usesPrivateKey ? ((keyReplaced || !passphrase.isEmpty) ? passphrase : savedPhrase) : "",
                hostKey: hostKey
            )
        } else {
            spec = EngineSpec(
                kind: "smb",
                root: connection.startFolder,
                host: connection.address,
                port: String(connection.port ?? 445),
                user: connection.guest ? "guest" : connection.user,
                pass: connection.guest ? "" : (password.isEmpty ? savedPassword : password),
                share: connection.share,
                guest: connection.guest
            )
        }
        do {
            _ = try await EngineClient.call(EngineRequest(op: "list", spec: spec, path: ""))
            testStatus.succeed(attempt)
        } catch {
            testStatus.fail(attempt, error: error, service: service)
        }
    }
}

/// Tie feedback to one test, not to a snapshot of the draft. An edit,
/// dismissal or retest retires the previous attempt, including late replies.
struct ConnectionTestStatus {
    struct Result: Equatable {
        // A retest can legitimately produce the same announcement again.
        let attempt: UUID
        let title: String
        let recovery: String?
        var announcement: String { [title, recovery].compactMap { $0 }.joined(separator: "\n") }
    }

    private(set) var attempt: UUID?
    private(set) var result: Result?

    mutating func begin() -> UUID {
        let id = UUID()
        attempt = id
        result = nil
        return id
    }

    mutating func invalidate() {
        attempt = nil
        result = nil
    }

    mutating func succeed(_ id: UUID) {
        guard attempt == id else { return }
        attempt = nil
        result = Result(attempt: id, title: String(localized: "Connection Successful"), recovery: nil)
    }

    mutating func fail(_ id: UUID, error: Error, service: Service) {
        guard attempt == id else { return }
        attempt = nil
        // Use only the curated title and message. `detail` can contain raw
        // engine output; the service label keeps draft values out of speech.
        let issue = FileText.listing(error, name: service.title, isConnection: true)
        result = Result(attempt: id, title: issue.title, recovery: issue.message)
    }
}

struct ConnectionTestFeedback: View {
    let result: ConnectionTestStatus.Result

    var body: some View {
        if let recovery = result.recovery {
            VStack(alignment: .leading, spacing: 4) {
                Text(result.title).font(.subheadline.weight(.semibold))
                Text(recovery).font(.footnote)
            }
            .foregroundStyle(WharfColor.error)
            .accessibilityElement(children: .combine)
        } else {
            Text(result.title).font(.footnote).foregroundStyle(WharfColor.mutedForeground)
        }
    }
}

/// Speaks a Test Connection result when it appears (spec §4.6). Progress
/// ("Testing…") and a cleared result are not announced.
enum ConnectionTestAnnouncement {
    static func shouldAnnounce(_ message: String) -> Bool {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && text != "Testing…"
    }

    static func post(_ message: String) {
        guard shouldAnnounce(message) else { return }
        AccessibilityNotification.Announcement(message).post()
    }
}

struct FingerprintSheet: View {
    var address: String
    var fingerprint: String
    var changed: Bool
    var onTrust: () -> Void
    var onCancel: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        NavigationStack {
            // The warning and fingerprint scroll; the two buttons stay
            // reachable below them at every text size (spec §2).
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(changed
                         ? "The server's identity no longer matches the saved fingerprint. Check with its administrator before continuing."
                         : "Check this fingerprint against the one provided by your server's administrator before connecting to “\(address)”.")
                        .font(.body)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(fingerprint)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .accessibilityLabel("Fingerprint \(fingerprint)")
                }
                .padding(20)
            }
            .scrollBounceBehavior(.basedOnSize)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button(changed ? "Trust New Fingerprint" : "Trust and Connect") { onTrust() }
                        .buttonStyle(.wharfPrimary)
                        .accessibilityIdentifier("trust-connect")
                    Button(role: .cancel) { onCancel() } label: {
                        Text("Cancel").frame(maxWidth: .infinity, minHeight: 44).contentShape(Rectangle())
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 12)
                .background(.bar)
            }
            .navigationTitle(changed ? "Server Fingerprint Changed" : "New Server Fingerprint")
            .navigationBarTitleDisplayMode(.inline)
        }
        // At accessibility sizes the warning alone fills a medium sheet.
        .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
    }
}
