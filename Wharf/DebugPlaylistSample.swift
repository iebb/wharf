#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import CryptoKit
import SwiftUI
import WharfTelegram

/// One isolated installation per UI test. A second launch uses the same files
/// and owner, but no listing, queue, player or in-memory rendition survives.
struct DebugPlaylistSample: Sendable {
    private enum Mode: String, Sendable { case playing, paused, music, cached }

    static let launch: Self? = {
        let environment = ProcessInfo.processInfo.environment
        guard let mode = environment["WHARF_SAMPLE_PLAYLIST"].flatMap(Mode.init(rawValue:)),
              let key = environment["WHARF_SAMPLE_PLAYLIST_ROOT"], let id = UUID(uuidString: key) else { return nil }
        return Self(id: id, mode: mode)
    }()

    private let id: UUID
    private let mode: Mode
    private var root: URL { URL.temporaryDirectory.appending(path: "PlaylistSamples/\(id.uuidString)", directoryHint: .isDirectory) }
    private static let artist = "Quay Lines"
    private static let folder = TelegramFolder(peer: TelegramPeer(kind: .basicGroup, id: 9))
    private static let first = Message(id: 1, title: "Lantern Row", seconds: 150, allowed: true)
    private static let next = Message(id: 2, title: "Crosswind", seconds: 135, allowed: false)

    static func isolatedPlayer() -> Self { Self(id: UUID(), mode: .playing) }

    func discard() {
        try? FileManager.default.removeItem(at: root)
        UserDefaults.standard.removePersistentDomain(forName: "PlaylistSamples.\(id.uuidString)")
    }

