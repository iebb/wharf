import Combine
import Foundation
import Observation
import WharfTelegram

/// The playlist owns only short-lived export requests. There is no second
/// cache, transfer history, saved work list or automatic retry on restore.
@MainActor @Observable
final class PlaylistMusicCache {
    enum Status: Equatable {
        case waiting, caching(Double?), ready, failed, off, offline
    }

    // Scope already identifies the current owner generation, peer, message and
    // rendition. Bind it to the same one-way revision available in v1 playlists.
    nonisolated static func sourceVersion(scope: String, media: TelegramMediaID, revision: String) -> String {
        sourceVersion(scope: scope, attachment: media.attachment, revisionDigest: PlayedMusicPolicy.fingerprint([revision]))
    }

    nonisolated static func sourceVersion(scope: String, attachment: String, revisionDigest: String) -> String {
        PlayedMusicPolicy.fingerprint(["telegram-playlist-v1", scope, attachment, revisionDigest])
    }

    struct Intent {
        fileprivate let key: String
        fileprivate var request: TelegramMusicSave
        fileprivate let generation: UUID
        fileprivate let revocation: UUID?
        fileprivate let canStart: Bool
        fileprivate let manualScope: String?

        @MainActor fileprivate func scope(owner: String) -> String? {
            guard let media = try? TelegramRoute.decode(request.file.openPath)?.media,
                  let revision = request.file.audio?.binding?.revision else { return nil }
            return PlayedMusicPolicy.telegramScope(owner: owner, media: media, revision: revision)
        }
    }

    private struct Job {
        let intent: Intent
        let scope: String
        let joinsManualSave: Bool
        let claimedWriter: UUID?
        let id = UUID()
    }

    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var revocations: [UUID: UUID] = [:]
    @ObservationIgnored private var run: Task<Void, Never>?
    @ObservationIgnored private var observedGeneration: UUID?
    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    #if DEBUG
    @ObservationIgnored var exportService: (any TelegramMusicExportService)?
    #endif
    private var jobs: [Job] = []
    // A retry is a new user action, never an automatic background refresh.
    // Keep only recent, unsuccessful drafts from this process, not snapshots
    // or file handles on the saved playlist rows themselves.
    private var retrySources: [Intent] = []
    private var active: UUID?
    private var progress: Double?
    private var failures: [String: (session: TelegramBrowseSession, generation: UUID)] = [:]

