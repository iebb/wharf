import Foundation
import Observation

/// Size bounds for the text editor. Up to `editableBytes` a file opens for
/// editing with highlighting; up to `readableBytes` it opens read-only as plain
/// text; above that it is not opened. EditorTests measures both sizes.
enum EditorLimits {
    static let editableBytes: Int64 = 2 << 20
    static let readableBytes: Int64 = 5 << 20
}

enum EditorLanguage: String, Sendable {
    case swift, python, json, markdown, plainText

    var label: String {
        switch self {
        case .swift: "Swift"
        case .python: "Python"
        case .json: "JSON"
        case .markdown: "Markdown"
        case .plainText: "Plain Text"
        }
    }

    private static let plainExtensions: Set<String> = [
        "txt", "text", "log", "csv", "tsv", "ini", "cfg", "conf", "config", "env", "properties",
        "yaml", "yml", "toml", "xml", "plist", "html", "htm", "css", "scss", "js", "mjs", "cjs", "ts", "tsx", "jsx",
        "sh", "bash", "zsh", "fish", "c", "h", "cc", "cpp", "hpp", "m", "mm", "go", "rs", "rb", "php", "java", "kt",
        "kts", "gradle", "cs", "lua", "pl", "r", "sql", "diff", "patch", "srt", "vtt", "tex", "rst", "adoc", "gitignore",
        "dockerignore", "editorconfig",
    ]
    private static let plainNames: Set<String> = ["makefile", "dockerfile", "readme", "license", "licence", "changelog", "authors", "procfile", "gemfile", "podfile"]

    /// The language for a file name, or nil when the editor does not open it.
    static func detect(fileName: String) -> EditorLanguage? {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return .swift
        case "py", "pyw", "pyi": return .python
        case "json", "geojson", "jsonl", "webmanifest": return .json
        case "md", "markdown", "mdown", "mkd": return .markdown
        default: break
        }
        if plainExtensions.contains(ext) { return .plainText }
        if ext.isEmpty && plainNames.contains(fileName.lowercased()) { return .plainText }
        return nil
    }
}

enum TextEncodingKind: String, Sendable {
    case utf8, utf8BOM, utf16LE, utf16BE

    var label: String {
        switch self {
        case .utf8: "UTF-8"
        case .utf8BOM: "UTF-8 with BOM"
        case .utf16LE: "UTF-16 LE"
        case .utf16BE: "UTF-16 BE"
        }
    }
}

enum TextLineBreak: String, Sendable {
    case lf, crlf, cr

    var label: String { rawValue.uppercased() }

    static func detect(in text: String) -> TextLineBreak {
        // Unicode scalars keep "\r\n" as two values; String would join them.
        var previousCR = false
        for scalar in text.unicodeScalars {
            if scalar == "\n" { return previousCR ? .crlf : .lf }
            if previousCR { return .cr }
            previousCR = scalar == "\r"
        }
        return previousCR ? .cr : .lf
    }
}

enum TextDecodeResult: Equatable, Sendable {
    case text(String, TextEncodingKind)
    case binary
    case unsupportedEncoding
}

/// Honest text detection: Unicode with a byte-order mark, or strict UTF-8.
/// Anything else is either binary or an encoding the editor won't guess at.
enum TextDecoding {
    static func decode(_ data: Data) -> TextDecodeResult {
        let bytes = [UInt8](data)
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) {
            return String(validating: bytes.dropFirst(3), as: UTF8.self).map { .text($0, .utf8BOM) } ?? .unsupportedEncoding
        }
        if bytes.starts(with: [0xFF, 0xFE]) { return utf16(bytes.dropFirst(2), littleEndian: true) }
        if bytes.starts(with: [0xFE, 0xFF]) { return utf16(bytes.dropFirst(2), littleEndian: false) }
        if bytes.contains(0) { return .binary }
        if let text = String(validating: bytes, as: UTF8.self) {
            return .text(text, .utf8)
        }
        // Not UTF-8. Many control bytes means binary; otherwise a legacy text
        // encoding which we won't guess (and so won't rewrite).
        let controls = bytes.lazy.filter { $0 < 0x20 && ![0x09, 0x0A, 0x0D, 0x0C, 0x1B].contains($0) }.count
        return controls * 20 > bytes.count ? .binary : .unsupportedEncoding
    }

    static func encode(_ text: String, as encoding: TextEncodingKind) -> Data {
        switch encoding {
        case .utf8: return Data(text.utf8)
        case .utf8BOM: return Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)
        case .utf16LE, .utf16BE:
            let little = encoding == .utf16LE
            var data = Data(little ? [0xFF, 0xFE] : [0xFE, 0xFF])
            data.reserveCapacity(2 + text.utf16.count * 2)
            for unit in text.utf16 {
                let value = little ? unit.littleEndian : unit.bigEndian
                withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
            }
            return data
        }
    }

    private static func utf16(_ body: ArraySlice<UInt8>, littleEndian: Bool) -> TextDecodeResult {
        guard body.count % 2 == 0 else { return .unsupportedEncoding }
        var units: [UInt16] = []
        units.reserveCapacity(body.count / 2)
        var index = body.startIndex
        while index < body.endIndex {
            let a = UInt16(body[index]), b = UInt16(body[index + 1])
            units.append(littleEndian ? (b << 8 | a) : (a << 8 | b))
            index += 2
        }
        guard let text = String(validating: units, as: UTF16.self) else { return .unsupportedEncoding }
        return .text(text, littleEndian ? .utf16LE : .utf16BE)
    }
}

