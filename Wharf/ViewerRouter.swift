import Combine
import ImageIO
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Where an opened file goes. Routing is by file type only; whether a file
/// actually plays is decided by AVFoundation when it loads.
enum ViewerRoute: Equatable {
    case video, audio, image, quickLook, editor, unsupported
}

enum ViewerRouter {
    static let videoExtensions: Set<String> = ["mp4", "m4v", "mov", "qt", "3gp", "mkv", "webm", "avi", "wmv", "flv", "mpg", "mpeg", "m2ts", "mts"]
    static let audioExtensions: Set<String> = ["mp3", "m4a", "m4b", "aac", "alac", "wav", "aif", "aiff", "aifc", "caf", "flac", "opus", "ogg", "oga", "wma", "ape"]
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "gif", "tif", "tiff", "bmp", "webp"]
    static let documentExtensions: Set<String> = ["pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "key", "pages", "numbers", "rtf", "csv", "usdz"]

    /// The only place that decides which viewer opens a file. Text and code
    /// go to the editor when it knows the name (EditorLanguage), which also
    /// covers extensionless files such as Makefile.
    static func route(for name: String) -> ViewerRoute {
        let ext = (name as NSString).pathExtension.lowercased()
        if videoExtensions.contains(ext) { return .video }
        if audioExtensions.contains(ext) { return .audio }
        if imageExtensions.contains(ext) { return .image }
        if documentExtensions.contains(ext) { return .quickLook }
        if EditorLanguage.detect(fileName: name) != nil { return .editor }
        if ext.isEmpty { return .unsupported }
        guard let type = UTType(filenameExtension: ext) else { return .unsupported }
        if type.conforms(to: .movie) { return .video }
        if type.conforms(to: .audio) { return .audio }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .pdf) || type.conforms(to: .presentation) || type.conforms(to: .spreadsheet) { return .quickLook }
        if type.conforms(to: .sourceCode) || type.conforms(to: .plainText) { return .editor }
        return .unsupported
    }

    /// Email only opens explicitly allowed native types, never falls back to
    /// editor, web, archive, or arbitrary UTType-based rendering.
    static func emailRoute(for name: String, mimeType: String? = nil) -> ViewerRoute {
        guard EmailCopyAdapter.isSafeLeaf(name) else { return .unsupported }
        let ext = (name as NSString).pathExtension.lowercased()
        let mime = mimeType?.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let generic = mime.isEmpty || mime == "application/octet-stream"
        switch ext {
        case "jpg", "jpeg", "png", "heic", "heif", "gif", "tif", "tiff", "bmp", "webp":
            return generic || (mime.hasPrefix("image/") && mime != "image/svg+xml") ? .image : .unsupported
        case "m4a", "m4b", "mp3", "aac", "wav", "aif", "aiff", "caf", "flac":
            return generic || (mime.hasPrefix("audio/") && !mime.contains("mpegurl")) ? .audio : .unsupported
        case "mp4", "m4v", "mov", "3gp":
            return generic || (mime.hasPrefix("video/") && !mime.contains("mpegurl")) ? .video : .unsupported
        case "pdf": return generic || mime == "application/pdf" ? .quickLook : .unsupported
        case "txt": return generic || mime == "text/plain" ? .quickLook : .unsupported
        default: return .unsupported
        }
    }

    static func isPlayable(_ name: String) -> Bool {
        let route = route(for: name)
        return route == .video || route == .audio
    }
}

/// Display only: leave the original filename, paths and sort keys alone.
enum MusicTitle {
    static func display(metadata: String?, filename: String) -> String {
        if let metadata, !metadata.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return metadata }
        let name = filename as NSString
        guard ViewerRouter.audioExtensions.contains(name.pathExtension.lowercased()) else { return filename }
        let stem = name.deletingPathExtension
        return stem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? filename : stem
    }
}

/// A file in a location. Each queue entry has its own identity, so the same
/// file can be queued twice.
struct FileRef: Identifiable, Hashable {
    let id = UUID()
    let location: LocationRef
    let directory: String
    let name: String
    let size: Int64?
    let modTime: String?
    /// The listing's own identity for the file when it isn't the display name
    /// (a Telegram message route). Opening by it needs no lookup by name.
    let handle: String?

    var path: String { directory.isEmpty ? name : directory + "/" + name }
    /// What to pass as the path when opening the file in its directory.
    var openPath: String { handle ?? name }

    var musicCacheKey: String {
        MediaDetailsCache.musicKey(location: location, directory: directory, name: openPath, size: size, modTime: modTime)
    }

