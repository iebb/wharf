import AVFoundation
import Combine
import Observation
import CryptoKit
import Foundation
import UIKit
import WharfTelegram

/// The normal Telegram transport. A test can supply a synthetic account and
/// file without starting a service, but must exercise the same export calls.
protocol TelegramMusicExportService: Sendable {
    func authorizationState() async -> TelegramAuthorizationState
    func chat(_ peer: TelegramPeer, expectedAccountID: Int64) async throws -> TelegramChat
    func musicExportItem(_ id: TelegramMediaID, expectedAccountID: Int64, expectedAudioRevision: String,
                         renditionID: UUID) async throws -> TelegramMediaItem
    func read(_ id: TelegramMediaID, offset: Int64, length: Int, purpose: TelegramReadPurpose,
              expectedAccountID: Int64?, expectedAudioRevision: String?, rendition: TelegramAudioRendition?) async throws -> Data
}

extension TelegramService: TelegramMusicExportService {}

/// Only a permission-checked export can write audio. A matching player may donate
/// already-displayed metadata, never a stream, a path, or a preview buffer.
@MainActor
struct TelegramMusicSave {
    let file: FileRef
    let session: TelegramBrowseSession
    private let account: Int64
    private let media: TelegramMediaID
    private let binding: TelegramMusicBinding
    private let size: Int64
    private let suffix: String
    private let placeRevision: UUID?
    private let generation: UUID

    /// Only a pending transfer may retain what is on screen.
    /// Never copied into playlist rows, retry handles, or history.
    private struct Presentation {
        let original: SyncedLyricsStore.Original?
        let cover: UIImage?
        let epoch: UUID
    }
    private var presentation: Presentation?

    mutating func capturePresentation(in model: AppModel) {
        guard generation == model.offlinePlayback.captureGeneration, isCurrent(in: model),
              model.offlinePlayback.limitBytes > 0, !model.offline else { return }
        let original = model.musicMetadataPlayer?.originalForCache(file)
        presentation = Presentation(original: original.flatMap { $0.text.utf8.count <= 256 * 1024 ? $0 : nil },
                                    cover: availableCover(in: model), epoch: model.telegramCache.musicImageGeneration)
    }

    mutating func clearPresentation() { presentation = nil }

    static func supportsName(_ name: String) -> Bool {
        PlayedMusicPolicy.manualAvailable && ["mp3", "m4a", "flac"].contains((name as NSString).pathExtension.lowercased())
            && DownloadDestination.isComponent(name) && !name.contains("tg1-")
    }

    init?(file: FileRef, in model: AppModel) {
        guard Self.supportsName(file.name),
              file.handle != nil, file.musicScope == nil, let size = file.size, size > 0,
              let session = model.telegramBrowseSession(file.location), let account = session.ownerID,
              let audio = file.audio, audio.allowsPlaylist, let binding = audio.binding,
              audio.matches(session: session, directory: file.directory, handle: file.openPath),
              let media = try? TelegramRoute.decode(file.openPath)?.media,
              media.messageID > 0, media.folder.peer.id > 0, (media.folder.topicID ?? 1) > 0,
              let document = Int64(media.attachment.dropFirst("document:".count)), document != 0,
              media.attachment == "document:\(document)",
              (try? TelegramRoute.folder(media.folder).component()) == file.directory,
              (try? TelegramRoute.media(media).component()) == file.openPath,
              Self.permitted(model.telegramCachedChat(file.location, path: file.directory), in: media.folder) else { return nil }
        self.file = file
        self.session = session
        self.account = account
        self.media = media
        self.binding = binding
        self.size = size
        self.suffix = (file.name as NSString).pathExtension.lowercased()
        placeRevision = model.placeRevisions[file.location]
        generation = model.offlinePlayback.captureGeneration
    }