/// A file's identity in the editor: where it is, not what it contains.
struct EditorDocumentID: Hashable, Sendable {
    var location: LocationRef
    /// Path from the location's root, e.g. "Sources/main.swift".
    var path: String
    /// Exact read-only attachment identity. The visible title is still the filename.
    var handle: String? = nil

    var file: FileRef { FileRef(location: location, directory: directory, name: name, size: nil, handle: handle) }
    var name: String { (path as NSString).lastPathComponent }
    var directory: String {
        let directory = (path as NSString).deletingLastPathComponent
        return directory == "." ? "" : directory
    }

    func sibling(named name: String) -> EditorDocumentID {
        EditorDocumentID(location: location, path: directory.isEmpty ? name : directory + "/" + name)
    }
}

/// A confirmed save. `leftover` names a temporary file or replaced
/// original that the engine couldn't remove afterwards.
struct SavedText: Sendable {
    var version: FileVersion
    var leftover: String?
}

struct RemoteText: Sendable {
    var data: Data
    var version: FileVersion
    /// nil when the location can't tell before a write.
    var writable: Bool?
}

@MainActor
protocol TextFileIO: AnyObject {
    func read(_ id: EditorDocumentID, maxBytes: Int64) async throws -> RemoteText
    func write(_ id: EditorDocumentID, data: Data, expected: FileVersion?, replace: Bool, createOnly: Bool) async throws -> SavedText
}

/// Reads and writes through the rclone engine.
@MainActor
final class EngineTextFileIO: TextFileIO {
    private let model: AppModel

    private let readRequest: @MainActor (EngineRequest) async throws -> EngineResponse

    init(model: AppModel, readRequest: @escaping @MainActor (EngineRequest) async throws -> EngineResponse = { try await EngineClient.call($0) }) {
        self.model = model
        self.readRequest = readRequest
    }

    func read(_ id: EditorDocumentID, maxBytes: Int64) async throws -> RemoteText {
        if model.offline, case .connection = id.location {
            throw EngineFailure(code: "offline", message: "", data: nil)
        }
        let spec = try model.spec(for: id.location, directory: id.directory)
        if spec.kind == "telegram", id.file.telegramSource == nil {
            throw EngineFailure(code: "notfound", message: "", data: nil)
        }
        let path = spec.kind == "telegram" ? id.file.openPath : id.name
        let response = try await readRequest(EngineRequest(op: "readText", spec: spec, path: path, maxBytes: maxBytes))
        guard let result = response.data, let encoded = result.data, let bytes = Data(base64Encoded: encoded), let hash = result.sha256 else {
            throw EngineFailure(code: "other", message: "The file couldn't be read.", data: nil)
        }
        return RemoteText(data: bytes, version: FileVersion(size: result.size ?? Int64(bytes.count), modTime: result.modTime, sha256: hash), writable: result.writable)
    }

    func write(_ id: EditorDocumentID, data: Data, expected: FileVersion?, replace: Bool, createOnly: Bool) async throws -> SavedText {
        let spec = try model.spec(for: id.location, directory: id.directory)
        guard spec.kind != "telegram" else { throw EngineFailure(code: "denied", message: "", data: nil) }
        let response = try await EngineClient.call(EngineRequest(
            op: "writeText", spec: spec, path: id.name, replace: replace,
            data: data.base64EncodedString(), expected: expected, createOnly: createOnly
        ))
        guard let result = response.data, let hash = result.sha256 else {
            throw EngineFailure(code: "other", message: "The save couldn't be confirmed.", data: nil)
        }
        return SavedText(version: FileVersion(size: result.size ?? Int64(data.count), modTime: result.modTime, sha256: hash), leftover: result.leftover)
    }
}

