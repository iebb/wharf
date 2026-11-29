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
                    // The native bottom search bar can overlay content at the initial offset.
                    // Keep enough scrollable space to bring the last tile above it.
                    .padding(.bottom, 80)
                }
            }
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
                Text(item.detail).font(.footnote).foregroundStyle(.secondary).lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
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

/// "Choose where your files live." under the title (iOS 26).
private struct AddConnectionSubtitle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content.navigationSubtitle("Choose where your files live.")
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
    @State private var testing = false
    @State private var testMessage = ""
    @State private var testOK = false
    @State private var validation = ""
    @State private var showTrust = false
    @State private var trustChanged = false
    @State private var offeredFingerprint = ""
    @State private var offeredHostKey = ""
    @State private var confirmDiscard = false
    @State private var chooseKey = false
    @State private var dirty = false

    var body: some View {
        Form {
            Section {
                labeled("Name") {
                    TextField("Name", text: $name)
                        .textContentType(.name)
                        .accessibilityIdentifier("connection-name")
                }
                Text("Choose a name for this connection.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section {
                labeled("Address") {
                    TextField("Address", text: $address, prompt: Text(service == .smb ? "nas.local" : "server.example.com"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .accessibilityIdentifier("connection-address")
                }
                if service == .sftp {
                    labeled("Port") { TextField("Port", text: $portText).keyboardType(.numberPad).accessibilityLabel("Port") }
                }
                if service == .smb {
                    labeled("Share") { TextField("Share", text: $share).textInputAutocapitalization(.never).autocorrectionDisabled() }
                    Toggle("Sign In as Guest", isOn: $guest)
                }
                if !guest {
                    labeled("User Name") {
                        TextField("User Name", text: $user).textInputAutocapitalization(.never).autocorrectionDisabled()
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
                            Text(keyChosen ? "Key Selected" : "Key Selected")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        labeled("Passphrase") { SecureField("Passphrase", text: $passphrase).accessibilityLabel("Passphrase") }
                        Text("Optional")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        labeled("Password") {
                            SecureField("Password", text: $password).accessibilityLabel("Password").accessibilityIdentifier("connection-password")
                        }
                    }
                }
            }
            Section {
                labeled("Start in Folder") { TextField("Start in Folder", text: $startFolder).textInputAutocapitalization(.never).autocorrectionDisabled() }
                Text("Optional")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if service == .smb {
                    labeled("Port") { TextField("Port", text: $portText).keyboardType(.numberPad).accessibilityLabel("Port") }
                    Text("Optional")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                Text("Wharf stores saved passwords and keys in this device's Keychain.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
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
                if !testMessage.isEmpty {
                    Text(testMessage)
                        .font(.footnote)
                        .foregroundStyle(testOK ? Color.secondary : Color.red)
                }
                if !validation.isEmpty {
                    Text(validation)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }
        }
        .disabled(testing)
        .navigationTitle(existing == nil ? service.title : "Edit Connection")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if existing != nil {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { requestDismiss() }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { save() }
                    .disabled(testing)
                    .accessibilityIdentifier("save-connection")
            }
        }
        .alert("Check Connection Details", isPresented: Binding(get: { !validation.isEmpty }, set: { if !$0 { validation = "" } })) {
            Button("OK", role: .cancel) { validation = "" }
        } message: { Text(validation) }
        .onAppear(perform: load)
        .onChange(of: name) { _, _ in markDirty() }
        .onChange(of: address) { _, _ in invalidateTest() }
        .onChange(of: password) { _, _ in invalidateTest() }
        .onChange(of: user) { _, _ in invalidateTest() }
        .onChange(of: portText) { _, _ in invalidateTest() }
        .onChange(of: share) { _, _ in invalidateTest() }
        .onChange(of: startFolder) { _, _ in invalidateTest() }
        .onChange(of: guest) { _, _ in invalidateTest() }
        .onChange(of: usesPrivateKey) { _, _ in invalidateTest() }
        .onChange(of: passphrase) { _, _ in invalidateTest() }
        .interactiveDismissDisabled(dirty)
        .confirmationDialog("Discard Changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard Changes", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        }
        .fileImporter(isPresented: $chooseKey, allowedContentTypes: [.data, .item]) { result in
            guard let url = try? result.get() else { return }
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) {
                keyPEM = text
                keyChosen = true
                keyReplaced = true
                usesPrivateKey = true
                dirty = true
                testOK = false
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

    private func labeled<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.footnote).foregroundStyle(.secondary)
            content()
        }.padding(.vertical, 3)
    }

    private func load() {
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
        hostKey = existing.hostKey
        fingerprint = existing.fingerprint
        keyChosen = existing.usesPrivateKey
        dirty = false
    }

    private func markDirty() { dirty = true }

    private func invalidateTest() {
        dirty = true
        testOK = false
        if testMessage == "Connection Successful" { testMessage = "" }
    }

    private func requestDismiss() {
        if dirty { confirmDiscard = true } else { dismiss() }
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
        testing = true
        testMessage = "Testing…"
        testOK = false
        defer { testing = false }
        if service == .sftp {
            let probe = await probe()
            if probe == .needsTrust || probe == .changed {
                return
            }
            if probe == .failed { return }
        }
        await listTest()
    }

    private enum ProbeResult { case ready, needsTrust, changed, failed }

    private func probe() async -> ProbeResult {
        do {
            let response = try await EngineClient.call(EngineRequest(
                op: "probe",
                host: address.trimmingCharacters(in: .whitespaces),
                port: String(validatedPort() ?? 22),
                trustedHostKey: hostKey.isEmpty ? nil : hostKey
            ))
            if let key = response.data?.hostKey { hostKey = key }
            if let value = response.data?.fingerprint { fingerprint = value }
            return .ready
        } catch let error as EngineFailure {
            offeredFingerprint = error.data?.fingerprint ?? ""
            offeredHostKey = error.data?.hostKey ?? ""
            if error.code == "fingerprint" || error.code == "fingerprint-changed" {
                trustChanged = error.code == "fingerprint-changed"
                showTrust = true
                testMessage = ""
                return error.code == "fingerprint" ? .needsTrust : .changed
            }
            testMessage = FileText.listing(error, name: name, isConnection: true).title
            return .failed
        } catch {
            testMessage = "Couldn't Load Files"
            return .failed
        }
    }

    private func testAfterTrust() async {
        testing = true
        testMessage = "Testing…"
        defer { testing = false }
        await listTest()
    }

    private func listTest() async {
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
            testOK = true
            testMessage = "Connection Successful"
        } catch {
            testOK = false
            testMessage = FileText.listing(error, name: connection.name, isConnection: true).title
        }
    }
}

struct FingerprintSheet: View {
    var address: String
    var fingerprint: String
    var changed: Bool
    var onTrust: () -> Void
    var onCancel: () -> Void

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text(changed
                     ? "The server's identity no longer matches the saved fingerprint. Check with its administrator before continuing."
                     : "Check this fingerprint against the one provided by your server's administrator before connecting to “\(address)”.")
                    .font(.body)
                Text(fingerprint)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground))
                    .accessibilityLabel("Fingerprint \(fingerprint)")
                Spacer()
                Button(changed ? "Trust New Fingerprint" : "Trust and Connect") { onTrust() }
                    .buttonStyle(.borderedProminent)
                    .tint(WharfColor.primaryAction)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .accessibilityIdentifier("trust-connect")
                Button("Cancel", role: .cancel) { onCancel() }
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .padding(20)
            .navigationTitle(changed ? "Server Fingerprint Changed" : "New Server Fingerprint")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }
}