    private static func permitted(_ chat: TelegramChat?, in folder: TelegramFolder) -> Bool {
        guard let chat, chat.protectionKnown, !chat.isProtected, chat.peer.kind == folder.peer.kind,
              chat.peer.id == folder.peer.id else { return false }
        return folder.topicID == nil || chat.isForum
    }

    func isCurrent(in model: AppModel) -> Bool {
        model.telegramBrowseSession(file.location) == session && model.placeRevisions[file.location] == placeRevision
            && binding.isCurrent() && Self.permitted(model.telegramCachedChat(file.location, path: file.directory), in: media.folder)
    }

    /// Match the account, message, attachment and revision before consulting any
    /// local metadata. This never creates an owner during ordinary playback.
    func existingRecording(in model: AppModel) -> OfflinePlaybackEntry? {
        let store = model.offlinePlayback
        guard store.limitBytes > 0, !store.entries.isEmpty, !store.loadFailed,
              isCurrent(in: model), let owner = model.musicOwner(session.connection) else { return nil }
        let key = PlayedMusicPolicy.telegramScope(owner: owner, media: media, revision: binding.revision)
        return store.entries.first { $0.scope == key && $0.mediaKind == .audio && $0.byteCount == size && $0.musicInfo?.duration != nil }
    }

    private func availableCover(in model: AppModel) -> UIImage? {
        if let cover = model.musicMetadataPlayer?.musicPresentation(for: file)?.artwork { return cover }
        guard let key = file.audio?.artworkKey, key == binding.artworkKey else { return nil }
        return model.cachedTelegramMusicCover(location: file.location, path: file.openPath, artworkKey: key)
    }

    /// A listing thumbnail can arrive after the export. Never start a read to
    /// populate it, and never write to a replacement or a just-cleared cache.
    func rememberCover(_ image: UIImage, in model: AppModel) {
        guard let entry = existingRecording(in: model) else { return }
        let epoch = model.telegramCache.musicImageGeneration
        Task { [weak model] in
            guard let bytes = await CachedMusicArtwork.encoded(image), let model,
                  epoch == model.telegramCache.musicImageGeneration,
                  generation == model.offlinePlayback.captureGeneration,
                  existingRecording(in: model)?.id == entry.id else { return }
            await model.offlinePlayback.mergeCompanion(.init(cover: bytes, lyrics: nil, source: nil), into: entry)
        }
    }

    func matches(_ other: Self) -> Bool {
        session == other.session && media.messageID == other.media.messageID && media.attachment == other.media.attachment
            && media.folder.peer.kind == other.media.folder.peer.kind && media.folder.peer.id == other.media.folder.peer.id
            && binding.revision == other.binding.revision
            && binding.token == other.binding.token && size == other.size
    }

    /// A positive user choice protects a previously automatic entry without
    /// opening the provider again. Old entries are deliberate by default.
    @discardableResult func keepCachedCopy(in model: AppModel) throws -> Bool {
        guard generation == model.offlinePlayback.captureGeneration, isCached(in: model), let entry = existingRecording(in: model) else { return false }
        if entry.isAutomaticTelegram { try model.offlinePlayback.promoteTelegramCopy(entry.id) }
        return true
    }

    func isCached(in model: AppModel) -> Bool {
        guard isCurrent(in: model), let owner = model.musicOwner(session.connection) else { return false }
        let store = model.offlinePlayback
        let key = PlayedMusicPolicy.telegramScope(owner: owner, media: media, revision: binding.revision)
        guard store.limitBytes > 0, !store.loadFailed,
              let entry = store.entries.first(where: { $0.scope == key }), entry.mediaKind == .audio,
              entry.byteCount == size, entry.musicInfo?.duration != nil else { return false }
        // Check the actual files, not just the in-memory index. This is a
        // size/stat check; full payload hashing runs off-main on save and play.
        return store.contains(scope: key, revision: entry.revision)
    }

