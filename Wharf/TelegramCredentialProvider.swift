import Foundation
import Security
import WharfTelegram

/// The app's Telegram identity is separate from each user's MTProto session.
/// No identity or session value is stored in preferences or logged.
///
/// Every build uses the identity embedded by
/// `Engine/generate-telegram-identity.sh` when it has one. DEBUG builds let an
/// identity provisioned into the Keychain override it, for testing.
enum TelegramCredentialProvider {
    private static let idAccount = "telegram.application.id"
    private static let hashAccount = "telegram.application.hash"

    static func credentials() throws -> TelegramAPICredentials {
        #if DEBUG
        if let provisioned = validated(id: KeychainStore.get(account: idAccount),
                                       hash: KeychainStore.get(account: hashAccount)) {
            return provisioned
        }
        #endif
        guard let embedded = embeddedCredentials() else {
            throw TelegramError.notConfigured
        }
        return embedded
    }

    static func embeddedCredentials() -> TelegramAPICredentials? {
        let identity = TelegramAppIdentity.unsealed()
        return validated(id: identity?.id, hash: identity?.hash)
    }

    private static func validated(id rawID: String?, hash apiHash: String?) -> TelegramAPICredentials? {
        guard let rawID, let apiID = Int32(rawID), apiID > 0,
              let apiHash, validHash(apiHash) else { return nil }
        return TelegramAPICredentials(apiID: apiID, apiHash: apiHash)
    }

    private static func validHash(_ value: String) -> Bool {
        value.count == 32 && value.utf8.allSatisfy { byte in
            (48...57).contains(byte) || (65...70).contains(byte) || (97...102).contains(byte)
        }
    }

    #if DEBUG
    /// For Simulator verification; the operator uses `simulator fill` so the
    /// values go directly from the password book to secure fields and Keychain.
    static func provisionForDevelopment(apiID: String, apiHash: String) throws {
        let id = apiID.trimmingCharacters(in: .whitespacesAndNewlines)
        let hash = apiHash.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedID = Int32(id), parsedID > 0, validHash(hash) else {
            throw TelegramError.invalidCredentials
        }
        try KeychainStore.set(id, account: idAccount)
        do {
            try KeychainStore.set(hash, account: hashAccount)
        } catch {
            KeychainStore.delete(account: idAccount)
            throw error
        }
    }
    #endif
}

#if DEBUG
import SwiftUI

struct TelegramDevelopmentSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var apiID = ""
    @State private var apiHash = ""
    @State private var failed = false
    var onConfigured: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Application ID", text: $apiID)
                        .keyboardType(.numberPad)
                        .textContentType(.none)
                        .accessibilityIdentifier("telegram.development.id")
                    SecureField("Application Hash", text: $apiHash)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.none)
                        .accessibilityIdentifier("telegram.development.hash")
                } header: {
                    Text("Telegram Development Setup")
                } footer: {
                    Text("Enter the app identity from the team's password book. It stays in this device's Keychain.")
                }
                Button("Save") {
                    do {
                        try TelegramCredentialProvider.provisionForDevelopment(apiID: apiID, apiHash: apiHash)
                        apiID = ""
                        apiHash = ""
                        dismiss()
                        onConfigured()
                    } catch {
                        failed = true
                    }
                }
                .disabled(apiID.isEmpty || apiHash.isEmpty)
            }
            .navigationTitle("Development Setup")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        apiID = ""
                        apiHash = ""
                        dismiss()
                    }
                }
            }
            .alert("Couldn't Save App Identity", isPresented: $failed) {
                Button("OK", role: .cancel) { }
            } message: {
                Text("Check the application ID and hash, then try again.")
            }
        }
    }
}
#endif
