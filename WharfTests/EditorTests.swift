import CryptoKit
import Foundation
import Runestone
import Testing
import UIKit
@testable import Wharf

struct TextDecodingTests {
    @Test func strictUTF8() {
        #expect(TextDecoding.decode(Data("café ✓\n".utf8)) == .text("café ✓\n", .utf8))
        #expect(TextDecoding.decode(Data()) == .text("", .utf8))
    }

    @Test func byteOrderMarks() {
        #expect(TextDecoding.decode(Data([0xEF, 0xBB, 0xBF]) + Data("hi".utf8)) == .text("hi", .utf8BOM))
        #expect(TextDecoding.decode(Data([0xFF, 0xFE, 0x68, 0x00, 0x69, 0x00])) == .text("hi", .utf16LE))
        #expect(TextDecoding.decode(Data([0xFE, 0xFF, 0x00, 0x68, 0x00, 0x69])) == .text("hi", .utf16BE))
        // An odd byte count or an unpaired surrogate is not valid UTF-16.
        #expect(TextDecoding.decode(Data([0xFF, 0xFE, 0x68])) == .unsupportedEncoding)
        #expect(TextDecoding.decode(Data([0xFF, 0xFE, 0x00, 0xD8])) == .unsupportedEncoding)
    }

    @Test func encodingRoundTrips() {
        let text = "line 1\r\nemoji 🚢 ü\n"
        for kind in [TextEncodingKind.utf8, .utf8BOM, .utf16LE, .utf16BE] {
            #expect(TextDecoding.decode(TextDecoding.encode(text, as: kind)) == .text(text, kind), "\(kind)")
        }
    }

    @Test func binaryAndLegacyText() {
        #expect(TextDecoding.decode(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00])) == .binary)
        #expect(TextDecoding.decode(Data("text\0more".utf8)) == .binary)
        let controls = Data((0..<200).map { UInt8($0 % 32 == 0 ? 0x80 : $0 % 32) })
        #expect(TextDecoding.decode(controls) == .binary)
        // Latin-1 "café": not UTF-8, and not guessed at.
        #expect(TextDecoding.decode(Data([0x63, 0x61, 0x66, 0xE9, 0x0A])) == .unsupportedEncoding)
    }

    @Test func lineBreaks() {
        #expect(TextLineBreak.detect(in: "a\nb") == .lf)
        #expect(TextLineBreak.detect(in: "a\r\nb\r\n") == .crlf)
        #expect(TextLineBreak.detect(in: "a\rb") == .cr)
        #expect(TextLineBreak.detect(in: "one line") == .lf)
    }

    @Test func languages() {
        #expect(EditorLanguage.detect(fileName: "main.swift") == .swift)
        #expect(EditorLanguage.detect(fileName: "tool.PY") == .python)
        #expect(EditorLanguage.detect(fileName: "settings.json") == .json)
        #expect(EditorLanguage.detect(fileName: "README.md") == .markdown)
        #expect(EditorLanguage.detect(fileName: "notes.txt") == .plainText)
        #expect(EditorLanguage.detect(fileName: "Makefile") == .plainText)
        #expect(EditorLanguage.detect(fileName: "photo.jpg") == nil)
        #expect(EditorLanguage.detect(fileName: "archive") == nil)
    }
}

/// In-memory files with reads and writes that a test can hold open.
@MainActor
final class FakeTextIO: TextFileIO {
    var files: [String: Data] = [:]
    var writable: Bool? = true
    var holdReads: Set<String> = []
    var holdWrites = false
    var writeFailure: EngineFailure?
    /// A file a successful write reports it couldn't remove.
    var leftover: String?
    private(set) var heldReads: [String: CheckedContinuation<Void, Never>] = [:]
    private(set) var heldWrite: CheckedContinuation<Void, Never>?

