import Foundation
import Runestone
import Testing
import UIKit
@testable import Wharf

@MainActor
struct EditorActionTests {
    private let file = EditorDocumentID(location: .local, path: "Notes/draft.txt")
    private let original = Data("one\ntwo\n".utf8)

    @Test func shareRequiresConfirmationOnlyForUnsavedEdits() async {
        let io = FakeTextIO()
        io.files[file.path] = original
        let session = EditorSession(id: file, io: io)
        #expect(EditorShareAction.next(for: session) == .unavailable)
        await session.open(file)
        #expect(EditorShareAction.next(for: session) == .share(file))

        session.markEdited()
        session.keepDraft("one\n")
        // Cancel only clears the prompt: there must be no prior write or draft change.
        #expect(EditorShareAction.next(for: session) == .confirmSaved(file))
        #expect(io.files == [file.path: original])
        #expect(session.loaded?.text == "one\n")
        #expect(session.isDirty)
        #expect(EditorShareAction.next(for: session, confirming: file) == .share(file))
        #expect(io.files == [file.path: original])

        #expect(await session.save(text: "one\n") == .saved)
        #expect(EditorShareAction.next(for: session) == .share(file))
        #expect(EditorShareAction.next(for: session, confirming: file) == .unavailable)
    }

    @Test func shareBlockedWhileSavingAndOldConfirmationCannotShareCopy() async {
        let io = FakeTextIO()
        io.files[file.path] = original
        let session = EditorSession(id: file, io: io)
        await session.open(file)
        session.markEdited()
        let copy = file.sibling(named: "copy.txt")
        io.holdWrites = true
        let save = Task { await session.saveCopy(text: "two\n", name: copy.name) }
        for _ in 0..<1000 where io.heldWrite == nil { await Task.yield() }
        #expect(session.saving)
        #expect(EditorShareAction.next(for: session) == .unavailable)
        #expect(EditorShareAction.next(for: session, confirming: file) == .unavailable)
        session.markEdited()
        io.holdWrites = false
        io.releaseWrite()
        #expect(await save.value == .saved)
        #expect(EditorShareAction.next(for: session) == .confirmSaved(copy))
        #expect(EditorShareAction.next(for: session, confirming: file) == .unavailable)
        #expect(EditorShareAction.next(for: session, confirming: copy) == .share(copy))
        #expect(io.files == [file.path: original, copy.path: Data("two\n".utf8)])
    }

    @Test func deniedOverwriteOffersCopyAfterCancelWithoutReplacingFiles() async {
        let io = FakeTextIO()
        io.files[file.path] = original
        let session = EditorSession(id: file, io: io)
        await session.open(file)
        session.markEdited()
        session.keepDraft("draft")
        #expect(!session.needsSaveCopy)
        io.writeFailure = EngineFailure(code: "denied", message: "", data: nil)
        #expect(await session.perform(.overwrite(replace: false), text: "draft") == .readOnly)
        io.writeFailure = nil
        // Cancel the refusal, then request Done again.
        #expect(EditorCloseAction.next(for: session, resolvingSave: false, hasNotice: false) == .confirm)
        #expect(!session.canSave)
        #expect(session.needsSaveCopy)
        #expect(session.loaded?.text == "draft")
        #expect(await session.perform(.copy(name: file.name), text: "draft") == .exists)
        #expect(session.needsSaveCopy)
        #expect(!session.mayClose(after: .exists))
        let copy = file.sibling(named: "copy.txt")
        #expect(await session.perform(.copy(name: copy.name), text: "draft") == .saved)
        #expect(session.mayClose(after: .saved))
        #expect(!session.needsSaveCopy)
        #expect(session.canSave)
        #expect(EditorShareAction.next(for: session) == .share(copy))
        #expect(io.files == [file.path: original, copy.path: Data("draft".utf8)])
    }

    @Test func cleanReadOnlyAndWritableConflictDoNotForceCopy() async {
        let io = FakeTextIO()
        io.files[file.path] = original
        io.writable = false
        let session = EditorSession(id: file, io: io)
        await session.open(file)
        #expect(!session.needsSaveCopy)
        #expect(EditorCloseAction.next(for: session, resolvingSave: false, hasNotice: false) == .close)
        io.writable = true
        await session.open(file)
        session.markEdited()
        io.files[file.path] = Data("changed".utf8)
        #expect(await session.perform(.overwrite(replace: false), text: "draft") == .changed)
        #expect(!session.needsSaveCopy)
        #expect(session.canSave)
        #expect(session.isDirty)
        #expect(io.files[file.path] == Data("changed".utf8))
    }

    @Test func lineJumpRejectsUnavailableAndInvalidRequestsWithoutMoving() {
        let controller = EditorController()
        #expect(controller.goToLine("1") != nil)
        let view = TextView()
        view.frame = CGRect(x: 0, y: 0, width: 320, height: 480)
        let coordinator = CodeEditor.Coordinator()
        view.editorDelegate = coordinator
        controller.textView = view
        view.lineEndings = .crlf
        view.text = "one\r\ntwo\r\nthree"
        #expect(controller.goToLine("1") != nil)
        coordinator.stateReady = true
        withExtendedLifetime(coordinator) {
            #expect(controller.goToLine(" 2 ") == nil)
            let selection = view.selectedRange
            #expect(selection.location == 5)
            for input in ["", "  ", "0", "-1", "1.5", "4", "9999999999999999999999"] {
                #expect(controller.goToLine(input)?.isEmpty == false)
                #expect(view.selectedRange == selection)
            }
            #expect(controller.goToLine("3") == nil)
            #expect(controller.goToLine("1") == nil)
            #expect(view.selectedRange.location == 0)
        }
    }
}