    func save(in model: AppModel, progress: @escaping @MainActor (Int64, Int64) -> Void) async throws -> OfflinePlaybackEntry {
        do {
            return try await save(in: model, resolve: { try await model.telegramService(session.connection) }, progress: progress)
        } catch is CancellationError where !Task.isCancelled {
            // The service also cancels a superseded rendition or account.
            throw TelegramError.mediaUnavailable
        }
    }

    func save(in model: AppModel, resolve: @MainActor () async throws -> any TelegramMusicExportService,
              automatic: TelegramPlayCapture? = nil, progress: @escaping @MainActor (Int64, Int64) -> Void) async throws -> OfflinePlaybackEntry {
        do {
            try Task.checkCancellation()
            guard generation == model.offlinePlayback.captureGeneration else { throw OfflinePlaybackStoreError.cancelled }
            if automatic == nil, let writer = model.automaticTelegramWriter, !writer.claimed, isCurrent(in: model) {
                if (try? writer.claim(self, in: model)) == true {
                    return try await writer.result(progress: progress)
                }
                // Another recording, or an automatic writer that was already
                // fenced by Pause or Skip. Drain it before the user's own save.
                await writer.yieldToUser()
            }
            return try await export(in: model, resolve: resolve, automatic: automatic, progress: progress)
        } catch TelegramError.protectedContent {
            // The fresh lookup or any export chunk can discover a restriction.
            // The service may already have invalidated the rendition by now.
            if model.telegramBrowseSession(file.location) == session {
                model.revokeTelegramMessage(session.connection, media: media)
            }
            throw TelegramError.protectedContent
        }
    }