enum EditorPhase: Equatable {
    case loading
    case ready
    case tooLarge
    case binary
    case unsupportedEncoding
    case failed(EngineFailureSummary)
}

struct EngineFailureSummary: Equatable {
    var code: String
    var message: String
    /// A temporary file holding the edits that the engine couldn't remove.
    var retainedTemp: String? = nil
}

/// Text handed to the editor view. The revision changes only when a read for
/// the current identity completes, so the view never reapplies stale text.
struct LoadedText: Equatable {
    var revision: Int
    var id: EditorDocumentID
    var text: String
    var language: EditorLanguage
    var highlighted: Bool

    static func == (a: LoadedText, b: LoadedText) -> Bool { a.revision == b.revision }
}

enum SaveOutcome: Equatable {
    /// Another request owns the write and will report its result.
    case inProgress
    case saved
    /// The file changed (or disappeared) since it was opened.
    case changed
    case readOnly
    case exists
    /// The new text is on the server under a temporary name and the
    /// original name is empty. With a backup name, the original is there.
    case partial(tempName: String, backupName: String?)
    case failed(EngineFailureSummary)
}

/// A save the person asked for, kept so Try Again repeats that same one.
enum SaveRequest: Equatable {
    case overwrite(replace: Bool)
    case copy(name: String)
}

@MainActor
@Observable
final class EditorSession {
    private(set) var id: EditorDocumentID
    private(set) var phase: EditorPhase = .loading
    private(set) var loaded: LoadedText?
    private(set) var version: FileVersion?
    private(set) var encoding: TextEncodingKind = .utf8
    private(set) var lineBreak: TextLineBreak = .lf
    private(set) var language: EditorLanguage = .plainText
    /// Read-only because the location refuses writes.
    private(set) var permissionReadOnly = false
    /// Read-only because the file is above the edit limit.
    private(set) var sizeReadOnly = false
    private(set) var isDirty = false
    private(set) var saving = false
    /// The save that last failed, for Try Again.
    private(set) var failedRequest: SaveRequest?
    /// After a save: a file the save left in the folder and couldn't remove.
    private(set) var leftover: String?

    @ObservationIgnored private let io: TextFileIO
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var edits = 0
    @ObservationIgnored private var drafts = 0

    var readOnly: Bool { permissionReadOnly || sizeReadOnly }
    var canSave: Bool { phase == .ready && !readOnly }
    /// A refused overwrite can leave edits to rescue, unlike opening a read-only file.
    var needsSaveCopy: Bool { phase == .ready && isDirty && permissionReadOnly && !sizeReadOnly }

    init(id: EditorDocumentID, io: TextFileIO) {
        self.id = id
        self.io = io
    }

    /// Opens a file. A read that finishes after another open is discarded.
    func open(_ newID: EditorDocumentID) async {
        generation += 1
        let token = generation
        id = newID
        phase = .loading
        loaded = nil
        version = nil
        isDirty = false
        failedRequest = nil
        leftover = nil
        permissionReadOnly = false
        sizeReadOnly = false
        language = EditorLanguage.detect(fileName: newID.name) ?? .plainText
        do {
            let remote = try await io.read(newID, maxBytes: EditorLimits.readableBytes)
            guard token == generation, id == newID else { return }
            apply(remote, token: token)
        } catch {
            guard token == generation, id == newID else { return }
            let failure = error as? EngineFailure
            if failure?.code == "too-large" { phase = .tooLarge; return }
            phase = .failed(EngineFailureSummary(code: failure?.code ?? "other", message: failure?.message ?? ""))
        }
    }

    private func apply(_ remote: RemoteText, token: Int) {
        switch TextDecoding.decode(remote.data) {
        case .binary:
            phase = .binary
        case .unsupportedEncoding:
            phase = .unsupportedEncoding
        case .text(let text, let kind):
            encoding = kind
            lineBreak = TextLineBreak.detect(in: text)
            version = remote.version
            permissionReadOnly = remote.writable == false
            sizeReadOnly = Int64(remote.data.count) > EditorLimits.editableBytes
            edits = 0
            isDirty = false
            loaded = LoadedText(revision: token, id: id, text: text, language: language, highlighted: !sizeReadOnly)
            phase = .ready
        }
    }