    static func version(of data: Data) -> FileVersion {
        FileVersion(size: Int64(data.count), modTime: nil, sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    func read(_ id: EditorDocumentID, maxBytes: Int64) async throws -> RemoteText {
        if holdReads.contains(id.path) { await withCheckedContinuation { heldReads[id.path] = $0 } }
        guard let data = files[id.path] else { throw EngineFailure(code: "notfound", message: "", data: nil) }
        if Int64(data.count) > maxBytes { throw EngineFailure(code: "too-large", message: "", data: nil) }
        return RemoteText(data: data, version: Self.version(of: data), writable: writable)
    }

    func write(_ id: EditorDocumentID, data: Data, expected: FileVersion?, replace: Bool, createOnly: Bool) async throws -> SavedText {
        if holdWrites { await withCheckedContinuation { heldWrite = $0 } }
        if let writeFailure { throw writeFailure }
        if createOnly, files[id.path] != nil { throw EngineFailure(code: "exists", message: "", data: nil) }
        if let expected, !replace, files[id.path].map(Self.version(of:)) != expected {
            throw EngineFailure(code: "changed", message: "", data: nil)
        }
        files[id.path] = data
        return SavedText(version: Self.version(of: data), leftover: leftover)
    }

    func releaseRead(_ path: String) { heldReads.removeValue(forKey: path)?.resume() }
    func releaseWrite() { heldWrite?.resume(); heldWrite = nil }
}

@MainActor
struct EditorSessionTests {
    private let a = EditorDocumentID(location: .local, path: "Sources/a.swift")
    private let b = EditorDocumentID(location: .local, path: "Sources/b.py")

    private func until(_ condition: () -> Bool) async {
        for _ in 0..<1000 where !condition() { await Task.yield() }
    }

    @Test func lateReadOfPreviousFileIsDiscarded() async throws {
        let io = FakeTextIO()
        io.files = [a.path: Data("let a = 1\n".utf8), b.path: Data("b = 2\n".utf8)]
        io.holdReads = [a.path]
        let session = EditorSession(id: a, io: io)
        let first = Task { await session.open(a) }
        await until { io.heldReads[a.path] != nil }
        #expect(session.phase == .loading)
        await session.open(b)
        #expect(session.loaded?.text == "b = 2\n")
        let revision = try #require(session.loaded?.revision)
        io.releaseRead(a.path)
        await first.value
        #expect(session.id == b)
        #expect(session.language == .python)
        #expect(session.loaded?.text == "b = 2\n")
        #expect(session.loaded?.revision == revision)
        #expect(session.version == FakeTextIO.version(of: Data("b = 2\n".utf8)))
    }

    @Test func lateReadFailureOfPreviousFileIsDiscarded() async {
        let io = FakeTextIO()
        io.files = [b.path: Data("b = 2\n".utf8)]
        io.holdReads = [a.path]
        let session = EditorSession(id: a, io: io)
        let first = Task { await session.open(a) }
        await until { io.heldReads[a.path] != nil }
        await session.open(b)
        io.releaseRead(a.path)
        await first.value
        #expect(session.phase == .ready)
        #expect(session.id == b)
    }

    @Test func saveRefusesChangedFileUntilReplaced() async {
        let io = FakeTextIO()
        io.files = [a.path: Data("let a = 1\n".utf8)]
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        session.markEdited()
        #expect(session.isDirty)
        io.files[a.path] = Data("let a = 99 // elsewhere\n".utf8)
        #expect(await session.save(text: "let a = 2\n") == .changed)
        #expect(io.files[a.path] == Data("let a = 99 // elsewhere\n".utf8))
        #expect(session.isDirty)
        #expect(await session.save(text: "let a = 2\n", replace: true) == .saved)
        #expect(io.files[a.path] == Data("let a = 2\n".utf8))
        #expect(!session.isDirty)
        // The saved version is the new baseline: a second save is not a conflict.
        session.markEdited()
        #expect(await session.save(text: "let a = 3\n") == .saved)
    }

    @Test func recreateAfterSaveUsesSavedTextAndVersion() async throws {
        let io = FakeTextIO()
        io.files = [a.path: Data("old".utf8)]
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        let revision = session.loaded?.revision
        session.markEdited()
        #expect(await session.save(text: "saved") == .saved)
        let recreated = try #require(session.loaded)
        #expect(recreated.text == "saved")
        #expect(recreated.revision == revision)
        #expect(session.version == FakeTextIO.version(of: Data(recreated.text.utf8)))
        #expect(session.mayClose(after: .saved))
    }

    @Test func leftoverAfterSuccessfulSaveIsReported() async {
        let io = FakeTextIO()
        io.files = [a.path: Data("old".utf8)]
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        session.markEdited()
        io.leftover = ".a.swift.wharf-original-1"
        #expect(await session.save(text: "new") == .saved)
        #expect(session.leftover == ".a.swift.wharf-original-1")
        // The next clean save clears it.
        io.leftover = nil
        session.markEdited()
        #expect(await session.save(text: "newer") == .saved)
        #expect(session.leftover == nil)
    }

    @Test func failedCopyRetryDoesNotWriteOriginal() async {
        let io = FakeTextIO()
        io.files = [a.path: Data("original".utf8)]
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        session.markEdited()
        io.writeFailure = EngineFailure(code: "timeout", message: "", data: nil)
        _ = await session.perform(.copy(name: "copy.swift"), text: "draft")
        #expect(session.failedRequest == .copy(name: "copy.swift"))
        io.writeFailure = nil
        #expect(await session.retryFailed(text: "draft") == .saved)
        #expect(io.files[a.path] == Data("original".utf8))
        #expect(io.files["Sources/copy.swift"] == Data("draft".utf8))
        #expect(session.loaded?.text == "draft")
        #expect(session.loaded?.id == session.id)
    }

    @Test func deletedFileIsAConflict() async {
        let io = FakeTextIO()
        io.files = [a.path: Data("x".utf8)]
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        session.markEdited()
        io.files[a.path] = nil
        #expect(await session.save(text: "y") == .changed)
        #expect(io.files[a.path] == nil)
    }

    @Test func saveCopyKeepsOriginalAndContinuesOnCopy() async {
        let io = FakeTextIO()
        io.files = [a.path: Data("original".utf8), "Sources/taken.swift": Data("other".utf8)]
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        session.markEdited()
        #expect(await session.saveCopy(text: "draft", name: "taken.swift") == .exists)
        #expect(io.files["Sources/taken.swift"] == Data("other".utf8))
        #expect(await session.saveCopy(text: "draft", name: "a 2.md") == .saved)
        #expect(io.files["Sources/a 2.md"] == Data("draft".utf8))
        #expect(io.files[a.path] == Data("original".utf8))
        #expect(session.id.path == "Sources/a 2.md")
        #expect(session.language == .markdown)
        #expect(!session.isDirty)
    }

    @Test func draftSurvivesRebuildAndKeepsConflictCheck() async {
        let io = FakeTextIO()
        io.files = [a.path: Data("let a = 1\n".utf8)]
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        let opened = session.loaded?.revision
        // Not dirty: nothing to keep.
        session.keepDraft("ignored")
        #expect(session.loaded?.text == "let a = 1\n")
        session.markEdited()
        session.keepDraft("let a = 2\n")
        #expect(session.loaded?.text == "let a = 2\n")
        #expect(session.loaded?.revision != opened)
        #expect(session.isDirty)
        // The draft still saves against the version that was opened.
        io.files[a.path] = Data("let a = 99\n".utf8)
        #expect(await session.save(text: "let a = 2\n") == .changed)
    }

    @Test func editsDuringSaveStayUnsaved() async {
        let io = FakeTextIO()
        io.files = [a.path: Data("1".utf8)]
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        session.markEdited()
        io.holdWrites = true
        let save = Task { await session.save(text: "2") }
        await until { io.heldWrite != nil }
        #expect(session.saving)
        session.markEdited()
        io.releaseWrite()
        #expect(await save.value == .saved)
        #expect(session.isDirty)
        #expect(!session.saving)
        // A close that waited on this save keeps the editor, and a rebuild
        // shows the newer draft rather than what was saved.
        #expect(!session.mayClose(after: .saved))
        session.keepDraft("3")
        #expect(session.loaded?.text == "3")
    }

    @Test func unavailableTextIsNotAnIntentionalDeletion() async throws {
        let controller = EditorController()
        #expect(controller.text == nil)
        let view = TextView()
        let coordinator = CodeEditor.Coordinator()
        view.editorDelegate = coordinator
        controller.textView = view
        #expect(controller.text == nil)
        coordinator.stateReady = true
        view.text = ""
        let deletion = try #require(controller.text)
        let io = FakeTextIO()
        io.files = [a.path: Data("old".utf8)]
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        session.markEdited()
        session.keepDraft(deletion)
        #expect(session.loaded?.text == "")
        #expect(await session.save(text: deletion) == .saved)
        #expect(io.files[a.path] == Data())
    }

    @Test(arguments: [SaveRequest.overwrite(replace: false), .overwrite(replace: true), .copy(name: "b.py")])
    func cancellingOversizeSaveKeepsEditorAndDropsPendingNavigation(request: SaveRequest) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let viewer = ViewerCenter(model: model, playback: PlaybackController(model: model))
        let url = model.localRoot.appending(path: a.name)
        let file = String(repeating: "x", count: 2_097_152)
        let original = Data(file.utf8)
        try original.write(to: url)
        viewer.openEditor(FileRef(location: .local, directory: "", name: a.name, size: nil))
        let session = try #require(viewer.editorSession)
        for _ in 0..<200 where session.phase == .loading { try await Task.sleep(for: .milliseconds(10)) }
        try #require(session.phase == .ready)
        session.markEdited()
        var wentHome = false
        viewer.chooseHome { wentHome = true }
        let draft = file + "y"
        let outcome = await session.perform(request, text: draft)
        #expect(outcome == .failed(EngineFailureSummary(code: "too-large", message: "")))
        #expect(EditorCloseAction.next(for: session, resolvingSave: true, hasNotice: false) == .afterSave)
        viewer.keepEditorOpen()
        #expect(!wentHome)
        #expect(viewer.editorSession === session)
        #expect(session.isDirty)
        #expect(!session.mayClose(after: outcome))
        session.keepDraft(draft)
        #expect(session.loaded?.text == draft)
        #expect(try Data(contentsOf: url) == original)
        let copy = model.localRoot.appending(path: b.name)
        #expect(!FileManager.default.fileExists(atPath: copy.path))
        let reduced = String(draft.dropFirst())
        #expect(reduced.utf8.count == 2_097_152)
        session.markEdited()
        #expect(await session.perform(request, text: reduced) == .saved)
        #expect(!session.isDirty)
        if case .copy = request {
            #expect(try Data(contentsOf: url) == original)
            #expect(try Data(contentsOf: copy) == Data(reduced.utf8))
        } else {
            #expect(try Data(contentsOf: url) == Data(reduced.utf8))
        }
        viewer.closeSurface()
        #expect(!wentHome)
    }

    @Test func cleanCopyInProgressBlocksCloseAndSecondWrite() async {
        let io = FakeTextIO()
        io.files = [a.path: Data("one".utf8)]
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        io.holdWrites = true
        let copy = Task { await session.saveCopy(text: "one", name: b.name) }
        await until { io.heldWrite != nil }
        io.holdWrites = false
        #expect(!session.isDirty)
        #expect(!session.mayClose(after: .saved))
        #expect(EditorCloseAction.next(for: session, resolvingSave: false, hasNotice: false) == .waitForSave)
        #expect(await session.save(text: "two") == .inProgress)
        io.releaseWrite()
        #expect(await copy.value == .saved)
        #expect(io.files == [a.path: Data("one".utf8), b.path: Data("one".utf8)])
        #expect(session.mayClose(after: .saved))
    }

    @Test(arguments: [false, true], [false, true])
    func rebuildDuringSaveKeepsNewerDraft(asCopy: Bool, retry: Bool) async throws {
        let io = FakeTextIO()
        let original = Data("one".utf8)
        io.files = [a.path: original]
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        session.markEdited()
        let request: SaveRequest = asCopy ? .copy(name: b.name) : .overwrite(replace: false)
        if retry {
            io.writeFailure = EngineFailure(code: "timeout", message: "", data: nil)
            let failed = await session.perform(request, text: "two")
            #expect(failed == .failed(EngineFailureSummary(code: "timeout", message: "")))
            #expect(!session.mayClose(after: failed))
            #expect(session.isDirty)
            #expect(io.files == [a.path: original])
            io.writeFailure = nil
        }
        io.holdWrites = true
        let save = Task {
            if retry { return await session.retryFailed(text: "two") }
            return await session.perform(request, text: "two")
        }
        await until { io.heldWrite != nil }
        #expect(session.saving)
        #expect(EditorCloseAction.next(for: session, resolvingSave: false, hasNotice: false) == .waitForSave)
        // An already queued second tap must not start another write.
        io.holdWrites = false
        #expect(await session.perform(request, text: "two") == .inProgress)
        #expect(session.saving)
        #expect(session.failedRequest == (retry ? request : nil))
        #expect(io.files == [a.path: original])
        session.markEdited()
        // Moving from the iPad column to full screen hands off the draft
        // before the save finishes and the new text view takes it up.
        session.keepDraft("three")
        let revision = session.loaded?.revision
        io.releaseWrite()
        #expect(await save.value == .saved)
        let target = asCopy ? b : a
        let rebuilt = try #require(session.loaded)
        #expect(rebuilt.text == "three")
        #expect(rebuilt.revision == revision)
        #expect(rebuilt.id == target)
        #expect(rebuilt.language == (asCopy ? .python : .swift))
        #expect(!session.mayClose(after: .saved))
        #expect(session.isDirty)
        #expect(EditorCloseAction.next(for: session, resolvingSave: false, hasNotice: false) == .confirm)
        #expect(session.version == FakeTextIO.version(of: Data("two".utf8)))
        #expect(io.files[target.path] == Data("two".utf8))
        #expect(await session.save(text: rebuilt.text) == .saved)
        #expect(io.files[target.path] == Data("three".utf8))
        if asCopy { #expect(io.files[a.path] == original) }
        #expect(session.mayClose(after: .saved))
        #expect(EditorCloseAction.next(for: session, resolvingSave: false, hasNotice: false) == .close)
        #expect(EditorCloseAction.next(for: session, resolvingSave: false, hasNotice: true) == .afterNotice)
    }

    @Test func saveFinishingAfterAnotherOpenLeavesNewFileAlone() async {
        let io = FakeTextIO()
        io.files = [a.path: Data("1".utf8), b.path: Data("b".utf8)]
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        session.markEdited()
        io.holdWrites = true
        let save = Task { await session.save(text: "2") }
        await until { io.heldWrite != nil }
        io.holdWrites = false
        await session.open(b)
        io.releaseWrite()
        _ = await save.value
        #expect(session.id == b)
        #expect(session.version == FakeTextIO.version(of: Data("b".utf8)))
        #expect(!session.isDirty)
    }

    @Test func readOnlyLocations() async {
        let io = FakeTextIO()
        io.files = [a.path: Data("x".utf8)]
        io.writable = false
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        #expect(session.permissionReadOnly)
        #expect(!session.canSave)
        session.markEdited()
        #expect(!session.isDirty)
        #expect(await session.save(text: "y") == .readOnly)
        #expect(io.files[a.path] == Data("x".utf8))
    }

    @Test func refusedWriteBecomesReadOnly() async {
        let io = FakeTextIO()
        io.files = [a.path: Data("x".utf8)]
        io.writable = nil
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        #expect(session.canSave)
        io.writeFailure = EngineFailure(code: "denied", message: "", data: nil)
        #expect(await session.save(text: "y") == .readOnly)
        #expect(session.permissionReadOnly)
        io.writeFailure = EngineFailure(code: "partial", message: "", data: EngineData(tempName: ".a.swift.wharf-1"))
        #expect(await session.saveCopy(text: "y", name: "copy.swift") == .partial(tempName: ".a.swift.wharf-1", backupName: nil))
    }

    @Test func keepsEncodingOnSave() async {
        let io = FakeTextIO()
        io.files = [a.path: TextDecoding.encode("old\r\n", as: .utf16LE)]
        let session = EditorSession(id: a, io: io)
        await session.open(a)
        #expect(session.encoding == .utf16LE)
        #expect(session.lineBreak == .crlf)
        #expect(await session.save(text: "new\r\n") == .saved)
        #expect(io.files[a.path] == TextDecoding.encode("new\r\n", as: .utf16LE))
    }

    @Test func sizeLimitsAndUnreadableContent() async {
        let io = FakeTextIO()
        let big = EditorDocumentID(location: .local, path: "big.txt")
        let huge = EditorDocumentID(location: .local, path: "huge.txt")
        let binary = EditorDocumentID(location: .local, path: "data.json")
        let latin = EditorDocumentID(location: .local, path: "old.txt")
        io.files = [
            big.path: Data(repeating: 0x61, count: Int(EditorLimits.editableBytes) + 1),
            huge.path: Data(repeating: 0x61, count: Int(EditorLimits.readableBytes) + 1),
            binary.path: Data([0x00, 0x01, 0x02]),
            latin.path: Data([0x63, 0x61, 0x66, 0xE9]),
        ]
        let session = EditorSession(id: big, io: io)
        await session.open(big)
        #expect(session.phase == .ready)
        #expect(session.sizeReadOnly)
        #expect(session.loaded?.highlighted == false)
        #expect(!session.canSave)
        await session.open(huge)
        #expect(session.phase == .tooLarge)
        await session.open(binary)
        #expect(session.phase == .binary)
        await session.open(latin)
        #expect(session.phase == .unsupportedEncoding)
        #expect(!session.canSave)
    }
}

@MainActor
struct EditorHighlightTests {
    private func rgb(_ color: UIColor?) -> [CGFloat] {
        guard let resolved = color?.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light)) else { return [] }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
        return [r, g, b, a].map { ($0 * 255).rounded() }
    }