    private func export(in model: AppModel, resolve: @MainActor () async throws -> any TelegramMusicExportService,
                        automatic: TelegramPlayCapture?, progress: @escaping @MainActor (Int64, Int64) -> Void) async throws -> OfflinePlaybackEntry {
        try Task.checkCancellation()
        let store = model.offlinePlayback
        try automatic?.check()
        guard store.limitBytes > 0 else { throw OfflinePlaybackStoreError.disabled }
        guard isCurrent(in: model) else { throw TelegramError.mediaUnavailable }
        guard !model.offline else { throw TelegramError.network }
        guard let owner = model.musicOwner(session.connection, create: true, refresh: true) else { throw TelegramError.notSignedIn }
        if isCached(in: model) {
            if automatic == nil, let hit = existingRecording(in: model), hit.isAutomaticTelegram {
                try store.promoteTelegramCopy(hit.id)
                return existingRecording(in: model) ?? hit
            }
            throw OfflinePlaybackStoreError.duplicate
        }
        let scope = PlayedMusicPolicy.telegramScope(owner: owner, media: media, revision: binding.revision)
        // Telegram appends the raw message ID to generated and disambiguated
        // labels. Never store those labels. Prefer tags and the original name.
        let stem = (file.name as NSString).deletingPathExtension
        let name = stem.hasSuffix(" - \(media.messageID)") ? "Audio.\(suffix)" : file.name
        guard store.captureGeneration == generation else { throw OfflinePlaybackStoreError.cancelled }
        var selection = self
        if selection.presentation == nil { selection.capturePresentation(in: model) }
        let ticket = try store.begin(name: name, mediaKind: .audio, scope: scope,
                                     revision: PlayedMusicPolicy.fingerprint([scope]), expectedBytes: size,
                                     diskHeadroom: PlayedMusicPolicy.headroom, stageExtension: suffix, automaticTelegram: automatic != nil)
        model.telegramMusicStage = (ticket.id, scope)
        automatic?.admitted(ticket.id, in: model)
        defer {
            if automatic != nil { model.automaticTelegramWriter = nil }
            model.telegramMusicStage = nil
            store.abort(ticket.id)
        }
        // begin reconciles the on-disk index. A capture reservation alone
        // doesn't reject a duplicate, unlike an ordinary store reservation.
        guard !store.entries.contains(where: { $0.scope == scope }) else { throw OfflinePlaybackStoreError.duplicate }

        @MainActor func check() throws {
            try Task.checkCancellation()
            try automatic?.check()
            guard model.offlinePlayback === store, store.captureGeneration == generation,
                  store.isAdmitted(ticket.id) else { throw OfflinePlaybackStoreError.cancelled }
            guard isCurrent(in: model), model.musicOwner(session.connection) == owner else { throw TelegramError.mediaUnavailable }
            guard !model.offline else { throw TelegramError.network }
        }

        try check()
        let service = try await resolve()
        try check()
        let item = try await verify(service, in: model, check: check)
        guard let rendition = item.audio?.rendition else { throw TelegramError.mediaUnavailable }
        progress(0, size)
        try check()
        let descriptor = try store.openCaptureFile(ticket)
        let digest = try await TelegramMusicStage.write(descriptor, ticket: ticket, size: size) { offset, length in
            try check()
            let data = try await service.read(media, offset: offset, length: length, purpose: .export,
                                              expectedAccountID: account, expectedAudioRevision: binding.revision, rendition: rendition)
            try check()
            return data
        } report: { written in
            try check()
            store.reportWritten(written, for: ticket.id)
            progress(written, size)
        }
        try check()
        let observed = SongMetadata(title: file.audio?.title ?? item.originalName.map { MusicTitle.display(metadata: nil, filename: $0) },
                                    artist: file.audio?.artist)
        guard let version = DownloadDestination.version(at: ticket.file), version.size == size,
              var info = await MusicPayload.inspectAudio(at: ticket.file, observed: observed), info.duration != nil else {
            try check()
            throw OfflinePlaybackStoreError.invalidPayload
        }
        // Bind the verified export to the exact rendition in older playlists,
        // without storing the message route, original revision or login token.
        info.sourceVersion = PlaylistMusicCache.sourceVersion(scope: scope, media: media, revision: binding.revision)
        try check()
        let artworkEpoch = model.telegramCache.musicImageGeneration
        let fallback = availableCover(in: model) ?? (selection.presentation?.epoch == artworkEpoch ? selection.presentation?.cover : nil)
        let prepared = await CachedMusicArtwork.prepare(file: ticket.file, fallback: fallback, info: info)
        try check()
        try await Self.validate(ticket.file, duration: item.duration)
        try check()
        guard await MusicPayload.matches(url: ticket.file, size: size, digest: digest) else {
            try check()
            throw OfflinePlaybackStoreError.invalidPayload
        }
        try check()
        let current = try await verify(service, in: model, check: check)
        guard current.audio?.rendition === rendition, rendition.isCurrent,
              model.musicOwner(session.connection, refresh: true) == owner else { throw TelegramError.mediaUnavailable }
        guard DownloadDestination.version(at: ticket.file) == version else { throw OfflinePlaybackStoreError.invalidPayload }
        try check()
        // Keep the final synchronous publication serialized with revocation.
        // check() reads the same lease, so it must stay outside this closure.
        let original = model.musicMetadataPlayer?.originalForCache(file) ?? selection.presentation?.original
        let keepCover = fallback == nil || artworkEpoch == model.telegramCache.musicImageGeneration
        let companion = CachedMusicCompanion(cover: keepCover ? prepared.cover : nil,
                                             lyrics: original?.text, source: original?.source)
        let latestCover = availableCover(in: model)
        try check()
        var published: OfflinePlaybackEntry?
        try rendition.commitExportIfCurrent {
            if automatic != nil { try TelegramMusicWiFi.beginPublication() }
            published = try store.finish(ticket.id, verifiedBytes: size, contentDigest: digest,
                                         musicInfo: keepCover ? prepared.info : info, companion: companion)
        }
        guard let published else { throw OfflinePlaybackStoreError.cancelled }
        if let latestCover, latestCover !== fallback { rememberCover(latestCover, in: model) }
        return published
    }

