import Darwin
import SwiftUI

struct EmailConnectionView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    private let existing: Connection?
    @State private var form: Fields
    @State private var attempt: UUID?
    @State private var task: Task<Void, Never>?
    @State private var verified = false
    @State private var issue: Issue?
    @State private var confirmDiscard = false
    @State private var hasSavedPassword = false

    init(existing: Connection?) {
        self.existing = existing
        _form = State(initialValue: Fields(existing))
    }

    var body: some View {
        Form {
            Section {
                labeled("Name") {
                    TextField("Name", text: field(\.name))
                        .textContentType(.name)
                        .accessibilityIdentifier("connection-name")
                }
            } footer: {
                Text("Choose a name for this connection.")
                    .foregroundStyle(WharfColor.mutedForeground)
            }
            Section {
                labeled("IMAP Server") {
                    TextField("IMAP Server", text: field(\.host), prompt: Text("127.0.0.1"))
                        .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                        .accessibilityIdentifier("connection-address")
                }
                labeled("Port") {
                    TextField("Port", text: field(\.port), prompt: Text("993"))
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("connection-port")
                }
            }
            Section {
                labeled("User Name") {
                    TextField("User Name", text: field(\.user))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("connection-user")
                }
            } footer: {
                Text("Enter the user name your mail provider gave you.")
                    .foregroundStyle(WharfColor.mutedForeground)
            }
            Section {
                labeled("App Password") {
                    SecureField("App Password", text: field(\.password))
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("connection-password")
                }
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Use the app password from your mail provider.")
                    if hasSavedPassword && canReusePassword(for: form.settings) {
                        Text("Leave blank to keep your saved app password.")
                    }
                }
                .foregroundStyle(WharfColor.mutedForeground)
            }
            Section {
                Button { submit(save: false) } label: {
                    HStack {
                        Text(attempt != nil ? "Testing…" : issue?.canRetry == true ? "Try Again" : "Test Connection")
                        if attempt != nil { Spacer(); ProgressView() }
                    }
                }
                .tint(WharfColor.accent)
                .disabled(attempt != nil || missingRequiredInput)
                .accessibilityIdentifier("test-connection")
                if attempt != nil {
                    Button("Cancel Test", action: cancelAttempt)
                        .tint(WharfColor.accent)
                } else if verified {
                    Label("Connection Successful", systemImage: "checkmark.circle")
                        .font(.footnote)
                        .foregroundStyle(WharfColor.success)
                }
                if let issue {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(issue.title).font(.subheadline.weight(.semibold))
                        Text(issue.detail).font(.footnote)
                    }
                    .foregroundStyle(WharfColor.error)
                    .accessibilityElement(children: .combine)
                }
            }
        }
        .navigationTitle(existing == nil ? "Email Attachments" : "Edit Connection")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if existing != nil {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        cancelAttempt()
                        if dirty { confirmDiscard = true } else { dismiss() }
                    }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { submit(save: true) }
                    .tint(WharfColor.accent)
                    .disabled(attempt != nil || missingRequiredInput)
                    .accessibilityIdentifier("save-connection")
            }
        }
        .interactiveDismissDisabled(dirty)
        .confirmationDialog("Discard Changes?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard Changes", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        }
        .onAppear {
            hasSavedPassword = existing.flatMap { EmailCredentials.password(for: $0.id) } != nil
        }
        .onDisappear(perform: cancelAttempt)
        .onChange(of: verified) { _, ok in if ok { ConnectionTestAnnouncement.post(String(localized: "Connection Successful")) } }
        .onChange(of: issue?.announcement) { _, text in if let text { ConnectionTestAnnouncement.post(text) } }
    }

    private var dirty: Bool { form != Fields(existing) }

    private var missingRequiredInput: Bool {
        let settings = form.settings
        if settings.cleanHost.isEmpty || settings.cleanUser.isEmpty { return true }
        if settings.password.isEmpty && hasSavedPassword && canReusePassword(for: settings) { return false }
        // Name is optional and a blank port defaults to 993. Leave nonempty malformed input to submit().
        return settings.password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func labeled<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.footnote).foregroundStyle(WharfColor.mutedForeground).accessibilityHidden(true)
            content().accessibilityLabel(Text(title))
        }
        .padding(.vertical, 3)
    }

    private func field(_ keyPath: WritableKeyPath<Fields, String>) -> Binding<String> {
        Binding(get: { form[keyPath: keyPath] }, set: { value in
            guard form[keyPath: keyPath] != value else { return }
            let previous = form.settings
            form[keyPath: keyPath] = value
            if form.settings != previous {
                cancelAttempt()
                verified = false
                issue = nil
            }
        })
    }

    private func cancelAttempt() {
        attempt = nil
        task?.cancel()
        task = nil
    }

    private func canReusePassword(for fields: Settings) -> Bool {
        guard let existing else { return false }
        // Do not send a stored password to a different endpoint or account.
        return fields.cleanHost == existing.address && fields.portNumber == (existing.port ?? 993)
            && fields.cleanUser == existing.user
    }

    private func submit(save: Bool) {
        guard attempt == nil else { return }
        issue = nil
        let snapshot = form.settings
        let host = snapshot.cleanHost
        guard Settings.isHost(host) else {
            issue = .validation("Enter the IMAP server host name or IP address, without a URL or port.")
            return
        }
        guard host == "127.0.0.1" else {
            issue = .validation("Only the sample mailbox is available in this preview.")
            return
        }
        guard let port = snapshot.portNumber else {
            issue = .validation("Enter a port from 1 to 65535.")
            return
        }
        let user = snapshot.cleanUser
        guard !user.isEmpty, user.rangeOfCharacter(from: .controlCharacters) == nil else {
            issue = .validation("Enter a user name.")
            return
        }
        let stored = canReusePassword(for: snapshot) ? existing.flatMap { EmailCredentials.password(for: $0.id) } : nil
        let password = snapshot.password.isEmpty ? (stored ?? "") : snapshot.password
        guard !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              password.rangeOfCharacter(from: .controlCharacters) == nil else {
            issue = .validation("Enter an app password.")
            return
        }
        if save && verified {
            persist(host: host, port: port, user: user, newPassword: snapshot.password.isEmpty ? nil : password)
            return
        }
        verified = false
        let token = UUID()
        attempt = token
        task = Task { @MainActor in
            do {
                try Task.checkCancellation()
                try await EmailEngine.testConnection(host: host, port: port, user: user, password: password)
                guard attempt == token, form.settings == snapshot, !Task.isCancelled else { return }
                attempt = nil
                task = nil
                verified = true
                if save { persist(host: host, port: port, user: user, newPassword: snapshot.password.isEmpty ? nil : password) }
            } catch {
                guard attempt == token, form.settings == snapshot, !Task.isCancelled else { return }
                attempt = nil
                task = nil
                if !(error is CancellationError) {
                    issue = .engine((error as? EngineFailure)?.code)
                }
            }
        }
    }

    private func persist(host: String, port: Int, user: String, newPassword: String?) {
        let name = form.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let connection = Connection(id: existing?.id ?? UUID(), name: name.isEmpty ? Service.email.title : name,
                                    service: .email, address: host, port: port, user: user, share: "", startFolder: "",
                                    guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")
        do {
            try model.upsert(connection, password: newPassword, keyPEM: nil, passphrase: nil)
            dismiss()
        } catch {
            issue = .save
        }
    }
}