    init(location: LocationRef, directory: String, name: String, size: Int64?, handle: String? = nil, modTime: String? = nil) {
        self.location = location
        self.directory = directory
        self.name = name
        self.size = size
        self.handle = handle
        self.modTime = modTime
    }

    init(_ item: EngineItem, location: LocationRef, directory: String) {
        let last = item.path.split(separator: "/").last.map(String.init)
        self.init(location: location, directory: directory, name: item.name, size: item.hasSize ? item.size : nil,
                  handle: last == item.name ? nil : last, modTime: item.modTime)
    }
}

struct ImageGallery: Equatable {
    var files: [FileRef]
    var index: Int
}

struct ViewerProblem: Identifiable {
    let id = UUID()
    let file: FileRef
}

struct FetchState: Identifiable {
    let id: String
    let name: String
    var bytes: Int64 = 0
    var total: Int64?
}

/// A staged attachment is removed only when its last consumer is done
/// (including playback load, Quick Look, and an open share sheet).
final class EmailPreviewFile: Sendable {
    let staged: EmailStagedFile
    var url: URL { staged.url }
    init(_ staged: EmailStagedFile) { self.staged = staged }
    deinit { staged.remove() }
}

struct EmailDocumentPreview: Identifiable {
    var id: UUID { file.id }
    let file: FileRef
    let preview: EmailPreviewFile
}

struct ShareFile: Identifiable {
    let id = UUID()
    let url: URL
    var emailPreview: EmailPreviewFile?
    var emailSource: LocationRef?
}

enum ViewerHost {
    case root, video, nowPlaying, images, editor
}

/// Opens files from the browser and owns what the viewers present.
@MainActor
final class ViewerCenter: ObservableObject {
    enum Surface: Equatable { case video, nowPlaying, images, editor }

    @Published var surface: Surface? {
        didSet {
            if oldValue == .video, surface != .video,
               playback.isRoutedVideo,
               !handingVideoToPiP {
                playback.close()
            }
            if oldValue == .nowPlaying, surface != .nowPlaying {
                nowPlayingShowsLyrics = false
                if playback.isPlayingEmail { playback.close() }
            }
            if oldValue == .images, surface != .images { emailImage = nil }
        }
    }
    /// A full Now Playing presentation can move between its sheet and iPad column.
    @Published var nowPlayingShowsLyrics = false
    @Published var gallery: ImageGallery?
    @Published var quickLookURL: URL?
    @Published var emailDocument: EmailDocumentPreview?
    @Published private(set) var emailImage: (file: FileRef, preview: EmailPreviewFile, image: UIImage)?
    private var emailFetch: Task<Void, Never>?
    private var openingEmail: (file: FileRef, id: String)?
    @Published var fetching: FetchState?
    @Published var problem: ViewerProblem?
    @Published var copyPlan: TransferPlan?
    @Published var shareFile: ShareFile?
    @Published var infoFile: FileRef?
    @Published var fetchError: String?
    /// Window width; on iPad an opened file gets a third column at 1100 pt or more.
    @Published var availableWidth: CGFloat = 0
    @Published var regularWidth = false
    /// The open text or code file and its session. The session lives here so
    /// an unsaved draft survives moving between the column and full screen.
    @Published private(set) var editor: EditorFile?
    private(set) var editorSession: EditorSession?
    /// Asks the open editor to confirm closing its unsaved draft.
    @Published var editorCloseRequest = 0
    /// Counts editor closes, so the folder can show a saved file's new size.
    @Published private(set) var editorClosures = 0
    private var afterEditorClose: (() -> Void)?
    private var handingVideoToPiP = false

    let model: AppModel
    let playback: PlaybackController
    private let openedRoot = FileManager.default.temporaryDirectory.appendingPathComponent("Opened", isDirectory: true)
    private var queueChange: AnyCancellable?

    init(model: AppModel, playback: PlaybackController) {
        self.model = model
        self.playback = playback
        try? FileManager.default.removeItem(at: openedRoot)
        // When the queue moves between a video and an audio file, show the
        // matching player instead of keeping the previous one on screen.
        queueChange = playback.$index.dropFirst().receive(on: RunLoop.main).sink { [weak self] _ in
            MainActor.assumeIsolated { self?.followQueue() }
        }
    }

    private func followQueue() {
        guard surface == .video || surface == .nowPlaying else { return }
        guard playback.isActive else { surface = nil; return }
        let wanted: Surface = playback.isRoutedVideo ? .video : .nowPlaying
        if surface != wanted { surface = wanted }
    }

    // The inspector cannot keep the folder bar over its own column after a
    // folder push. On iPad use the design fallback: replace the file list.
    var columnMode: Bool { regularWidth }