    /// The container can be playable even when only its first packets decode.
    /// Read the entire private stage off-main with one reusable PCM buffer.
    @concurrent static func validate(_ url: URL, duration: TimeInterval?) async throws {
        try Task.checkCancellation()
        guard url.isFileURL else { throw OfflinePlaybackStoreError.invalidPayload }
        do {
            let audio = try AVAudioFile(forReading: url)
            defer { audio.close() }
            let format = audio.processingFormat
            let expected = audio.length
            guard expected > 0, format.sampleRate.isFinite, format.sampleRate > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384) else {
                throw OfflinePlaybackStoreError.invalidPayload
            }
            // A read starting at EOF can throw instead of yielding an empty
            // buffer. Never request frames beyond the declared recording, or
            // treat a read error within it as normal completion.
            var frames: AVAudioFramePosition = 0
            while frames < expected {
                try Task.checkCancellation()
                let remaining = expected - frames
                let count = AVAudioFrameCount(min(remaining, AVAudioFramePosition(buffer.frameCapacity)))
                try audio.read(into: buffer, frameCount: count)
                guard buffer.frameLength <= count else { throw OfflinePlaybackStoreError.invalidPayload }
                if buffer.frameLength == 0 { break }
                frames += AVAudioFramePosition(buffer.frameLength)
            }
            try Task.checkCancellation()
            // Compressed stream lengths can include encoder priming and tail
            // padding. Never accept a missing block or a short PCM recording.
            let codec = audio.fileFormat.streamDescription.pointee.mFormatID
            let padding: AVAudioFramePosition = codec == kAudioFormatMPEG4AAC || codec == kAudioFormatMPEGLayer3 ? 4096 : 0
            guard frames > 0, abs(frames - expected) <= padding else { throw OfflinePlaybackStoreError.invalidPayload }
            // Telegram reports whole seconds, sometimes rounded down.
            if let duration {
                guard duration > 0, abs(Double(frames) / format.sampleRate - duration) < 1 else {
                    throw OfflinePlaybackStoreError.invalidPayload
                }
            }
        } catch {
            try Task.checkCancellation()
            throw OfflinePlaybackStoreError.invalidPayload
        }
    }

    private func verify(_ service: any TelegramMusicExportService, in model: AppModel,
                        check: @MainActor () throws -> Void) async throws -> TelegramMediaItem {
        @MainActor func verifyOwner() async throws {
            let state = await service.authorizationState()
            try check()
            guard state != .notConfigured else { throw TelegramError.notConfigured }
            guard case .signedIn(let user) = state, user.userID == account else {
                try? model.invalidateCachedMusic(session.connection)
                throw TelegramError.notSignedIn
            }
        }
        try await verifyOwner()
        try check()
        let chat = try await service.chat(media.folder.peer, expectedAccountID: account)
        try check()
        if chat.isProtected, chat.peer.kind == media.folder.peer.kind, chat.peer.id == media.folder.peer.id {
            model.rememberTelegramChat(chat, connection: session.connection)
            throw TelegramError.protectedContent
        }
        guard Self.permitted(chat, in: media.folder) else { throw TelegramError.mediaUnavailable }
        let item = try await service.musicExportItem(media, expectedAccountID: account,
                                                     expectedAudioRevision: binding.revision, renditionID: binding.token)
        guard item.id == media else { throw TelegramError.mediaUnavailable }
        guard !item.isProtected else { throw TelegramError.protectedContent }
        try check()
        guard item.size == size, item.fileName.utf8.elementsEqual(file.name.utf8),
              item.audio?.revisionKey == binding.revision, let token = item.audio?.rendition,
              token.id == binding.token, token.accountID == account, token.isCurrent,
              let fresh = try? TelegramEngineAdapter.engineItem(item, root: file.directory, session: session),
              fresh.audio == file.audio, fresh.modTime == file.modTime else { throw TelegramError.mediaUnavailable }
        try await verifyOwner()
        return item
    }
}