    private func expectColor(_ token: String, in text: String, _ language: EditorLanguage, _ expected: UIColor, sourceLocation: SourceLocation = #_sourceLocation) {
        let actual = EditorProbe.color(of: token, in: text, language: language)
        #expect(actual != nil, "no colour for \(token)", sourceLocation: sourceLocation)
        #expect(rgb(actual) == rgb(expected), "\(language) \(token)", sourceLocation: sourceLocation)
    }

    @Test func swift() {
        let text = "// note\nstruct Queue {\n    let name = \"jobs\"\n}\n"
        expectColor("struct", in: text, .swift, WharfEditorTheme.keyword)
        expectColor("Queue", in: text, .swift, WharfEditorTheme.type)
        expectColor("\"jobs\"", in: text, .swift, WharfEditorTheme.string)
        expectColor("// note", in: text, .swift, WharfEditorTheme.comment)
    }

    @Test func python() {
        let text = "# note\ndef run():\n    return 'done'\n"
        expectColor("def", in: text, .python, WharfEditorTheme.keyword)
        expectColor("'done'", in: text, .python, WharfEditorTheme.string)
        expectColor("# note", in: text, .python, WharfEditorTheme.comment)
    }

    @Test func json() {
        let text = "{\"name\": \"NAS\", \"on\": true}\n"
        expectColor("\"name\"", in: text, .json, WharfEditorTheme.type)
        expectColor("\"NAS\"", in: text, .json, WharfEditorTheme.string)
        expectColor("true", in: text, .json, WharfEditorTheme.keyword)
    }