    /// Keeps the unsaved text while the editor view is rebuilt, e.g. when the
    /// iPad window resizes between the column and full screen. Draft
    /// revisions are negative so they never match a read's revision.
    func keepDraft(_ text: String) {
        guard phase == .ready, isDirty, let loaded else { return }
        drafts += 1
        self.loaded = LoadedText(revision: -drafts, id: loaded.id, text: text, language: loaded.language, highlighted: loaded.highlighted)
    }

    /// Called by the editor for each change; cheap on large files.
    func markEdited() {
        guard phase == .ready, !readOnly else { return }
        edits += 1
        isDirty = true
    }

    /// Saves over the opened file. Without `replace` the engine refuses when
    /// the file's content differs from the version that was opened.
    func save(text: String, replace: Bool = false) async -> SaveOutcome {
        guard canSave, let version else { return .readOnly }
        return await write(text: text, to: id, expected: version, replace: replace, createOnly: false)
    }

    /// Writes the draft to a new file beside the original and continues
    /// editing the copy. Never overwrites an existing item.
    func saveCopy(text: String, name: String) async -> SaveOutcome {
        guard phase == .ready else { return .failed(EngineFailureSummary(code: "other", message: "")) }
        return await write(text: text, to: id.sibling(named: name), expected: nil, replace: false, createOnly: true)
    }

    /// Runs a save and remembers it if it fails.
    func perform(_ request: SaveRequest, text: String) async -> SaveOutcome {
        let outcome: SaveOutcome
        switch request {
        case .overwrite(let replace): outcome = await save(text: text, replace: replace)
        case .copy(let name): outcome = await saveCopy(text: text, name: name)
        }
        guard outcome != .inProgress else { return outcome }
        if case .failed = outcome { failedRequest = request } else { failedRequest = nil }
        return outcome
    }

    /// Repeats the save that failed, to the same target: a failed copy is
    /// retried as that copy, never as a save over the original.
    func retryFailed(text: String) async -> SaveOutcome? {
        guard let failedRequest else { return nil }
        return await perform(failedRequest, text: text)
    }

    /// Whether a close that waited on this save may go ahead: not if there
    /// were edits while it was saving.
    func mayClose(after outcome: SaveOutcome) -> Bool {
        outcome == .saved && !saving && !isDirty
    }

    private func write(text: String, to target: EditorDocumentID, expected: FileVersion?, replace: Bool, createOnly: Bool) async -> SaveOutcome {
        guard !saving else { return .inProgress }
        let data = TextDecoding.encode(text, as: encoding)
        guard Int64(data.count) <= EditorLimits.editableBytes else {
            return .failed(EngineFailureSummary(code: "too-large", message: ""))
        }
        let token = generation
        let source = id
        let editsAtStart = edits
        let draftsAtStart = drafts
        saving = true
        leftover = nil
        defer { saving = false }
        do {
            let saved = try await io.write(target, data: data, expected: expected, replace: replace, createOnly: createOnly)
            // The editor moved on to another file while this was saving.
            guard token == generation, id == source else { return .saved }
            version = saved.version
            leftover = saved.leftover
            if target != id {
                id = target
                language = EditorLanguage.detect(fileName: target.name) ?? language
                // The copy was just written, so its location accepts writes.
                permissionReadOnly = false
            }
            isDirty = edits != editsAtStart
            // A rebuild may have handed off newer edits while the write was in
            // flight. Keep that draft and revision, even when moving to a copy.
            if var loaded {
                if !isDirty || drafts == draftsAtStart { loaded.text = text }
                loaded.id = id
                loaded.language = language
                self.loaded = loaded
            }
            return .saved
        } catch {
            let failure = error as? EngineFailure
            // A retained temporary file needs to be reported whatever made
            // the save fail (including a conflict or permission failure).
            if failure?.data?.retained == true {
                return .failed(EngineFailureSummary(code: failure?.code ?? "other", message: failure?.message ?? "", retainedTemp: failure?.data?.tempName))
            }
            switch failure?.code {
            case "changed": return .changed
            case "exists": return .exists
            case "denied":
                if token == generation, id == source, target == id { permissionReadOnly = true }
                return .readOnly
            case "partial": return .partial(tempName: failure?.data?.tempName ?? "", backupName: failure?.data?.backupName)
            default:
                let retained = failure?.data?.retained == true ? failure?.data?.tempName : nil
                return .failed(EngineFailureSummary(code: failure?.code ?? "other", message: failure?.message ?? "", retainedTemp: retained))
            }
        }
    }
}
