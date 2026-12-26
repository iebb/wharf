import Foundation
import WharfTelegram

struct LocalPlaylist: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var tracks: [LocalPlaylistTrack]
}

/// A message route contains a peer access hash. Never encode that route (or a
/// FileRef, player URL, account profile or rendition token) into a playlist.
private struct PlaylistMessage: Codable, Equatable, Sendable {
    let connection: UUID
    let owner: String
    let kind: TelegramPeer.Kind
    /// Zero means Saved Messages. Resolve it only inside the verified login.
    let peer: Int64
    let topic: Int32?
    let message: Int32
    let document: Int64
    let revision: String
    let size: Int64

    private static func ownerKey(_ login: TelegramBrowseSession) -> String {
        PlayedMusicPolicy.fingerprint(["playlist-owner", login.connection.uuidString, login.account])
    }

    init?(file: FileRef, audio: EngineAudioMetadata, login: TelegramBrowseSession) {
        guard file.location == .connection(login.connection), file.telegramSource != nil,
              audio.allowsPlaylist, audio.matches(session: login, directory: file.directory, handle: file.openPath),
              let revision = audio.revisionKey, let size = file.size,
              let media = try? TelegramRoute.decode(file.openPath)?.media, media.folder.peer.id > 0,
              let document = Int64(media.attachment.dropFirst("document:".count)),
              media.attachment == "document:\(document)" else { return nil }
        connection = login.connection
        owner = Self.ownerKey(login)
        kind = media.folder.peer.kind
        peer = media.folder.peer.kind == .user && media.folder.peer.id == login.ownerID ? 0 : media.folder.peer.id
        topic = media.folder.topicID
        message = media.messageID
        self.document = document
        self.revision = PlayedMusicPolicy.fingerprint([revision])
        self.size = size
        guard valid else { return nil }
    }

    var valid: Bool {
        (peer > 0 || (kind == .user && peer == 0)) && message > 0 && (topic ?? 1) > 0 && document != 0 && size > 0 &&
            [owner, revision].allSatisfy { $0.utf8.count == 64 && $0.allSatisfy(\.isHexDigit) }
    }

    func matches(_ login: TelegramBrowseSession?) -> Bool {
        guard let login, login.connection == connection, login.ownerID != nil else { return false }
        return Self.ownerKey(login) == owner
    }

    func sameRecording(as other: Self) -> Bool {
        // A topic and the parent chat can both list the very same message.
        owner == other.owner && kind == other.kind && peer == other.peer && message == other.message
            && document == other.document && revision == other.revision
    }

    @MainActor private func peerID(in model: AppModel) -> Int64? {
        guard let login = model.telegramBrowseSession(.connection(connection)), matches(login) else { return nil }
        return peer == 0 ? login.ownerID : peer
    }

    @MainActor func chat(in model: AppModel) -> TelegramChat? {
        guard let id = peerID(in: model) else { return nil }
        let key = TelegramCache.peerKey(TelegramPeer(kind: kind, id: id))
        return model.telegramCache.chats[TelegramCache.key(connection, key)]
    }

    /// Reconstruct only the pinned ID. Ordinary messages are fetched by ID;
    /// channels additionally require a peer from this login's chat listing.
    @MainActor func file(named name: String, in model: AppModel) -> FileRef? {
        let known = chat(in: model)
        guard let id = peerID(in: model), known?.isProtected != true, kind != .channel || known != nil else { return nil }
        let current = known?.peer ?? TelegramPeer(kind: kind, id: id)
        guard current.kind == kind, current.id == id else { return nil }
        let folder = TelegramFolder(peer: current, topicID: topic)
        let media = TelegramMediaID(folder: folder, messageID: message, attachment: "document:\(document)")
        guard let directory = try? TelegramRoute.folder(folder).component(),
              let handle = try? TelegramRoute.media(media).component() else { return nil }
        return FileRef(location: .connection(connection), directory: directory, name: name, size: size, handle: handle)
    }
}

struct LocalPlaylistTrack: Identifiable, Codable, Equatable, Sendable {
    private enum Source: Codable, Equatable, Sendable {
        case local(directory: String, version: LocalTransferVersion)
        case telegram(PlaylistMessage)
    }