    @Test func markdownWithInlineAndFencedCode() {
        let text = "# Samples\n\nUse `sync.py` here.\n\n```json\n{\"ok\": true}\n```\n"
        expectColor("Samples", in: text, .markdown, WharfEditorTheme.keyword)
        expectColor("sync.py", in: text, .markdown, WharfEditorTheme.string)
        expectColor("\"ok\"", in: text, .markdown, WharfEditorTheme.type)
    }

    @Test func plainTextHasNoHighlighter() {
        #expect(EditorProbe.color(of: "struct", in: "struct", language: .plainText) == nil)
    }

    /// The edit limit is set so the largest editable file parses in reasonable time.
    @Test func largestEditableFileOpensQuickly() {
        let line = "    let value\(0) = \"text\" // comment\n"
        let count = Int(EditorLimits.editableBytes) / line.utf8.count
        let text = String(repeating: line, count: count)
        let decode = ContinuousClock().measure { _ = TextDecoding.decode(Data(text.utf8)) }
        let highlighted = EditorProbe.stateCreationTime(text: text, language: .swift)
        let plain = EditorProbe.stateCreationTime(text: String(repeating: line, count: Int(EditorLimits.readableBytes) / line.utf8.count), language: .plainText)
        print("EDITOR-TIMING bytes=\(text.utf8.count) decode=\(decode) swiftState=\(highlighted) plain5MiBState=\(plain)")
        #expect(highlighted < .seconds(10))
        #expect(plain < .seconds(10))
    }
}