    var frontHost: ViewerHost {
        guard !columnMode, let surface else { return .root }
        switch surface {
        case .video: return .video
        case .nowPlaying: return .nowPlaying
        case .images: return .images
        case .editor: return .editor
        }
    }

    func handOffVideoToPictureInPicture(_ presentation: VideoPlaybackPresentation) {
        guard surface == .video, playback.ownsVideoPresentation(presentation),
              presentation.pictureInPicture.phase == .floating else { return }
        handingVideoToPiP = true
        defer { handingVideoToPiP = false }
        surface = nil
    }

    var canRestorePictureInPicture: Bool {
        (surface == nil || surface == .video) && quickLookURL == nil && emailDocument == nil && problem == nil &&
            copyPlan == nil && shareFile == nil && infoFile == nil && fetching == nil && fetchError == nil
    }

    /// Shows a surface. Beside the folder, the list stays usable while the
    /// editor is open, so an unsaved draft is confirmed before it's replaced.
    func present(_ surface: Surface) {
        whenEditorReleased { self.surface = surface }
    }

    private func whenEditorReleased(_ action: @escaping () -> Void) {
        guard surface == .editor, editorSession?.isDirty == true else { action(); return }
        afterEditorClose = action
        editorCloseRequest += 1
    }

    /// The column was closed by the system; an unsaved draft asks first.
    func requestCloseColumn() {
        if surface == .editor, editorSession?.isDirty == true { editorCloseRequest += 1 } else { closeSurface() }
    }

    /// The folder of the file the viewer shows, if one is open.
    var openFolder: FolderRoute? {
        switch surface {
        case .video, .nowPlaying: playback.current.map { FolderRoute(location: $0.location, path: $0.directory) }
        case .images: (emailImage?.file ?? gallery.flatMap { $0.files.indices.contains($0.index) ? $0.files[$0.index] : nil })
            .map { FolderRoute(location: $0.location, path: $0.directory) }
        case .editor: editor.map { FolderRoute(location: $0.id.location, path: $0.id.directory) }
        case nil: nil
        }
    }

    /// A sidebar location was chosen. An open viewer closes first, so the
    /// sidebar and the pane agree; an unsaved draft asks before it goes, and
    /// `show` runs only once it has gone.
    func chooseLocation(_ location: LocationRef, show: @escaping ([FolderRoute]) -> Void) {
        endEmailFetch()
        emailDocument = nil
        let stack = Self.folderStack(choosing: location, openFolder: openFolder)
        guard surface != nil else { show(stack); return }
        if surface == .editor, editorSession?.isDirty == true {
            afterEditorClose = { show(stack) }
            editorCloseRequest += 1
        } else {
            closeSurface()
            show(stack)
        }
    }

    /// Home closes the viewer with the same unsaved-editor protection.
    func chooseHome(show: @escaping () -> Void) {
        endEmailFetch()
        emailDocument = nil
        guard surface != nil else { show(); return }
        if surface == .editor, editorSession?.isDirty == true {
            afterEditorClose = show
            editorCloseRequest += 1
        } else {
            closeSurface()
            show()
        }
    }

    /// The folders to show for a chosen location: its top level, or down to
    /// the open file's folder when the file is in that location.
    nonisolated static func folderStack(choosing location: LocationRef, openFolder: FolderRoute?) -> [FolderRoute] {
        guard let openFolder, openFolder.location == location else { return [] }
        var path = ""
        return openFolder.path.split(separator: "/").map { part in
            path = path.isEmpty ? String(part) : path + "/" + part
            return FolderRoute(location: location, path: path)
        }
    }

    /// The editor's Cancel: keep the draft and drop what was waiting on it.
    func keepEditorOpen() {
        afterEditorClose = nil
    }

    func open(_ item: EngineItem, location: LocationRef, directory: String, siblings: [EngineItem]) {
        whenEditorReleased { self.route(item, location: location, directory: directory, siblings: siblings) }
    }

    /// An opaque cache ID is not a FileRef or a writable location. Acquire
    /// before changing the player or its surface, so a stale row cannot
    /// disturb current playback or fall through to the original connection.
    func openOffline(_ id: UUID) throws {
        let lease = try model.offlinePlayback.acquire(id)
        whenEditorReleased {
            // A pending attachment must not replace this newer playback choice.
            self.endEmailFetch()
            self.emailDocument = nil
            self.playback.startOffline(lease)
            self.surface = self.playback.isRoutedVideo ? .video : .nowPlaying
        }
    }