private enum TelegramMusicStage {
    /// One bounded block in flight. Consume the private descriptor on every
    /// exit; the store must not clean the stage until this operation returns.
    @concurrent static func write(_ descriptor: Int32, ticket: OfflinePlaybackReservation, size: Int64,
                                  read: @MainActor (Int64, Int) async throws -> Data,
                                  report: @MainActor (Int64) throws -> Void) async throws -> String {
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        do {
            try Task.checkCancellation()
            guard ticket.dispatch.isOpen else { throw OfflinePlaybackStoreError.cancelled }
            var directory = ticket.directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                                  ofItemAtPath: ticket.file.path)
            var offset: Int64 = 0
            var hash = SHA256()
            while offset < size {
                try Task.checkCancellation()
                let length = Int(min(size - offset, Int64(TelegramRangeServer.chunkSize)))
                let data = try await read(offset, length)
                try Task.checkCancellation()
                guard ticket.dispatch.isOpen else { throw OfflinePlaybackStoreError.cancelled }
                guard data.count == length else { throw OfflinePlaybackStoreError.invalidPayload }
                try file.write(contentsOf: data)
                hash.update(data: data)
                offset += Int64(length)
                try await report(offset)
            }
            try Task.checkCancellation()
            try file.synchronize()
            try file.close()
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        } catch {
            try? file.close()
            if (error as? CocoaError)?.code == .fileWriteOutOfSpace { throw OfflinePlaybackStoreError.insufficientSpace }
            throw error
        }
    }
}

/// Lives for one real playback occurrence. It has no queue, retry state or
/// history. The job uses the existing export checks, never the player bytes.
@MainActor final class TelegramPlayCapture {
    private weak var model: AppModel?
    private let generation: UUID
    private let preference: UUID
    private let network: MediaNetwork
    private let epoch = MusicPlaybackEpoch()
    private var observation: NSKeyValueObservation?
    private var connectivity: AnyCancellable?
    private var window: UUID?
    private var sampling: Task<Void, Never>?
    private var attempt: Task<OfflinePlaybackEntry, Error>?
    private var request: TelegramMusicSave?
    private var ticket: UUID?
    private var sample: (@MainActor () -> (Double, Double)?)?
    private var progress: (@MainActor (Int64, Int64) -> Void)?
    private(set) var claimed = false

    init?(model: AppModel, network: MediaNetwork) {
        let store = model.offlinePlayback
        guard store.limitBytes > 0, store.automaticallyCacheTelegramMusic, !store.loadFailed, !model.offline else { return nil }
        self.model = model
        self.network = network
        self.generation = store.captureGeneration
        self.preference = store.automaticGeneration
        _ = network.musicWiFi() // Start the route monitor before the first note.
    }

    private func enabled(in model: AppModel) -> Bool {
        let store = model.offlinePlayback
        return generation == store.captureGeneration && store.limitBytes > 0 && !model.offline &&
            (claimed || (preference == store.automaticGeneration && store.automaticallyCacheTelegramMusic))
    }