    private(set) var id: UUID
    let title: String
    let artist: String?
    let duration: Double?
    private let name: String
    private let source: Source
    // A still-open Add sheet must expire with the login or attachment. This
    // proof never crosses the persistence boundary or authorizes a replay.
    private var draftBinding: TelegramMusicBinding?
    private enum CodingKeys: String, CodingKey { case id, title, artist, duration, name, source }

    private static func label(_ value: String?) -> String? {
        guard let value = AudioTags.cleaned(value), value.utf8.count <= 1024,
              !value.contains("://"), !value.hasPrefix("/"), !value.contains("tg1-"),
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return value
    }

    private init?(id: UUID, name: String, title: String?, artist: String?, duration: Double?, source: Source) {
        self.id = id
        self.name = name
        self.title = MusicTitle.display(metadata: Self.label(title), filename: name)
        self.artist = Self.label(artist)
        self.duration = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        self.source = source
        guard valid else { return nil }
    }

    init?(history: MediaHistoryEntry) {
        guard history.kind == .music else { return nil }
        self.init(id: history.id, name: history.file.name, title: history.title == history.file.name ? nil : history.title,
                  artist: history.artist, duration: history.duration,
                  source: .local(directory: history.file.directory, version: history.version))
    }

    init?(id: UUID, local file: FileRef, version: LocalTransferVersion, title: String?, artist: String?, duration: Double? = nil) {
        guard HistoryFile.kind(file) == .music, file.audio == nil, file.musicScope == nil else { return nil }
        self.init(id: id, name: file.name, title: title, artist: artist, duration: duration,
                  source: .local(directory: file.directory, version: version))
    }

    @MainActor init?(id: UUID, telegram file: FileRef, audio: EngineAudioMetadata, model: AppModel,
                     title: String? = nil, artist: String? = nil, duration: Double? = nil) {
        guard let login = model.telegramBrowseSession(file.location),
              let message = PlaylistMessage(file: file, audio: audio, login: login),
              message.chat(in: model)?.isProtected != true else { return nil }
        let presentation = TelegramTrackPresentation(filename: file.name, listing: audio)
        let presented = model.musicViewer?.playback.musicPresentation(for: file)
        self.init(id: id, name: file.name, title: Self.label(title) ?? Self.label(presented?.title) ?? presentation.title,
                  artist: Self.label(artist) ?? Self.label(presented?.artist) ?? presentation.artist,
                  duration: duration ?? presented?.duration ?? audio.duration, source: .telegram(message))
        draftBinding = audio.binding
    }

    var valid: Bool {
        guard Self.label(name) != nil, DownloadDestination.isComponent(name),
              ViewerRouter.audioExtensions.contains((name as NSString).pathExtension.lowercased()),
              Self.label(title) != nil, artist == nil || Self.label(artist) != nil else { return false }
        switch source {
        case .local(_, let version):
            guard let localFile else { return false }
            return version.size > 0 && HistoryFile.kind(localFile) == .music && !localFile.directory.contains("tg1-")
        case .telegram(let message): return message.valid
        }
    }

    var isTelegram: Bool { connection != nil }
    var connection: UUID? {
        if case .telegram(let message) = source { return message.connection }
        return nil
    }
    var localVersion: LocalTransferVersion? {
        if case .local(_, let version) = source { return version }
        return nil
    }
    private var localFile: FileRef? {
        guard case .local(let directory, let version) = source else { return nil }
        return FileRef(location: .local, directory: directory, name: name, size: version.size)
    }

    func hasSameSource(as other: Self) -> Bool {
        switch (source, other.source) {
        case (.local(let directory, let version), .local(let otherDirectory, let otherVersion)):
            return version == otherVersion && directory.utf8.elementsEqual(otherDirectory.utf8) && name.utf8.elementsEqual(other.name.utf8)
        case (.telegram(let message), .telegram(let otherMessage)): return message.sameRecording(as: otherMessage)
        default: return false
        }
    }

    func localIssue(root: URL) -> LocalPlaylistError? {
        guard let localFile, let localVersion, let found = HistoryFile.version(localFile, root: root) else { return .unavailable }
        return found == localVersion ? nil : .changed
    }