    private func route(_ item: EngineItem, location: LocationRef, directory: String, siblings: [EngineItem]) {
        guard model.allowsFolderRoute(location), !model.isSampleFixture(location) else { return }
        let file = FileRef(item, location: location, directory: directory)
        endEmailFetch()
        if model.isEmail(location) { openEmail(file); return }
        if emailImage != nil { emailImage = nil }
        switch ViewerRouter.route(for: item.name) {
        case .video, .audio:
            let media = siblings.filter { !$0.isDir && ViewerRouter.isPlayable($0.name) }
            let files = media.map { FileRef($0, location: location, directory: directory) }
            let start = media.firstIndex { $0.name == item.name } ?? 0
            playback.start(files.isEmpty ? [file] : files, at: files.isEmpty ? 0 : start)
            surface = ViewerRouter.route(for: item.name) == .video ? .video : .nowPlaying
        case .image:
            let images = siblings.filter { !$0.isDir && ViewerRouter.route(for: $0.name) == .image }
            gallery = ImageGallery(
                files: images.map { FileRef($0, location: location, directory: directory) },
                index: images.firstIndex { $0.name == item.name } ?? 0
            )
            surface = .images
        case .quickLook:
            openDocument(file)
        case .editor:
            openEditor(file)
        case .unsupported:
            problem = ViewerProblem(file: file)
        }
    }

    /// Entry point for an explicit tap. The FileRef must contain the complete
    /// opaque handle and original display name, never a synthesized name path.
    func openEmail(_ file: FileRef, mimeType: String? = nil) {
        #if DEBUG
        guard EmailEngine.enabled else { return }
        whenEditorReleased { self.stageEmailPreview(file, mimeType: mimeType) }
        #endif
    }

    // Compile the fixture preview pipeline only where it is reachable.
    #if DEBUG
    private func stageEmailPreview(_ file: FileRef, mimeType: String?) {
        endEmailFetch()
        let route = ViewerRouter.emailRoute(for: file.name, mimeType: mimeType)
        guard model.isEmail(file.location), case .connection(let connectionID) = file.location,
              let handle = file.handle, EmailCopyAdapter.isExactHandle(handle), route != .unsupported else {
            problem = ViewerProblem(file: file)
            return
        }
        closeSurface()
        emailDocument = nil
        let id = UUID().uuidString
        openingEmail = (file, id)
        fetching = FetchState(id: id, name: file.name)
        emailFetch = Task { [weak self] in
            guard let self else { return }
            defer { if self.openingEmail?.id == id { self.finishEmailFetch() } }
            do {
                let preview = EmailPreviewFile(try await EmailEngine.materialize(connectionID: connectionID, route: handle, displayName: file.name))
                try Task.checkCancellation()
                guard self.openingEmail?.id == id else { return }
                guard preview.url.isFileURL, EmailCopyAdapter.isSafeLeaf(preview.url.lastPathComponent) else {
                    self.problem = ViewerProblem(file: file)
                    return
                }
                switch route {
                case .image:
                    let image = try await Task.detached { () -> UIImage? in
                        let data = try Data(contentsOf: preview.url, options: .mappedIfSafe)
                        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                              let type = CGImageSourceGetType(source) else { return nil }
                        let nativeRasterTypes: Set<String> = ["public.jpeg", "public.png", "public.heic", "public.heif",
                            "com.compuserve.gif", "public.tiff", "com.microsoft.bmp", "org.webmproject.webp"]
                        guard nativeRasterTypes.contains(type as String) else { return nil }
                        return ImageDecoding.downsample(data, maxPixel: 4096)
                    }.value
                    guard self.openingEmail?.id == id, !Task.isCancelled else { return }
                    guard let image else { self.problem = ViewerProblem(file: file); return }
                    self.emailImage = (file, preview, image)
                    self.surface = .images
                case .quickLook:
                    let safe = try await Task.detached { try Self.safeEmailDocument(preview) }.value
                    guard self.openingEmail?.id == id, !Task.isCancelled else { return }
                    guard safe, QLPreviewController.canPreview(preview.url as NSURL) else {
                        self.problem = ViewerProblem(file: file)
                        return
                    }
                    self.emailDocument = EmailDocumentPreview(file: file, preview: preview)
                case .audio, .video:
                    let safe = try await Task.detached { try Self.safeEmailMedia(preview) }.value
                    guard self.openingEmail?.id == id, !Task.isCancelled else { return }
                    guard safe else { self.problem = ViewerProblem(file: file); return }
                    self.playback.startEmail(file, preview: preview)
                    self.surface = route == .video ? .video : .nowPlaying
                default: break
                }
            } catch {
                guard self.openingEmail?.id == id, !Task.isCancelled else { return }
                self.fetchErrorName = file.name
                self.fetchError = PlaybackText.readMessage(code: (error as? EngineFailure)?.code ?? "other")
            }
        }
    }

