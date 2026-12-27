import SwiftUI

struct StorageConnectionForm: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let service: Service
    let existing: Connection?

    @State private var newID = UUID()
    @State private var name = ""
    @State private var address = ""
    @State private var port = "21"
    @State private var user = ""
    @State private var password = ""
    @State private var accessKey = ""
    @State private var region = ""
    @State private var bucket = ""
    @State private var folder = ""
    @State private var original: [String]?
    @State private var testStatus = ConnectionTestStatus()
    @State private var validation = ""

    private var values: [String] { [name, address, port, user, password, accessKey, region, bucket, folder] }
    private var testing: Bool { testStatus.attempt != nil }
    private var id: UUID { existing?.id ?? newID }
    private var endpoint: String {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.contains("://") ? value : "https://" + value
    }
    private var savedPassword: String { existing.flatMap { KeychainStore.get(account: KeychainStore.passwordAccount($0.id)) } ?? "" }
    private var savedAccessKey: String { existing.flatMap { KeychainStore.get(account: KeychainStore.accessKeyAccount($0.id)) } ?? "" }

    var body: some View {
        Form {
            Section {
                field("Name", hint: "Choose a name for this connection.") {
                    TextField(text: $name, prompt: Text("Home Server")) { Text("Name") }.accessibilityIdentifier("connection-name")
                }
                Text("Choose a name for this connection.").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                    .accessibilityHidden(true)
            }
            Section {
                if service != .s3 {
                    field(addressTitle) {
                        TextField(text: $address, prompt: Text(verbatim: service == .ftp ? "server.example.com" : "https://server.example.com")) { Text(addressTitle) }
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL)
                            .accessibilityIdentifier("connection-address")
                    }
                }
                if service == .ftp {
                    field("Port") { TextField(text: $port, prompt: Text(verbatim: "21")) { Text("Port") }.keyboardType(.numberPad) }
                    Text("FTP sends your sign-in details and files without encryption.").font(.footnote).foregroundStyle(.primary)
                } else if service != .s3 && endpoint.lowercased().hasPrefix("http://") {
                    Text("This connection sends your sign-in details and files without encryption.").font(.footnote).foregroundStyle(.primary)
                }
                if service.isS3 {
                    field("Access Key ID") {
                        SecureField(text: $accessKey, prompt: existing == nil ? Text("Access Key ID") : Text("Saved — enter to replace")) { Text("Access Key ID") }
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                    }
                    field("Secret Access Key") {
                        SecureField(text: $password, prompt: existing == nil ? Text("Secret Access Key") : Text("Saved — enter to replace")) { Text("Secret Access Key") }
                            .accessibilityIdentifier("connection-password")
                    }
                    field("Region", hint: "Use the region specified by your storage provider.") {
                        TextField(text: $region, prompt: Text("Region")) { Text("Region") }
                            .textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("connection-region")
                    }
                    Text("Use the region specified by your storage provider.").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                        .accessibilityHidden(true)
                    field("Bucket") {
                        TextField(text: $bucket, prompt: Text("Bucket")) { Text("Bucket") }.textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("connection-bucket")
                    }
                } else {
                    field("User Name") {
                        TextField(text: $user, prompt: Text("User Name")) { Text("User Name") }.textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("connection-user")
                    }
                    field("Password") {
                        SecureField(text: $password, prompt: existing == nil ? Text("Password") : Text("Saved — enter to replace")) { Text("Password") }
                            .accessibilityIdentifier("connection-password")
                    }
                }
            }
            Section {
                field("Start in Folder", hint: "Optional.") {
                    TextField(text: $folder, prompt: Text("Optional")) { Text("Start in Folder") }.textInputAutocapitalization(.never).autocorrectionDisabled()
                }
            }
            Section {
                Text("Wharf stores saved passwords and keys in this device's Keychain.").font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                Button { Task { await test() } } label: {
                    HStack { Text(testing ? "Testing…" : "Test Connection"); if testing { Spacer(); ProgressView() } }
                }.accessibilityIdentifier("test-connection")
                if let result = testStatus.result { ConnectionTestFeedback(result: result) }
                if !validation.isEmpty { Text(validation).font(.footnote).foregroundStyle(WharfColor.error) }
            }
        }
        .disabled(testing)
        .navigationTitle(existing == nil ? service.title : "Edit Connection")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(testing).accessibilityIdentifier("save-connection") }
        }
        .alert("Check Connection Details", isPresented: Binding(get: { !validation.isEmpty }, set: { if !$0 { validation = "" } })) {
            Button("OK", role: .cancel) { validation = "" }
        } message: { Text(validation) }
        .onAppear { if original == nil { load() } }
        .onDisappear { testStatus.invalidate() }
        .onChange(of: values) { _, _ in testStatus.invalidate(); validation = "" }
        .onChange(of: testStatus.result) { _, result in
            if let result { ConnectionTestAnnouncement.post(result.announcement) }
        }
        .modifier(ConnectionDraftGuard(isNew: existing == nil, original: original, current: values))
    }

    private var addressTitle: LocalizedStringKey { service == .webdav ? "Server URL" : (service == .ftp ? "Address" : "Endpoint") }

    /// The caption is visible but not read on its own: it is the field's
    /// label, and the helper line under the field is its hint (spec §4.1).
    private func field<Content: View>(_ title: LocalizedStringKey, hint: LocalizedStringKey? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.footnote).foregroundStyle(WharfColor.mutedForeground).accessibilityHidden(true)
            content().modifier(FieldTarget())
                .accessibilityLabel(Text(title)).accessibilityHint(hint.map { Text($0) } ?? Text(verbatim: ""))
        }.padding(.vertical, 3)
    }

    private func load() {
        if let existing {
            name = existing.name; address = existing.address; port = String(existing.port ?? 21)
            user = existing.user; region = existing.region ?? ""; bucket = existing.bucket ?? ""; folder = existing.startFolder
        }
        original = values
    }

    private func validate() -> Bool {
        validation = ""
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { validation = "Enter a name." }
        else if service != .s3 && address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { validation = "Enter an address." }
        else if service == .ftp {
            if Int(port).map({ (1...65535).contains($0) }) != true { validation = "Enter a port from 1 to 65535." }
            else if address.contains("://") || address.contains("/") || address.contains("@") { validation = "Enter the server address without a URL or folder path." }
        } else if service != .s3 {
            if let url = URL(string: endpoint), let scheme = url.scheme?.lowercased(), ["https", "http"].contains(scheme), url.host?.isEmpty == false, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil { }
            else { validation = "Enter a server URL. Put sign-in details in the separate fields." }
        }
        if validation.isEmpty {
            if service.isS3 {
                if region.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { validation = "Enter a region." }
                else if bucket.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || bucket.contains("/") { validation = "Enter a bucket name." }
                else if accessKey.isEmpty && savedAccessKey.isEmpty { validation = "Enter an access key ID." }
                else if password.isEmpty && savedPassword.isEmpty { validation = "Enter a secret access key." }
            } else if user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { validation = "Enter a user name." }
        }
        return validation.isEmpty
    }

    private func draft() -> Connection {
        Connection(id: id, name: name.trimmingCharacters(in: .whitespacesAndNewlines), service: service,
                   address: service == .s3 ? "" : (service == .ftp ? address.trimmingCharacters(in: .whitespacesAndNewlines) : endpoint),
                   port: service == .ftp ? Int(port) : nil, user: service.isS3 ? "" : user, share: "",
                   startFolder: folder.trimmingCharacters(in: CharacterSet(charactersIn: "/")), guest: false,
                   usesPrivateKey: false, hostKey: "", fingerprint: "", bucket: service.isS3 ? bucket : nil, region: service.isS3 ? region : nil)
    }

    private func specification(_ connection: Connection) -> EngineSpec {
        var spec = EngineSpec(kind: service.isS3 ? "s3" : service.rawValue, root: connection.startFolder,
                              host: connection.address, port: String(connection.port ?? 21), user: connection.user,
                              pass: password.isEmpty ? savedPassword : password)
        if service == .webdav { spec.url = connection.address }
        if service.isS3 {
            spec.root = (connection.bucket ?? "") + (connection.startFolder.isEmpty ? "" : "/" + connection.startFolder)
            spec.region = connection.region ?? ""; spec.provider = service == .s3 ? "AWS" : "Other"
            spec.endpoint = service == .s3Compatible ? connection.address : ""
            spec.accessKey = accessKey.isEmpty ? savedAccessKey : accessKey
            spec.secretKey = password.isEmpty ? savedPassword : password
            spec.pass = ""
        }
        return spec
    }

    private func test() async {
        guard validate() else { return }
        let connection = draft()
        let attempt = testStatus.begin()
        do {
            _ = try await EngineClient.call(EngineRequest(op: "list", spec: specification(connection), path: ""))
            testStatus.succeed(attempt)
        } catch {
            testStatus.fail(attempt, error: error, service: service)
        }
    }

    private func save() {
        guard validate() else { return }
        do {
            try model.upsert(draft(), password: password.isEmpty ? nil : password, keyPEM: nil, passphrase: nil,
                             accessKey: service.isS3 && !accessKey.isEmpty ? accessKey : nil)
            dismiss()
        } catch { validation = "The sign-in details couldn't be saved. Try again." }
    }
}
