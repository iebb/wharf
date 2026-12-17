import Foundation
import Testing
@testable import Wharf

/// Ato 5506: the SMB/SFTP form asks "Discard Changes?" only after someone
/// edits it, never because loading a saved connection filled in its fields.
struct ConnectionFormFieldsTests {
    private func saved(_ service: Service, port: Int? = nil, usesPrivateKey: Bool = false) -> Connection {
        Connection(id: UUID(), name: "Home NAS", service: service, address: "nas.local", port: port, user: "mika",
                   share: service == .smb ? "media" : "", startFolder: "Photos", guest: false, usesPrivateKey: usesPrivateKey,
                   hostKey: "", fingerprint: "", bucket: nil, region: nil)
    }

    @Test func loadedSMBWithoutPortIsNotChanged() {
        let connection = saved(.smb)
        let original = ConnectionFormFields(service: .smb, existing: connection)
        #expect(original.portText == "445")
        #expect(original.name == "Home NAS")
        #expect(original.share == "media")
        // The form fills its fields with exactly these values, so it is unchanged.
        let shown = ConnectionFormFields(name: "Home NAS", address: "nas.local", portText: "445", user: "mika",
                                         share: "media", startFolder: "Photos")
        #expect(shown == original)
    }

    @Test func loadedSFTPKeepsItsPort() {
        let original = ConnectionFormFields(service: .sftp, existing: saved(.sftp, port: 2222, usesPrivateKey: true))
        #expect(original.portText == "2222")
        #expect(original.usesPrivateKey)
        #expect(original.password.isEmpty && original.passphrase.isEmpty && !original.keyReplaced)
    }

    @Test func editingNameIsChangedAndEditingBackIsNot() {
        let original = ConnectionFormFields(service: .smb, existing: saved(.smb))
        var fields = original
        fields.name = "Home NAS 2"
        #expect(fields != original)
        fields.name = "Home NAS"
        #expect(fields == original)
    }

    @Test func typingPasswordOrPassphraseOrReplacingKeyIsChanged() {
        let original = ConnectionFormFields(service: .sftp, existing: saved(.sftp, usesPrivateKey: true))
        var password = original
        password.password = "secret"
        #expect(password != original)
        var passphrase = original
        passphrase.passphrase = "phrase"
        #expect(passphrase != original)
        var key = original
        key.keyReplaced = true
        #expect(key != original)
    }

    @Test func untouchedNewConnectionIsNotChanged() {
        for service in [Service.smb, .sftp] {
            let original = ConnectionFormFields(service: service, existing: nil)
            #expect(original == ConnectionFormFields(service: service, existing: nil))
            #expect(original.portText == (service == .sftp ? "22" : "445"))
            #expect(original.name.isEmpty && original.address.isEmpty && original.user.isEmpty)
            var edited = original
            edited.address = "server.example.com"
            #expect(edited != original)
        }
    }
}