    func arm(_ request: TelegramMusicSave, player: AVPlayer, sample: @escaping @MainActor () -> (Double, Double)?) {
        guard let model, enabled(in: model), self.request == nil, request.isCurrent(in: model) else { return }
        // Start local restoration before a cold first play might need to reclaim space.
        // Admission still skips replacement if the library cannot be verified in time.
        _ = model.localPlaylists
        self.request = request
        self.sample = sample
        observation = player.observe(\.timeControlStatus, options: [.new]) { [weak self, epoch] _, change in
            guard change.newValue != .playing else { return }
            epoch.interrupt()
            Task { @MainActor [weak self] in self?.stopIfInterrupted() }
        }
        connectivity = model.$offline.removeDuplicates().sink { [weak self] offline in
            if offline { self?.cancel() }
        }
        sampling = Task { @MainActor [weak self, epoch] in
            var clock = MusicRefillClock()
            var span = epoch.current
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                guard let self, let model = self.model, self.enabled(in: model) else { return }
                if span != epoch.current { span = epoch.current; clock.reset() }
                guard let (elapsed, rate) = self.sample?() else { clock.reset(); continue }
                guard clock.sample(uptime: ProcessInfo.processInfo.systemUptime, elapsed: elapsed, rate: rate) else { continue }
                guard epoch.current == span, !Task.isCancelled, request.isCurrent(in: model) else { return }
                if request.isCached(in: model), let entry = request.existingRecording(in: model) {
                    model.offlinePlayback.markPlayed(entry.id)
                    return
                }
                guard self.network.musicWiFi(), !model.offlinePlayback.hasAdmittedWriter,
                      model.offlinePlayback.playlistQueue?.hasPendingWork != true else { return }
                self.window = span
                self.start(request, in: model)
                return
            }
        }
    }

    private func start(_ request: TelegramMusicSave, in model: AppModel) {
        attempt = Task(priority: .utility) { @MainActor [weak self] in
            guard let self else { throw CancellationError() }
            defer {
                self.observation = nil
                self.connectivity = nil
                self.sample = nil
                self.progress = nil
                self.attempt = nil
            }
            try self.check()
            return try await TelegramMusicWiFi.perform {
                try await request.save(in: model, resolve: {
                    #if DEBUG
                    if model.isolatedPlaylistOwner != nil {
                        guard let service = model.localPlaylists.musicCache.exportService else { throw TelegramError.notConfigured }
                        return service
                    }
                    #endif
                    return try await model.telegramService(request.session.connection)
                }, automatic: self) { [weak self] written, total in self?.progress?(written, total) }
            }
        }
    }

    func check() throws {
        try Task.checkCancellation()
        guard let model, enabled(in: model), network.musicWiFi(),
              claimed || (window == epoch.current && sample?() != nil) else { throw CancellationError() }
    }

    func admitted(_ id: UUID, in model: AppModel) {
        ticket = id
        model.automaticTelegramWriter = self
        withObservationTracking {
            _ = model.offlinePlayback.automaticGeneration
            _ = model.offlinePlayback.captureGeneration
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let model = self.model, !self.enabled(in: model) else { return }
                self.cancel()
            }
        }
    }

    func interrupt() {
        epoch.interrupt()
        stopIfInterrupted()
    }

    private func stopIfInterrupted() {
        if let window, window != epoch.current, !claimed { cancel() }
    }

    func stop() {
        if !claimed { cancel() }
    }

    private func cancel() {
        sampling?.cancel()
        attempt?.cancel()
        if let ticket { model?.offlinePlayback.cancel(ticket) }
    }

    func revoke(_ connection: UUID, matching prefix: String? = nil) {
        guard request?.session.connection == connection else { return }
        if let prefix, model?.telegramMusicStage?.scope.hasPrefix(prefix) != true { return }
        cancel()
    }

    /// Promote the one writer in place. Playback events (including Next and
    /// disabling automatic saves) no longer own this explicit transfer.
    func claim(_ song: TelegramMusicSave, in model: AppModel) throws -> Bool {
        guard !claimed, model === self.model, let request, request.matches(song),
              song.isCurrent(in: model), request.isCurrent(in: model), let ticket else { return false }
        try check()
        try model.offlinePlayback.claimTelegramWriter(ticket)
        claimed = true
        observation = nil
        sample = nil
        return true
    }

    func result(progress: @escaping @MainActor (Int64, Int64) -> Void) async throws -> OfflinePlaybackEntry {
        guard let attempt, claimed else { throw CancellationError() }
        self.progress = progress
        return try await withTaskCancellationHandler { try await attempt.value } onCancel: { attempt.cancel() }
    }

    func cancelIfOwned(by id: UUID) {
        if claimed, id == ticket { cancel() }
    }

    func yieldToUser() async {
        guard !claimed else { return }
        cancel()
        _ = await attempt?.result
    }
}