private extension EmailConnectionView {
    struct Fields: Equatable {
        var name: String
        var host: String
        var port: String
        var user: String
        var password = ""

        init(_ existing: Connection?) {
            name = existing?.name ?? ""
            host = existing?.address ?? ""
            port = String(existing?.port ?? 993)
            user = existing?.user ?? ""
        }

        var settings: Settings { Settings(host: host, port: port, user: user, password: password) }
    }

    struct Settings: Equatable {
        let host: String
        let port: String
        let user: String
        let password: String

        var cleanHost: String { host.trimmingCharacters(in: .whitespaces).lowercased() }
        var cleanUser: String { user.trimmingCharacters(in: .whitespacesAndNewlines) }

        var portNumber: Int? {
            let text = port.trimmingCharacters(in: .whitespaces)
            if text.isEmpty { return 993 }
            guard text.utf8.allSatisfy({ (48...57).contains($0) }),
                  let number = Int(text), (1...65535).contains(number) else { return nil }
            return number
        }

        static func isHost(_ host: String) -> Bool {
            guard !host.isEmpty, !host.utf8.contains(0) else { return false }
            if host.contains(":") {
                var address = in6_addr()
                return host.withCString { inet_pton(AF_INET6, $0, &address) } == 1
            }
            // DNS labels (including punycode), a single local host name, or IPv4.
            let dns = host.hasSuffix(".") ? host.dropLast() : host[...]
            guard !dns.isEmpty, dns.utf8.count <= 253 else { return false }
            return dns.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
                !label.isEmpty && label.utf8.count <= 63 && label.first != "-" && label.last != "-"
                    && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
            }
        }
    }

    struct Issue {
        var title: LocalizedStringResource
        var detail: LocalizedStringResource
        var canRetry = false

        /// The title and detail, as VoiceOver announces a failed test.
        var announcement: String { String(localized: title) + "\n" + String(localized: detail) }

        static func validation(_ detail: LocalizedStringResource) -> Self {
            Self(title: "Check Connection Details", detail: detail)
        }

        static var save: Self {
            Self(title: "Couldn’t Save Connection", detail: "The sign-in details couldn’t be saved. Try again.")
        }

        static func engine(_ code: String?) -> Self {
            switch code {
            case "email_auth": Self(title: "Can’t Sign In", detail: "Check your user name and app password.")
            case "email_tls": Self(title: "Can’t Verify Mail Server", detail: "Check the server address or ask your mail provider for help.")
            case "email_offline": Self(title: "You’re Offline", detail: "Connect to a network, then try again.", canRetry: true)
            case "email_timeout": Self(title: "Connection Timed Out", detail: "The mail server didn’t respond. Check the server address and port, then try again.", canRetry: true)
            default: Self(title: "Couldn’t Connect", detail: "Check your connection settings, then try again.", canRetry: true)
            }
        }
    }
}