/// readText and writeText through the real engine on every backend.
@Suite(.serialized)
struct EditorEngineTests {
    private func specs(local root: URL) -> [EngineSpec] {
        var webdav = EngineSpec(kind: "webdav", user: "fixture", pass: "fixture")
        webdav.url = "http://127.0.0.1:18080/"
        var s3 = EngineSpec(kind: "s3", root: "wharf-native/editor")
        s3.endpoint = "http://127.0.0.1:15000"; s3.region = "us-east-1"; s3.provider = "Other"
        s3.accessKey = "fixture-access"; s3.secretKey = "fixture-secret"
        return [
            EngineSpec(kind: "local", root: root.path),
            webdav,
            s3,
            EngineSpec(kind: "ftp", host: "127.0.0.1", port: "12121", user: "fixture", pass: "fixture"),
            EngineSpec(kind: "smb", host: "127.0.0.1", port: "1445", user: "fixture", pass: "fixture", share: "share"),
        ]
    }

    private func sftp() async throws -> EngineSpec {
        var key = ""
        do {
            _ = try await EngineClient.call(EngineRequest(op: "probe", host: "127.0.0.1", port: "2222"))
        } catch let failure as EngineFailure {
            key = try #require(failure.data?.hostKey)
        }
        return EngineSpec(kind: "sftp", host: "127.0.0.1", port: "2222", user: "fixture", pass: "fixture", hostKey: key)
    }