    init(model: AppModel) {
        self.model = model
        // A connectivity change is not consent to restart the transfer.
        model.$offline.removeDuplicates().sink { [weak self] offline in
            if offline { self?.cancelAll() }
        }.store(in: &subscriptions)
        NotificationCenter.default.publisher(for: TelegramAudioRendition.invalidated)
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak model] _ in
                guard let self, let model else { return }
                self.retrySources.removeAll { !$0.request.isCurrent(in: model) }
                self.stop { !$0.intent.request.isCurrent(in: model) }
            }.store(in: &subscriptions)
    }

    var hasPendingWork: Bool {
        jobs.contains { $0.intent.generation == model?.offlinePlayback.captureGeneration }
    }

    var hasQueuedWork: Bool {
        jobs.contains { $0.id != active && $0.intent.generation == model?.offlinePlayback.captureGeneration }
    }

    func status(for track: LocalPlaylistTrack) -> Status? {
        guard let model, let key = track.cacheKey, track.isCurrent(in: model) else { return nil }
        let store = model.offlinePlayback
        if store.limitBytes == 0 { return .off }
        if track.cachedEntry(in: model) != nil { return .ready }
        if model.offline { return .offline }
        if let job = jobs.first(where: { $0.intent.key == key && $0.intent.generation == store.captureGeneration }) {
            return job.id == active ? .caching(progress) : .waiting
        }
        if let failure = failures[key], failure.generation == store.captureGeneration,
           failure.session == model.telegramBrowseSession(.connection(failure.session.connection)) { return .failed }
        return nil
    }

    /// Capture the exact draft and fences before the asynchronous playlist
    /// write. No new cache owner, reservation or provider access at this point.
    func prepare(_ track: LocalPlaylistTrack) -> Intent? {
        guard let model, let key = track.cacheKey, var request = track.cacheRequest(in: model),
              !jobs.contains(where: { $0.intent.key == key && $0.intent.generation == model.offlinePlayback.captureGeneration }),
              !request.isCached(in: model) || request.existingRecording(in: model)?.isAutomaticTelegram == true else { return nil }
        request.capturePresentation(in: model)
        return Intent(key: key, request: request, generation: model.offlinePlayback.captureGeneration,
                      revocation: revocations[request.session.connection],
                      canStart: !model.offline && model.offlinePlayback.limitBytes > 0,
                      manualScope: model.offlinePlayback.hasAdmittedWriter && model.automaticTelegramWriter?.claimed != false
                        ? model.telegramMusicStage?.scope : nil)
    }

    /// Only called for a successful atomic playlist write or explicit retry.
    /// Admission failures cannot roll back the Add.
    func enqueue(_ intent: Intent) {
        let request = intent.request, id = request.session.connection
        guard let model, request.isCurrent(in: model),
              model.offlinePlayback.captureGeneration == intent.generation, revocations[id] == intent.revocation,
              !jobs.contains(where: { $0.intent.key == intent.key && $0.intent.generation == intent.generation }) else { return }
        // Do not protect an automatic copy until the playlist edit is durable.
        if request.isCached(in: model) {
            _ = try? request.keepCachedCopy(in: model)
            return
        }
        observeGeneration(model.offlinePlayback)
        remember(intent)
        guard intent.canStart, !model.offline, model.offlinePlayback.limitBytes > 0 else { return }
        guard let owner = model.musicOwner(id, create: true, refresh: true), let scope = intent.scope(owner: owner) else {
            failures[intent.key] = (request.session, intent.generation)
            return
        }
        failures[intent.key] = nil
        // An unclaimed automatic writer can be fenced by a playback event
        // before this edit reaches disk. Don't mistake it for a manual save.
        let joinsManualSave = intent.manualScope == scope || (model.offlinePlayback.hasAdmittedWriter &&
            model.automaticTelegramWriter?.claimed != false && model.telegramMusicStage?.scope == scope)
        var claimedWriter: UUID?
        if let writer = model.automaticTelegramWriter, !writer.claimed {
            if (try? writer.claim(request, in: model)) == true {
                claimedWriter = model.telegramMusicStage?.id
            } else {
                writer.stop()
            }
        }
        model.offlinePlayback.playlistQueue = self
        jobs.append(Job(intent: intent, scope: scope, joinsManualSave: joinsManualSave || claimedWriter != nil,
                        claimedWriter: claimedWriter))
        startNext()
    }

    private func remember(_ intent: Intent) {
        retrySources.removeAll { $0.key == intent.key }
        var source = intent
        source.request.clearPresentation()
        retrySources.insert(source, at: 0)
        if retrySources.count > 32 { failures[retrySources.removeLast().key] = nil }
    }

    private func retrySource(_ track: LocalPlaylistTrack) -> Intent? {
        guard let model, !model.offline, model.offlinePlayback.limitBytes > 0,
              let key = track.cacheKey, let intent = retrySources.first(where: { $0.key == key }),
              !jobs.contains(where: { $0.intent.key == key }),
              intent.generation == model.offlinePlayback.captureGeneration,
              intent.request.isCurrent(in: model), track.isCurrent(in: model),
              model.localPlaylists.playlists.contains(where: { $0.tracks.contains(track) }),
              !intent.request.isCached(in: model) else { return nil }
        return intent
    }

    func canRetry(_ track: LocalPlaylistTrack) -> Bool { retrySource(track) != nil }

    func retry(_ track: LocalPlaylistTrack) {
        guard var source = retrySource(track), let model else { return }
        source.request.capturePresentation(in: model)
        enqueue(Intent(key: source.key, request: source.request, generation: source.generation,
                       revocation: revocations[source.request.session.connection], canStart: true, manualScope: nil))
    }

    func retainMemberships(in playlists: [LocalPlaylist]) {
        guard !jobs.isEmpty || !retrySources.isEmpty || !failures.isEmpty else { return }
        let keys = Set(playlists.flatMap { $0.tracks.compactMap(\.cacheKey) })
        retrySources.removeAll { !keys.contains($0.key) }
        failures = failures.filter { keys.contains($0.key) }
        stop { !keys.contains($0.intent.key) }
    }

    // The store fences not only its active ticket but also our queued drafts.
    // Check the captured generation again synchronously at every admission.
    private func observeGeneration(_ store: OfflinePlaybackStore) {
        guard store.captureGeneration != observedGeneration else { return }
        let generation = store.captureGeneration
        observedGeneration = generation
        withObservationTracking {
            _ = store.captureGeneration
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.stop { $0.intent.generation == generation }
                self.retrySources.removeAll { $0.generation == generation }
                self.failures = self.failures.filter { $0.value.generation != generation }
            }
        }
    }

    func cancel(_ track: LocalPlaylistTrack) {
        guard let key = track.cacheKey else { return }
        stop { $0.intent.key == key }
    }

    func forget(_ track: LocalPlaylistTrack) {
        guard let key = track.cacheKey else { return }
        retrySources.removeAll { $0.key == key }
        failures[key] = nil
        cancel(track)
    }

    func cancelAll() { stop { _ in true } }

    func revoke(_ connection: UUID, matching prefix: String? = nil) {
        revocations[connection] = UUID()
        let owner = prefix.flatMap { _ in model?.musicOwner(connection) }
        let retired = Set(retrySources.compactMap { source -> String? in
            guard source.request.session.connection == connection else { return nil }
            if let prefix, let owner, let scope = source.scope(owner: owner), !scope.hasPrefix(prefix) { return nil }
            return source.key
        })
        retrySources.removeAll { retired.contains($0.key) }
        failures = failures.filter { pair in
            prefix == nil ? pair.value.session.connection != connection : !retired.contains(pair.key)
        }
        stop { job in
            job.intent.request.session.connection == connection && (prefix.map { job.scope.hasPrefix($0) } ?? true)
        }
    }

    private func stop(where matches: (Job) -> Bool) {
        for job in jobs where matches(job) {
            if let ticket = job.claimedWriter { model?.automaticTelegramWriter?.cancelIfOwned(by: ticket) }
        }
        if let first = jobs.first, matches(first) {
            run?.cancel()
            if active == first.id, let model, let stage = model.telegramMusicStage, stage.scope == first.scope {
                model.offlinePlayback.cancel(stage.id)
            }
        }
        jobs.removeAll(where: matches)
    }

    // The cache has a single writer, also used by manual Save. Keep the row
    // waiting behind it, and re-check for a complete copy when it releases.
    private func startNext() {
        guard run == nil, let job = jobs.first else { return }
        run = Task { [weak self] in
            guard let self else { return }
            defer {
                self.jobs.removeAll { $0.id == job.id }
                self.active = nil
                self.progress = nil
                self.run = nil
                self.startNext()
            }
            guard let store = self.model?.offlinePlayback else { return }
            let intent = job.intent, request = intent.request
            do {
                while !Task.isCancelled {
                    let joinsManualSave = job.joinsManualSave || (store.hasAdmittedWriter && self.model?.telegramMusicStage?.scope == job.scope)
                    if store.hasAdmittedWriter {
                        let states = Observations { @MainActor in (store.captureGeneration, store.hasAdmittedWriter) }
                        for await (generation, busy) in states {
                            if generation != intent.generation || !busy { break }
                        }
                    }
                    guard !Task.isCancelled, let model = self.model, model.offlinePlayback === store,
                          store.captureGeneration == intent.generation, store.limitBytes > 0,
                          let owner = model.musicOwner(request.session.connection), job.scope.hasPrefix(owner),
                          request.isCurrent(in: model) else { return }
                    if try request.keepCachedCopy(in: model) {
                        self.retrySources.removeAll { $0.key == intent.key && $0.generation == intent.generation }
                        return
                    }
                    // An Add during a manual export shares that attempt. Never
                    // restart a failed or cancelled Save behind the user's back.
                    if joinsManualSave {
                        self.failures[intent.key] = (request.session, intent.generation)
                        return
                    }
                    guard !model.offline else { throw TelegramError.network }
                    self.active = job.id
                    do {
                        try await self.export(request, in: model)
                        self.retrySources.removeAll { $0.key == intent.key && $0.generation == intent.generation }
                        return
                    } catch OfflinePlaybackStoreError.busy {
                        // A fenced writer may still be closing its private file.
                        // Busy is pre-dispatch: no provider call is repeated.
                        self.active = nil
                        try await Task.sleep(for: .milliseconds(100))
                    }
                }
            } catch {
                // Positive export denial revokes the matching stage, including
                // this task. Show failure without resurrecting its retry handle.
                let denied = error as? TelegramError == .protectedContent
                guard (!Task.isCancelled || denied), !(error is CancellationError),
                      error as? OfflinePlaybackStoreError != .cancelled,
                      store.captureGeneration == intent.generation else { return }
                self.failures[intent.key] = (request.session, intent.generation)
            }
        }
    }

    private func export(_ request: TelegramMusicSave, in model: AppModel) async throws {
        let report: @MainActor (Int64, Int64) -> Void = { [weak self] written, total in
            guard !Task.isCancelled, total > 0 else { return }
            self?.progress = Double(written) / Double(total)
        }
        #if DEBUG
        // Isolated test libraries never construct a real service or session.
        if model.isolatedPlaylistOwner != nil {
            _ = try await request.save(in: model, resolve: {
                guard let service = self.exportService else { throw TelegramError.notConfigured }
                return service
            }, progress: report)
            return
        }
        #endif
        _ = try await request.save(in: model, progress: report)
    }

    #if DEBUG
    func waitForIdle() async {
        while let run { await run.value }
    }
    #endif
}
