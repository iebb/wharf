import Combine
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

struct ShareFile: Identifiable {
    let id = UUID()
    let url: URL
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
            if oldValue == .nowPlaying, surface != .nowPlaying, nowPlayingShowsLyrics {
                nowPlayingShowsLyrics = false
            }
        }
    }
    /// A full Now Playing presentation can move between its sheet and iPad column.
    @Published var nowPlayingShowsLyrics = false
    @Published var gallery: ImageGallery?
    @Published var quickLookURL: URL?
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
        (surface == nil || surface == .video) && quickLookURL == nil && problem == nil &&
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
        case .images: gallery.flatMap { $0.files.indices.contains($0.index) ? $0.files[$0.index] : nil }
            .map { FolderRoute(location: $0.location, path: $0.directory) }
        case .editor: editor.map { FolderRoute(location: $0.id.location, path: $0.id.directory) }
        case nil: nil
        }
    }

    /// A sidebar location was chosen. An open viewer closes first, so the
    /// sidebar and the pane agree; an unsaved draft asks before it goes, and
    /// `show` runs only once it has gone.
    func chooseLocation(_ location: LocationRef, show: @escaping ([FolderRoute]) -> Void) {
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
            self.playback.startOffline(lease)
            self.surface = self.playback.isRoutedVideo ? .video : .nowPlaying
        }
    }

    private func route(_ item: EngineItem, location: LocationRef, directory: String, siblings: [EngineItem]) {
        let file = FileRef(item, location: location, directory: directory)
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

    /// Starts the folder's playable files from the first one.
    func playFolder(_ items: [EngineItem], location: LocationRef, directory: String) {
        let files = items.filter { !$0.isDir && ViewerRouter.isPlayable($0.name) }.map { FileRef($0, location: location, directory: directory) }
        guard let first = files.first else { return }
        whenEditorReleased {
            self.playback.start(files, at: 0)
            self.surface = ViewerRouter.route(for: first.name) == .video ? .video : .nowPlaying
        }
    }

    /// Text and code files open in the editor.
    func openEditor(_ file: FileRef) {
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
        Task {
            if let url = await localCopy(of: file) { shareFile = ShareFile(url: url) }
        }
    }

    func copy(_ file: FileRef) {
        copyPlan = TransferPlan(action: "copy", name: file.name, source: file.location, sourceDirectory: file.directory)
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

    /// The location is going away (Telegram sign-out): stop playback queued
    /// from it and drop any viewer state that would read from it again.
    func forget(_ location: LocationRef) {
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
        guard let id = fetching?.id else { return }
        Task { _ = try? await EngineClient.call(EngineRequest(op: "transferCancel", id: id)) }
    }

    /// A local URL for the file: the file itself when it's on this device,
    /// otherwise a temporary copy fetched with progress.
    func localCopy(of file: FileRef) async -> URL? {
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
            // Swiping the sheet down minimizes to the mini-player.
            set: { if !$0 && viewer.surface == .nowPlaying && !viewer.columnMode { viewer.surface = nil } }
        )
    }

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewer.availableWidth = $0 }
            .fullScreenCover(isPresented: cover(.video)) { VideoViewerScreen(presented: true) }
            .fullScreenCover(isPresented: cover(.images)) { ImageViewerScreen() }
            .fullScreenCover(isPresented: cover(.editor)) { EditorViewerScreen() }
            .sheet(isPresented: nowPlaying) { NowPlayingView() }
            .quickLookPreview($viewer.quickLookURL)
            .alert(
                Text("Can't Open “\(viewer.problem?.file.name ?? "")”"),
                isPresented: Binding(get: { viewer.problem != nil }, set: { if !$0 { viewer.problem = nil } }),
                presenting: viewer.problem
            ) { problem in
                Button("Share") { viewer.share(problem.file) }
                if viewer.canDownload(from: problem.file.location) {
                    Button("Download…") { viewer.download(problem.file) }
                }
                Button("Copy To…") { viewer.copy(problem.file) }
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
            .sheet(item: binding(\.shareFile)) { file in ActivityView(items: [file.url]).ignoresSafeArea() }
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
        case .images: ImageViewerScreen()
        case .editor: EditorViewerScreen()
        case nil: EmptyView()
        }
    }
}
