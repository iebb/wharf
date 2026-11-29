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

    @Test func genericBridgeDoesNotExposeFixtureEntryPoints() async {
        let requests = [
            EngineRequest(op: "emailMailboxes"),
            EngineRequest(op: "list", spec: EngineSpec(kind: "imap")),
            EngineRequest(op: "transfer", src: EngineSpec(kind: "imap")),
            EngineRequest(op: "transfer", dst: EngineSpec(kind: "imap")),
            EngineRequest(op: "cacheStart"),
            EngineRequest(op: "cacheHTTPSFixtureStart"),
        ]
        for request in requests {
            do {
                _ = try await EngineClient.callGo(request)
                Issue.record("Generic dispatch unexpectedly accepted \(request.op)")
            } catch let failure as EngineFailure {
                #expect(failure.code == "denied")
            } catch {
                Issue.record("Expected a typed denial for \(request.op)")
            }
        }
    }

    @Test func focusedFixtureLaunchGatesRemainIndependent() async {
        // Only the exact integration harness supplies this expectation.
        guard let lane = ProcessInfo.processInfo.environment["WHARF_4191_LANE"] else { return }
        let bothPilotGates = lane == "http" || lane == "https"
        #expect(EmailEngine.enabled == bothPilotGates)
        #expect(OfflinePlaybackPilot.enabled == bothPilotGates)
        #if DEBUG && targetEnvironment(simulator) && WHARF_OFFLINE_HTTPS_QA
        #expect((OfflinePlaybackHTTPSFixture.catalog != nil) == (lane == "https"))
        #else
        #expect(lane != "https")
        #endif
        if !bothPilotGates {
            let mail = EngineRequest(op: "emailMailboxes")
            do {
                _ = try await EngineClient.callEmailGo(mail)
                Issue.record("Inactive Email gate accepted a request")
            } catch let failure as EngineFailure {
                #expect(failure.code == "denied")
            } catch {
                Issue.record("Inactive Email gate did not return a typed denial")
            }
        } else {
            do {
                _ = try await EmailEngine.testConnection(host: "localhost", port: 993, user: "sample", password: "unused")
                Issue.record("Email gate accepted a host other than literal loopback")
            } catch let failure as EngineFailure {
                #expect(failure.code == "email_unavailable")
            } catch {
                Issue.record("Expected the Email host guard to return a typed denial")
            }
        }
    }

    @Test @MainActor func savedEmailRowAndStaleRouteFollowOptInWithoutChangingDisk() throws {
        // This exact-source Builder starts fresh app processes with the gate
        // off and on. Seed the same saved metadata in each owned sandbox.
        guard let lane = ProcessInfo.processInfo.environment["WHARF_4191_LANE"] else { return }
        let optedIn = lane == "http" || lane == "https"
        let support = try #require(FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first)
            .appendingPathComponent("Wharf", isDirectory: true)
        let url = support.appendingPathComponent("connections.json")
        let original = try? Data(contentsOf: url)
        defer {
            if let original { try? original.write(to: url, options: .atomic) }
            else { try? FileManager.default.removeItem(at: url) }
        }
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let id = try #require(UUID(uuidString: "11111111-4111-4111-8111-111111111111"))
        let saved = Connection(id: id, name: "Saved Fixture Mail", service: .email,
                               address: "127.0.0.1", port: 993, user: "sample", share: "", startFolder: "",
                               guest: false, usesPrivateKey: false, hostKey: "", fingerprint: id.uuidString)
        let record = try JSONEncoder().encode([saved])
        try record.write(to: url, options: .atomic)
        let model = AppModel()
        let location = LocationRef.connection(saved.id)
        #expect(model.connections == [saved])
        #expect(model.isEmail(location)) // A stale ID cannot fall through to ordinary routing.
        #expect(model.visibleConnections.contains(saved) == optedIn)
        #expect((model.emailConnection(for: location) == saved) == optedIn)
        #expect(EmailEngine.permits(saved.service) == optedIn) // Catalogue/editor entry policy.
        #expect((model.title(for: location) == saved.name) == optedIn)
        if optedIn {
            #expect(try model.spec(for: location, directory: "").kind == "email")
        } else {
            do {
                _ = try model.spec(for: location, directory: "")
                Issue.record("Inactive Email route unexpectedly yielded an engine spec")
            } catch let failure as EngineFailure {
                #expect(failure.code == "email_unavailable")
            }
        }
        #expect(try Data(contentsOf: url) == record)
        EmailEngine.forget(saved.id) // Only in-memory registration, not the private Keychain.
    }

    private func part(_ id: String, sender: String, date: Date?) -> EmailAttachment {
        EmailAttachment(id: id, name: "Sailing Plan.pdf", sender: sender, sent: date, mimeType: "application/pdf")
    }
}