    private func read(_ spec: EngineSpec, _ name: String) async throws -> (Data, FileVersion) {
        let data = try #require(try await EngineClient.call(EngineRequest(op: "readText", spec: spec, path: name, maxBytes: EditorLimits.readableBytes)).data)
        let bytes = try #require(Data(base64Encoded: data.data ?? ""))
        return (bytes, FileVersion(size: data.size ?? -1, modTime: data.modTime, sha256: data.sha256 ?? ""))
    }

    private func write(_ spec: EngineSpec, _ name: String, _ text: String, expected: FileVersion? = nil, replace: Bool = false, createOnly: Bool = false) async throws -> EngineData {
        try #require(try await EngineClient.call(EngineRequest(
            op: "writeText", spec: spec, path: name, replace: replace,
            data: Data(text.utf8).base64EncodedString(), expected: expected, createOnly: createOnly
        )).data)
    }

    private func failureCode(_ body: () async throws -> Void) async -> String? {
        do { try await body(); return nil } catch let failure as EngineFailure { return failure.code } catch { return "\(error)" }
    }

    @Test func conflictCheckedSavesOnEveryBackend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let all = try await specs(local: root) + [sftp()]
        for spec in all {
            let kind = spec.kind
            let name = "editor-\(UUID().uuidString).swift"
            let created = try await write(spec, name, "let a = 1\n", createOnly: true)
            #expect(created.sha256 != nil, "\(kind)")
            var (bytes, opened) = try await read(spec, name)
            #expect(bytes == Data("let a = 1\n".utf8), "\(kind)")
            #expect(opened.sha256 == created.sha256, "\(kind)")

            #expect(await failureCode { _ = try await write(spec, name, "x", createOnly: true) } == "exists", "\(kind)")

            let saved = try await write(spec, name, "let a = 2\n", expected: opened)
            #expect(saved.method == (kind == "s3" ? "direct" : "rename") || saved.method == "backup-rename", "\(kind): \(saved.method ?? "")")
            (bytes, opened) = try await read(spec, name)
            #expect(bytes == Data("let a = 2\n".utf8), "\(kind)")

            // Another client changes the file to the same size; only the hash differs.
            _ = try await write(spec, name, "let b = 2\n")
            #expect(await failureCode { _ = try await write(spec, name, "let a = 3\n", expected: opened) } == "changed", "\(kind)")
            (bytes, _) = try await read(spec, name)
            #expect(bytes == Data("let b = 2\n".utf8), "\(kind)")

            _ = try await write(spec, name, "let a = 3\n", expected: opened, replace: true)
            (bytes, _) = try await read(spec, name)
            #expect(bytes == Data("let a = 3\n".utf8), "\(kind)")

            #expect(await failureCode { _ = try await EngineClient.call(EngineRequest(op: "readText", spec: spec, path: name, maxBytes: 4)) } == "too-large", "\(kind)")

            let listing = try await EngineClient.call(EngineRequest(op: "list", spec: spec, path: "")).data?.items ?? []
            #expect(!listing.contains(where: { $0.name.contains(".wharf-") }), "\(kind): temporary file left behind")

            var deletion = EngineRequest(op: "delete", spec: spec, path: name, isDir: false)
            if kind == "local" {
                deletion.expectedLocalDelete = try #require(DownloadDestination.version(at: root.appendingPathComponent(name))?.identity)
            }
            _ = try await EngineClient.call(deletion)
            #expect(await failureCode { _ = try await write(spec, name, "y", expected: opened) } == "changed", "\(kind): deleted file")
            #expect(await failureCode { _ = try await read(spec, name) } == "notfound", "\(kind)")
        }
    }

    @Test func localReadOnlyFileIsReported() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("locked.txt")
        try Data("locked".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path)
        let data = try #require(try await EngineClient.call(EngineRequest(op: "readText", spec: EngineSpec(kind: "local", root: root.path), path: "locked.txt")).data)
        #expect(data.writable == false)
    }
}
