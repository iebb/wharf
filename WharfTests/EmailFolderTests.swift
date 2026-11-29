import Foundation
import Testing
@testable import Wharf

struct EmailFolderTests {
    @Test func mailboxRouteDoesNotInterpretMailboxAsPathOrVirtualFolder() {
        for mailbox in ["Projects/2026", "By Sender", "été/添付", "emoji/🪼"] {
            let path = EmailMailboxRoute.path(for: mailbox)
            #expect(!path.contains("/"))
            #expect(EmailMailboxRoute.mailbox(for: path) == mailbox)
        }
        #expect(EmailMailboxRoute.mailbox(for: "By Sender") == nil)
        #expect(EmailMailboxRoute.mailbox(for: "email-mailbox:") == nil)
        #expect(EmailMailboxRoute.path(for: "é") != EmailMailboxRoute.path(for: "e\u{301}"))
    }

    @Test func groupingFoldsDomainButPreservesLocalPartAndUnknownSender() {
        #expect(EmailSenderKey("  Dispatch@EXAMPLE.invalid\n") == EmailSenderKey("Dispatch@example.invalid"))
        #expect(EmailSenderKey("Dispatch@example.invalid") != EmailSenderKey("dispatch@example.invalid"))
        #expect(EmailSenderKey("").address == nil)
        #expect(EmailSenderKey("not-an-address").address == nil)
    }

    @Test func duplicateNamesAndDatesKeepOpaquePartIdentityInBothProjections() {
        let latest = Date(timeIntervalSince1970: 20)
        let older = Date(timeIntervalSince1970: 10)
        let files = [
            part("opaque-b", sender: "owner@EXAMPLE.invalid", date: latest),
            part("opaque-c", sender: "other@example.invalid", date: older),
            part("opaque-d", sender: "", date: nil),
            part("opaque-a", sender: "owner@example.invalid", date: latest),
        ]
        let snapshot = EmailMailboxSnapshot(files)
        #expect(snapshot.files.map(\.id) == ["opaque-a", "opaque-b", "opaque-c", "opaque-d"])
        #expect(snapshot.files.map(\.sent) == [latest, latest, older, nil])
        #expect(snapshot.files.allSatisfy { $0.name == "Sailing Plan.pdf" })
        #expect(snapshot.senders.count == 3)
        #expect(snapshot.filesBySender[EmailSenderKey("owner@example.invalid")] == [files[3], files[0]])
        #expect(snapshot.filesBySender[EmailSenderKey("")] == [files[2]])
    }

    private func part(_ id: String, sender: String, date: Date?) -> EmailAttachment {
        EmailAttachment(id: id, name: "Sailing Plan.pdf", sender: sender, sent: date, mimeType: "application/pdf")
    }
}