    // Reject disguised playlists and other text or container types before
    // handing the local asset to AVFoundation. The player also forbids asset
    // references; a header alone isn't a full validation of the container.
    nonisolated private static func safeEmailMedia(_ preview: EmailPreviewFile) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: preview.url)
        defer { try? handle.close() }
        let bytes = Array(try handle.read(upToCount: 12) ?? Data())
        func tag(_ value: String, at offset: Int = 0) -> Bool { bytes.dropFirst(offset).starts(with: value.utf8) }
        let sync = bytes.count >= 2 && bytes[0] == 0xff && bytes[1] & 0xe0 == 0xe0
        switch preview.url.pathExtension.lowercased() {
        case "mov", "m4v", "m4a", "m4b", "mp4", "3gp":
            return ["ftyp", "wide", "free", "moov", "mdat", "skip"].contains { tag($0, at: 4) }
        case "mp3", "aac": return tag("ID3") || sync
        case "flac": return tag("fLaC") || tag("ID3")
        case "wav": return (tag("RIFF") || tag("RF64")) && tag("WAVE", at: 8)
        case "aif", "aiff": return tag("FORM") && (tag("AIFF", at: 8) || tag("AIFC", at: 8))
        case "caf": return tag("caff")
        default: return false
        }
    }

    nonisolated private static func safeEmailDocument(_ preview: EmailPreviewFile) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: preview.url)
        defer { try? handle.close() }
        switch preview.url.pathExtension.lowercased() {
        case "pdf":
            return try handle.read(upToCount: 5) == Data("%PDF-".utf8)
        case "txt":
            // Keep text as plain UTF-8, not a mismatched binary or markup
            // payload that a preview provider might otherwise sniff.
            let maxTextBytes = 4 * 1024 * 1024
            guard preview.staged.size <= Int64(maxTextBytes) else { return false }
            let bytes = try handle.read(upToCount: maxTextBytes + 1) ?? Data()
            guard let text = String(data: bytes, encoding: .utf8), bytes.count <= maxTextBytes else { return false }
            let leading = text.drop(while: { $0.isWhitespace || $0 == "\u{FEFF}" })
            return !leading.hasPrefix("<") && !leading.hasPrefix("%PDF-")
                && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) && ![9, 10, 12, 13].contains($0.value) }
        default: return false
        }
    }

    #endif

    private func finishEmailFetch() {
        if fetching?.id == openingEmail?.id { fetching = nil }
        openingEmail = nil
        emailFetch = nil
    }

    private func endEmailFetch() {
        guard openingEmail != nil else { return }
        emailFetch?.cancel()
        finishEmailFetch()
    }

    /// Starts the folder's playable files from the first one.
    func playFolder(_ items: [EngineItem], location: LocationRef, directory: String) {
        guard model.allowsFolderRoute(location), !model.isEmail(location), !model.isSampleFixture(location) else { return }
        let files = items.filter { !$0.isDir && ViewerRouter.isPlayable($0.name) }.map { FileRef($0, location: location, directory: directory) }
        guard let first = files.first else { return }
        whenEditorReleased {
            self.playback.start(files, at: 0)
            self.surface = ViewerRouter.route(for: first.name) == .video ? .video : .nowPlaying
        }
    }

    /// Text and code files open in the editor.
    func openEditor(_ file: FileRef) {
        guard model.allowsFolderRoute(file.location), !model.isEmail(file.location), !model.isSampleFixture(file.location) else { return }
        let id = EditorDocumentID(location: file.location, path: file.path)
        if surface == .editor, editor?.id == id { return }
        var io: TextFileIO = EngineTextFileIO(model: model)
        #if DEBUG
        io = EditorFixtures.textIO(io)
        #endif
        let session = EditorSession(id: id, io: io)
        editorSession = session
        editor = EditorFile(id: id)
        surface = .editor
        Task {
            await session.open(id)
            #if DEBUG
            EditorFixtures.changeAfterOpenIfRequested(session.id, model: model)
            #endif
        }
    }

    func openDocument(_ file: FileRef) {
        guard model.allowsFolderRoute(file.location), !model.isSampleFixture(file.location) else { return }
        if model.isEmail(file.location) { openEmail(file); return }
        Task {
            guard let url = await localCopy(of: file) else { return }
            if QLPreviewController.canPreview(url as NSURL) {
                quickLookURL = url
            } else {
                problem = ViewerProblem(file: file)
            }
        }
    }

    func share(_ file: FileRef) {
        guard model.allowsFolderRoute(file.location), !model.isSampleFixture(file.location) else { return }
        if model.isEmail(file.location) {
            let preview = playback.emailPreview(for: file)
                ?? emailImage.flatMap { $0.file.id == file.id ? $0.preview : nil }
            if let preview { shareFile = ShareFile(url: preview.url, emailPreview: preview, emailSource: file.location) }
            return
        }
        Task {
            if let url = await localCopy(of: file) { shareFile = ShareFile(url: url) }
        }
    }

    func copy(_ file: FileRef) {
        copyPlan = copyPlan(for: file)
    }

    func copyPlan(for file: FileRef) -> TransferPlan? {
        guard model.allowsFolderRoute(file.location), !model.isSampleFixture(file.location) else { return nil }
        var plan = TransferPlan(action: "copy", name: file.name, source: file.location, sourceDirectory: file.directory)
        if model.isEmail(file.location) {
            guard let handle = file.handle, EmailCopyAdapter.isExactHandle(handle), EmailCopyAdapter.isSafeLeaf(file.name) else { return nil }
            plan.sourcePaths[file.name] = handle
        }
        return plan
    }

    /// Viewer FileRefs have no Telegram listing permission/session provenance.
    /// Leave that source to the chat or topic's exact-message download action.
    func canDownload(from location: LocationRef) -> Bool {
        !model.isTelegram(location) && model.canDownload(source: location)
    }

    func download(_ file: FileRef) {
        guard canDownload(from: file.location) else { return }
        copyPlan = TransferPlan(action: "copy", name: file.name, source: file.location,
                                sourceDirectory: file.directory, intent: .download)
    }

    func closeVideo(for id: UUID) {
        guard playback.itemID == id else { return }
        playback.close()
        if surface == .video { surface = nil }
    }

    func closeSurface() {
        endEmailFetch()
        if surface == .video { closeVideo(for: playback.itemID); return }
        if surface == .images { gallery = nil }
        if surface == .editor {
            editor = nil
            editorSession = nil
            editorClosures += 1
        }
        surface = nil
        if let next = afterEditorClose {
            afterEditorClose = nil
            next()
        }
    }

    /// Invalidates private viewer state after an Email connection edit or removal.
    /// No durable destination copies are touched.
    func closeEmail(connectionID: UUID) { forget(.connection(connectionID)) }

    /// The location is going away: drop viewer state that refers to it.
    func forget(_ location: LocationRef) {
        if openingEmail?.file.location == location { endEmailFetch() }
        if shareFile?.emailSource == location { shareFile = nil }
        if emailDocument?.file.location == location { emailDocument = nil }
        if emailImage?.file.location == location { closeSurface() }
        if playback.queue.contains(where: { $0.location == location }) {
            playback.close()
            if surface == .video || surface == .nowPlaying { surface = nil }
        }
        if gallery?.files.contains(where: { $0.location == location }) == true {
            gallery = nil
            if surface == .images { surface = nil }
        }
        if editor?.id.location == location {
            editor = nil
            editorSession = nil
            afterEditorClose = nil
            editorClosures += 1
            if surface == .editor { surface = nil }
        }
        if problem?.file.location == location { problem = nil }
        if infoFile?.location == location { infoFile = nil }
        if copyPlan?.source == location { copyPlan = nil }
    }

    func cancelFetch() {
        if openingEmail != nil { endEmailFetch(); return }
        guard let id = fetching?.id else { return }
        Task { _ = try? await EngineClient.call(EngineRequest(op: "transferCancel", id: id)) }
    }

    /// A local URL for the file: the file itself when it's on this device,
    /// otherwise a temporary copy fetched with progress.
    func localCopy(of file: FileRef) async -> URL? {
        guard model.allowsFolderRoute(file.location), !model.isEmail(file.location), !model.isSampleFixture(file.location) else { return nil }
        do {
            let spec = try model.spec(for: file.location, directory: file.directory)
            if spec.kind == "local" {
                return URL(fileURLWithPath: spec.root, isDirectory: true).appendingPathComponent(file.name)
            }
            let folder = openedRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let started = try await EngineClient.call(EngineRequest(
                op: "transferStart", action: "copy", src: spec, dst: EngineSpec(kind: "local", root: folder.path),
                srcPath: file.name, dstPath: file.name, replace: false
            ))
            guard let id = started.data?.id else { throw EngineFailure(code: "other", message: "", data: nil) }
            fetching = FetchState(id: id, name: file.name, total: file.size)
            defer { fetching = nil }
            while true {
                let data = try await EngineClient.call(EngineRequest(op: "transferStatus", id: id)).data
                fetching?.bytes = data?.bytes ?? 0
                if data?.hasTotal == true { fetching?.total = data?.total }
                switch data?.state {
                case "completed": return folder.appendingPathComponent(file.name)
                case "canceled": return nil
                case "failed": throw EngineFailure(code: data?.code ?? "other", message: "", data: nil)
                default: try await Task.sleep(for: .milliseconds(150))
                }
            }
        } catch {
            fetchError = PlaybackText.readMessage(code: (error as? EngineFailure)?.code ?? "other")
            fetchErrorName = file.name
            return nil
        }
    }

    @Published var fetchErrorName = ""
}