    @MainActor func model() -> AppModel {
        let model = AppModel(isolatedRoot: root)
        model.connections = [Connection(id: id, name: "Telegram", service: .telegram, address: "", port: nil, user: "42",
                                        share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")]
        if let defaults = UserDefaults(suiteName: "PlaylistSamples.\(id.uuidString)") {
            model.offlinePlayback = OfflinePlaybackStore(root: root.appending(path: "Cache"), defaults: defaults)
            model.offlinePlayback.setLimit(mode == .cached ? OfflinePlaybackStore.defaultLimit : 0)
        }
        return model
    }

    /// Emit the same identity for a listing and an independent open. Even on
    /// a cold replay, resolve only the pinned route, never a title or filename.
    private struct Message: Sendable {
        let id: Int32
        let title: String
        let seconds: Int
        let allowed: Bool
        let token = UUID()
        var name: String { title + ".m4a" }

        func item(in root: URL, session: TelegramBrowseSession) throws -> EngineItem {
            let url = root.appending(path: name)
            guard let version = DownloadDestination.version(at: url), version.size > 0 else { throw CocoaError(.fileReadUnknown) }
            let stamp = version.identity
            let revision = PlayedMusicPolicy.fingerprint([String(stamp.device), String(stamp.inode), String(stamp.changedSeconds),
                                                         String(stamp.changedNanoseconds), String(version.size)])
            let directory = try TelegramRoute.folder(folder).component()
            let media = TelegramMediaID(folder: folder, messageID: id, attachment: "document:\(100 + id)")
            let route = TelegramRoute.media(media)
            let binding = TelegramMusicBinding(session: session, directory: directory, handle: try route.component(),
                                               revision: revision, token: token, isCurrent: { DownloadDestination.version(at: url) == version })
            let audio = EngineAudioMetadata(title: title, artist: artist, duration: Double(seconds), artworkKey: nil,
                                            revisionKey: revision, binding: binding, allowsPlaylist: allowed)
            return EngineItem(name: name, path: try route.appending(to: directory), isDir: false, size: version.size, hasSize: true, audio: audio)
        }
    }

    @MainActor func playback(model: AppModel) -> PlaybackController {
        let session = model.telegramBrowseSession(.connection(id))
        return PlaybackController(model: model, telegramNetwork: .metered, telegramCoverFetch: { _, _, _, _, _ in nil },
                                  telegramOpen: { [root] spec, handle, login, expected in
            guard spec.kind == "telegram", login == session, spec.user == login.connection.uuidString,
                  let messageID = try TelegramRoute.decode(handle)?.media?.messageID,
                  let message = [Self.first, Self.next].first(where: { $0.id == messageID }) else { throw CancellationError() }
            let item = try message.item(in: root, session: login)
            guard let audio = item.audio, audio.matches(session: login, directory: spec.root, handle: handle),
                  expected == nil || expected == audio else { throw CancellationError() }
            return StreamSession(id: "telegram-stream-" + UUID().uuidString, url: root.appending(path: item.name),
                                 size: item.size, seekable: true, openedAudio: audio)
        })
    }

    @MainActor func open(viewer: ViewerCenter) async throws {
        if mode == .cached { return try await seedCache(in: viewer.model) }
        guard mode != .music else { return }
        let location = LocationRef.connection(id)
        let local = viewer.model.localRoot.appending(path: Self.first.name)
        try await Self.tone(Self.first, at: root.appending(path: Self.first.name), frequency: 330)
        try await Self.tone(Self.next, at: root.appending(path: Self.next.name), frequency: 392)
        // Same name, title and artist, but audibly and measurably different.
        try await Self.tone(Self.first, at: local, frequency: 440, seconds: 112)
        try Task.checkCancellation()
        guard let session = viewer.model.telegramBrowseSession(location), let version = DownloadDestination.version(at: local) else { return }
        let first = try Self.first.item(in: root, session: session)
        let next = try Self.next.item(in: root, session: session)
        viewer.open(first, location: location, directory: try TelegramRoute.folder(Self.folder).component(), siblings: [first, next])
        guard viewer.surface == .nowPlaying else { return }
        viewer.playback.addToQueue(FileRef(location: .local, directory: "", name: Self.first.name, size: version.size))
        if mode == .paused { viewer.playback.pause() }
    }

    /// Three generated tones, newest (the non-match) first in the real store.
    /// Two copies share a filename and title, but not their artist or duration.
    @MainActor private func seedCache(in model: AppModel) async throws {
        guard let owner = model.musicOwner(id, create: true) else { throw OfflinePlaybackStoreError.storageUnavailable }
        let store = model.offlinePlayback
        let tracks = [(Self.first.title, Self.artist, 42, 330.0),
                      (Self.first.title, "Saltmarsh", 24, 440.0),
                      (Self.next.title, "The Moorings", 18, 392.0)]
        for (index, track) in tracks.enumerated() {
            let (title, artist, seconds, frequency) = track
            let message = Message(id: Int32(index + 1), title: title, seconds: seconds, allowed: true)
            let scope = PlayedMusicPolicy.telegramScope(owner: owner, peer: Self.folder.peer, recording: String(message.id))
            let ticket = try store.begin(name: message.name, mediaKind: .audio, scope: scope,
                                         revision: PlayedMusicPolicy.fingerprint([scope]), expectedBytes: nil, stageExtension: "m4a")
            defer { store.abort(ticket.id) }
            try await Self.tone(message, at: ticket.file, frequency: frequency, artist: artist)
            let tags = SongMetadata(title: title, artist: artist)
            guard let info = await MusicPayload.inspectAudio(at: ticket.file, observed: tags) else {
                throw OfflinePlaybackStoreError.invalidPayload
            }
            let bytes = try Data(contentsOf: ticket.file)
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            _ = try store.finish(ticket.id, verifiedBytes: Int64(bytes.count), contentDigest: digest, musicInfo: info)
        }
    }

    private static func tone(_ message: Message, at url: URL, frequency: Double, seconds: Int? = nil,
                             artist: String = DebugPlaylistSample.artist) async throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = message.title as NSString
        let performer = AVMutableMetadataItem()
        performer.identifier = .commonIdentifierArtist
        performer.value = artist as NSString
        let lyrics = AVMutableMetadataItem()
        lyrics.identifier = .iTunesMetadataLyrics
        lyrics.value = "[00:00.00]Lights along the water\n[00:08.00]The last ferry home" as NSString
        let art = AVMutableMetadataItem()
        art.identifier = .iTunesMetadataCoverArt
        art.dataType = kCMMetadataBaseDataType_JPEG as String
        art.value = DebugMediaFixtures.albumArt(title: message.title, hue: message.id == 2 ? 0.55 : (seconds == nil ? 0.65 : 0.08)) as NSData
        try await DebugMediaFixtures.writeAudio(to: url, seconds: seconds ?? message.seconds, frequency: frequency,
                                                tags: [title, performer, lyrics, art])
    }
}

/// Host the real Music library and player without Home, Share Inbox processing
/// or a connection browser. The sample never authors history or playlists.
struct DebugPlaylistRoot: View {
    let sample: DebugPlaylistSample
    @EnvironmentObject private var viewer: ViewerCenter
    @AppStorage("appearance") private var appearance = "light"
    @State private var path: [FolderRoute] = []
    @State private var playerReturn: UUID?
    @State private var query = ""
    @State private var started = false

    var body: some View {
        NavigationStack(path: $path) {
            MediaLibraryView(library: .music, playerReturn: $playerReturn, query: $query) { route in
                if route.location == .local { path.append(route) }
            }
            .navigationDestination(for: FolderRoute.self) { route in
                FolderView(location: route.location, path: route.path, libraryKind: .music)
            }
        }
        .tint(WharfColor.accent)
        .preferredColorScheme(appearance == "dark" ? .dark : .light)
        .viewerRoot()
        .background { MediaLibraryPrivacy(libraryVisible: true) }
        .task {
            guard !started else { return }
            started = true
            try? await sample.open(viewer: viewer)
        }
    }
}
#endif