    @MainActor func ownerChanged(in model: AppModel) -> Bool {
        guard case .telegram(let message) = source,
              let saved = model.connections.first(where: { $0.id == message.connection }) else { return false }
        guard saved.service == .telegram else { return true }
        guard let login = model.telegramBrowseSession(.connection(message.connection)), login.ownerID != nil else { return false }
        return !message.matches(login)
    }

    @MainActor func isCurrent(in model: AppModel) -> Bool {
        guard case .telegram(let message) = source else { return true }
        guard let login = model.telegramBrowseSession(.connection(message.connection)),
              message.matches(login), message.chat(in: model)?.isProtected != true,
              !model.localPlaylists.isHidden(self, login: login) else { return false }
        guard let draftBinding else { return true }
        return draftBinding.session == login && draftBinding.isCurrent()
    }

    /// A channel or supergroup can regain its peer through ordinary browsing.
    /// Never suggest a source for a masked row or infer one from a failed open.
    @MainActor func needsSourceChat(in model: AppModel) -> Bool {
        guard case .telegram(let message) = source, message.kind == .channel,
              draftBinding == nil, !model.offline, isCurrent(in: model) else { return false }
        return message.chat(in: model) == nil
    }

    @MainActor func saved(in model: AppModel) throws -> Self {
        guard valid, isCurrent(in: model), isTelegram ? draftBinding != nil : localIssue(root: model.localRoot) == nil else {
            throw LocalPlaylistError.unavailable
        }
        var saved = self
        saved.id = UUID()
        saved.draftBinding = nil
        return saved
    }

    /// Compare an in-memory selection with its Copy source. A playlist
    /// reference does not need to be playable online at the time it is saved.
    @MainActor func draftFile(in model: AppModel) -> FileRef? {
        if let localFile { return localFile }
        guard case .telegram(let message) = source, draftBinding != nil, isCurrent(in: model) else { return nil }
        return message.file(named: name, in: model)
    }

    @MainActor func resolve(in model: AppModel) -> PlaylistQueueEntry? {
        if let localFile { return PlaylistQueueEntry(track: self, file: localFile, login: nil) }
        guard case .telegram(let message) = source, isCurrent(in: model), !model.offline,
              let login = model.telegramBrowseSession(.connection(message.connection)),
              let file = message.file(named: name, in: model) else { return nil }
        return PlaylistQueueEntry(track: self, file: file, login: login)
    }

    var recordingKey: String? {
        guard case .telegram(let message) = source else { return nil }
        return PlayedMusicPolicy.fingerprint([message.owner, message.kind.rawValue, String(message.peer),
                                              String(message.message), String(message.document), message.revision])
    }

    func matchesRevision(_ revision: String) -> Bool {
        guard case .telegram(let message) = source else { return false }
        return PlayedMusicPolicy.fingerprint([revision]) == message.revision
    }
}

/// A new queue occurrence, not a live pointer into an editable playlist. The
/// selected session and exact file version travel through skips and retries.
struct PlaylistQueueEntry: Sendable {
    let track: LocalPlaylistTrack
    let file: FileRef
    let login: TelegramBrowseSession?

    fileprivate init(track: LocalPlaylistTrack, file: FileRef, login: TelegramBrowseSession?) {
        self.track = track
        self.file = file
        self.login = login
    }

    @MainActor func available(in model: AppModel) -> Bool {
        if file.location == .local { return track.localIssue(root: model.localRoot) == nil }
        return login != nil && login == model.telegramBrowseSession(file.location) && track.isCurrent(in: model) && !model.offline
    }

    /// The normal Telegram opener re-fetches this exact message, attachment
    /// and owner. Verify the fresh rendition before AVFoundation reads a byte.
    func accepts(_ stream: StreamSession) -> Bool {
        guard let login, let audio = stream.openedAudio, audio.allowsPlaylist, stream.size == file.size,
              audio.matches(session: login, directory: file.directory, handle: file.openPath),
              let revision = audio.revisionKey else { return false }
        return track.matchesRevision(revision)
    }
}