// MARK: - Presentation

extension View {
    /// Presents viewers over the browser. Apply once, at the root.
    func viewerRoot() -> some View { modifier(ViewerRootModifier()) }

    /// Share, Download…, Copy To…, Get Info and fetch progress for the frontmost viewer.
    func viewerActions(_ host: ViewerHost) -> some View { modifier(ViewerActionsModifier(host: host)) }
}

private struct ViewerRootModifier: ViewModifier {
    @EnvironmentObject private var viewer: ViewerCenter

    private func cover(_ surface: ViewerCenter.Surface) -> Binding<Bool> {
        let videoID = viewer.playback.itemID
        return Binding(
            get: { !viewer.columnMode && viewer.surface == surface },
            set: {
                guard !$0, viewer.surface == surface, !viewer.columnMode else { return }
                if surface == .video {
                    // AVKit may dismiss its native full-screen UI as PiP starts.
                    if viewer.playback.videoPresentation?.pictureInPicture.isContinuing != true {
                        viewer.closeVideo(for: videoID)
                    }
                } else {
                    viewer.closeSurface()
                }
            }
        )
    }

    private var nowPlaying: Binding<Bool> {
        Binding(
            get: { !viewer.columnMode && viewer.surface == .nowPlaying },
            // Ordinary audio minimizes. Leaving Email Now Playing closes its private staged file.
            set: { if !$0 && viewer.surface == .nowPlaying && !viewer.columnMode { viewer.surface = nil } }
        )
    }

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewer.availableWidth = $0 }
            .fullScreenCover(isPresented: cover(.video)) { VideoViewerScreen(presented: true) }
            .fullScreenCover(isPresented: cover(.images)) { ViewerImages() }
            .fullScreenCover(isPresented: cover(.editor)) { EditorViewerScreen() }
            .sheet(isPresented: nowPlaying) { NowPlayingView() }
            .quickLookPreview($viewer.quickLookURL)
            .sheet(item: $viewer.emailDocument) { document in EmailDocumentScreen(document: document) }
            .alert(
                Text("Can't Open “\(viewer.problem?.file.name ?? "")”"),
                isPresented: Binding(get: { viewer.problem != nil }, set: { if !$0 { viewer.problem = nil } }),
                presenting: viewer.problem
            ) { problem in
                if !viewer.model.isEmail(problem.file.location) {
                    Button("Share") { viewer.share(problem.file) }
                }
                if viewer.canDownload(from: problem.file.location) {
                    Button("Download…") { viewer.download(problem.file) }
                }
                if viewer.copyPlan(for: problem.file) != nil {
                    Button("Copy To…") { viewer.copy(problem.file) }
                }
                Button("Cancel", role: .cancel) { }
            } message: { _ in
                Text("Wharf can't open this file type.")
            }
            .viewerActions(.root)
    }
}

