import Foundation
import Testing
@testable import Wharf

@MainActor
struct ConnectionDraftGuardTests {
    @Test func newServerUsesNativeBackUntilEditedAndAgainAfterReverting() {
        for service in [Service.smb, .sftp] {
            let initial = ConnectionFormFields(service: service, existing: nil)
            var draft = initial
            let clean = ConnectionDraftGuard(isNew: true, original: initial, current: draft)
            #expect(!clean.dirty && !clean.guardsBack)

            draft.address = "fixture.invalid"
            let edited = ConnectionDraftGuard(isNew: true, original: initial, current: draft)
            #expect(edited.dirty && edited.guardsBack)

            draft.address = ""
            let reverted = ConnectionDraftGuard(isNew: true, original: initial, current: draft)
            #expect(!reverted.dirty && !reverted.guardsBack)
        }
    }

    @Test func storageProtectsOnlyDirtyDraftsAndEditKeepsCancelInsteadOfBack() {
        let initial = ["", "", "21"]
        let draft = ["Fixture", "", "21"]
        let loading = ConnectionDraftGuard(isNew: true, original: nil, current: initial)
        let clean = ConnectionDraftGuard(isNew: true, original: initial, current: initial)
        let added = ConnectionDraftGuard(isNew: true, original: initial, current: draft)
        let edit = ConnectionDraftGuard(isNew: false, original: initial, current: draft)
        #expect(!loading.dirty && !clean.dirty)
        #expect(added.dirty && added.guardsBack)
        #expect(edit.dirty && !edit.guardsBack)
    }
}

struct ConnectionTestStatusTests {
    @Test func editClearsTimeoutAndSubsequentSuccess() {
        var status = ConnectionTestStatus()
        let first = status.begin()
        status.fail(first, error: EngineFailure(code: "timeout", message: "", data: nil), service: .smb)
        #expect(status.result?.title == "Connection Timed Out")
        status.invalidate()
        #expect(status.result == nil && status.attempt == nil)

        let retry = status.begin()
        status.succeed(retry)
        #expect(status.result?.announcement == String(localized: "Connection Successful"))
        status.invalidate()
        #expect(status.result == nil && status.attempt == nil)
    }

    @Test func lateRepliesCannotFinishARetryOrOverwriteItsResult() {
        var status = ConnectionTestStatus()
        let first = status.begin()
        status.invalidate()
        status.succeed(first)
        #expect(status.result == nil)

        let retry = status.begin()
        let timeout = EngineFailure(code: "timeout", message: "", data: nil)
        status.fail(first, error: timeout, service: .sftp)
        #expect(status.attempt == retry && status.result == nil)
        status.fail(retry, error: timeout, service: .sftp)
        status.succeed(first)
        #expect(status.result?.attempt == retry)
        #expect(status.result?.title == "Connection Timed Out")
        #expect(status.attempt == nil)
    }
}

struct ConnectionTestFeedbackTests {
    @Test func oneCombinedAnnouncementPerAttemptEvenWhenTheSameFailureRecurs() throws {
        var status = ConnectionTestStatus()
        let timeout = EngineFailure(code: "timeout", message: "untrusted fixture text", data: nil)
        let first = status.begin()
        #expect(status.result == nil)
        status.fail(first, error: timeout, service: .sftp)
        let result = try #require(status.result)
        #expect(result.title == "Connection Timed Out")
        let recovery = try #require(result.recovery)
        #expect(recovery == "“SFTP” didn't respond. Check its address and that you can reach it from this network.")
        #expect(result.announcement == "\(result.title)\n\(recovery)")
        #expect(ConnectionTestAnnouncement.shouldAnnounce(result.announcement))

        status.succeed(first)
        #expect(status.result == result)
        let retry = status.begin()
        status.fail(retry, error: timeout, service: .sftp)
        #expect(status.result != result)
        #expect(status.result?.announcement == result.announcement)
    }

    @Test func unknownFailureNeverPresentsOrAnnouncesRawDetail() throws {
        var status = ConnectionTestStatus()
        let raw = "untrusted fixture text"
        let attempt = status.begin()
        status.fail(attempt, error: EngineFailure(code: "other", message: raw, data: nil), service: .webdav)
        let result = try #require(status.result)
        #expect(result.title == "Couldn't Load Files")
        #expect(result.recovery == "Try again. If this keeps happening, check the connection settings.")
        #expect(!result.announcement.contains(raw))
    }
}