private struct ViewerActionsModifier: ViewModifier {
    @EnvironmentObject private var viewer: ViewerCenter
    @EnvironmentObject private var model: AppModel
    let host: ViewerHost

    private var active: Bool { viewer.frontHost == host }
    // The root covers browser and column actions. A compact viewer presents
    // its own admission error so the user needn't leave the player to see it.
    private var cacheIssuePresented: Binding<Bool> {
        Binding(get: { active && host != .root && model.offlineCacheIssue != nil },
                set: { if !$0 && active { model.offlineCacheIssue = nil } })
    }

    private func binding<T>(_ keyPath: ReferenceWritableKeyPath<ViewerCenter, T?>) -> Binding<T?> {
        Binding(
            get: { active ? viewer[keyPath: keyPath] : nil },
            set: { if active { viewer[keyPath: keyPath] = $0 } }
        )
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: binding(\.copyPlan)) { plan in DestinationPicker(plan: plan) }
            .sheet(item: binding(\.shareFile)) { file in
                ActivityView(items: [file.url], emailPreview: file.emailPreview).ignoresSafeArea()
            }
            .sheet(item: binding(\.infoFile)) { file in FileInfoView(file: file) }
            .alert(
                "Couldn't Read “\(viewer.fetchErrorName)”",
                isPresented: Binding(get: { active && viewer.fetchError != nil }, set: { if !$0 { viewer.fetchError = nil } })
            ) {
                Button("OK", role: .cancel) { }
            } message: {
                Text(viewer.fetchError ?? "")
            }
            .background {
                if host != .root {
                    Color.clear
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .alert(Text(verbatim: model.offlineCacheIssue?.title ?? ""),
                               isPresented: cacheIssuePresented, presenting: model.offlineCacheIssue) { _ in
                            Button("OK", role: .cancel) { model.offlineCacheIssue = nil }
                        } message: { issue in
                            Text(verbatim: issue.message)
                        }
                }
            }
            .overlay {
                if active, let fetch = viewer.fetching {
                    FetchProgressView(fetch: fetch) { viewer.cancelFetch() }
                }
            }
    }
}

private struct FetchProgressView: View {
    let fetch: FetchState
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text("Opening “\(fetch.name)”…").font(.headline).multilineTextAlignment(.center)
            if let total = fetch.total, total > 0 {
                ProgressView(value: Double(min(fetch.bytes, total)), total: Double(total))
                Text("\(FileText.bytes(fetch.bytes)) of \(FileText.bytes(total))").font(.footnote).foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
            Button("Cancel", role: .cancel, action: cancel).frame(minHeight: 44)
        }
        .padding(20)
        .frame(maxWidth: 320)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .accessibilityElement(children: .contain)
    }
}

struct FileInfoView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    let file: FileRef

    var body: some View {
        NavigationStack {
            Form {
                LabeledContent("Name", value: file.name)
                LabeledContent("Kind", value: (file.name as NSString).pathExtension.uppercased())
                if let size = file.size { LabeledContent("Size", value: FileText.bytes(size)) }
                LabeledContent("Location", value: model.title(for: file.location))
                LabeledContent("Path", value: file.path)
            }
            .navigationTitle("Get Info")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    var emailPreview: EmailPreviewFile?

    func makeCoordinator() -> EmailPreviewFile? { emailPreview }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// A viewer replacing the iPad file list. Each owns its own navigation bar.
struct ViewerColumn: View {
    @EnvironmentObject private var viewer: ViewerCenter

    var body: some View {
        switch viewer.surface {
        case .video: VideoViewerScreen(presented: false)
        case .nowPlaying: NowPlayingView()
        case .images: ViewerImages()
        case .editor: EditorViewerScreen()
        case nil: EmptyView()
        }
    }
}

/// Use the same native zoom and action chrome as ordinary images without
/// resolving a staged file as a new browser location or queuing its siblings.
private struct ViewerImages: View {
    @EnvironmentObject private var viewer: ViewerCenter

    var body: some View {
        if let image = viewer.emailImage {
            ViewerChrome(title: image.file.name, inColumn: false) {
                viewer.closeSurface()
            } actions: {
                FileActionsMenu(file: image.file)
            } content: {
                ZoomableImage(image: image.image).accessibilityLabel(image.file.name)
            }
            .viewerActions(.images)
        } else {
            ImageViewerScreen()
        }
    }
}

private struct EmailDocumentScreen: View {
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.dismiss) private var dismiss
    @State private var plan: TransferPlan?
    let document: EmailDocumentPreview

    var body: some View {
        ViewerChrome(title: document.file.name, inColumn: false) {
            dismiss()
        } actions: {
            Button("Copy To…", systemImage: "doc.on.doc") { plan = viewer.copyPlan(for: document.file) }
        } content: {
            EmailQuickLook(preview: document.preview)
        }
        .sheet(item: $plan) { plan in DestinationPicker(plan: plan) }
    }
}

private struct EmailQuickLook: UIViewControllerRepresentable {
    let preview: EmailPreviewFile

    final class Coordinator: NSObject, QLPreviewControllerDataSource, @preconcurrency QLPreviewControllerDelegate {
        let preview: EmailPreviewFile
        init(preview: EmailPreviewFile) { self.preview = preview }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem { preview.url as NSURL }
        func previewController(_ controller: QLPreviewController, editingModeFor previewItem: any QLPreviewItem) -> QLPreviewItemEditingMode { .disabled }
        func previewController(_ controller: QLPreviewController, shouldOpen url: URL, for item: any QLPreviewItem) -> Bool { false }
    }

    func makeCoordinator() -> Coordinator { Coordinator(preview: preview) }
    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        return controller
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
}
