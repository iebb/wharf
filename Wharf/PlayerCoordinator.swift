import AVFoundation
import Combine
import Foundation
import Synchronization
import UIKit

@MainActor
final class LyricsPreferences: ObservableObject {
    static let shared = LyricsPreferences()
    private static let consentKey = "lyrics.onlineConsent.v1"
    private static let serverKey = "lyrics.serverURL"

    @Published private(set) var lookUpOnline: Bool
    @Published private(set) var serverURL: URL
    let changes = PassthroughSubject<Void, Never>()

    /// The destination shown in the alert, and the revision a lookup must still
    /// match at the point it starts each request. Not itself a grant of consent.
    struct Snapshot: Equatable, Sendable {
        let serverURL: URL
        fileprivate let revision: UUID
    }

    private let defaults: UserDefaults
    private var revision = UUID()
    private var activeRequests: [UUID: @MainActor () -> Void] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        // Neither legacy lookup flag represents an affirmative opt-in.
        lookUpOnline = defaults.string(forKey: Self.consentKey) == "accepted"
        serverURL = defaults.string(forKey: Self.serverKey)
            .flatMap(LyricsServerConfiguration.normalizedURL(from:)) ?? LyricsServerConfiguration.defaultURL
    }

    var snapshot: Snapshot { Snapshot(serverURL: serverURL, revision: revision) }

    func confirmEnable(_ presented: Snapshot) {
        guard !lookUpOnline, presented == snapshot else { return }
        invalidateRequests()
        defaults.set("accepted", forKey: Self.consentKey)
        lookUpOnline = true
        changes.send()
    }

    func disable() {
        guard lookUpOnline else { return }
        invalidateRequests()
        defaults.removeObject(forKey: Self.consentKey)
        lookUpOnline = false
        changes.send()
    }

    func setServer(_ url: URL) {
        guard let normalized = LyricsServerConfiguration.normalizedURL(from: url.absoluteString),
              LyricsServerConfiguration.endpoint("get", at: normalized) != LyricsServerConfiguration.endpoint("get", at: serverURL)
        else { return }
        invalidateRequests()
        defaults.set(normalized.absoluteString, forKey: Self.serverKey)
        serverURL = normalized
        // Consent is for online lookup. Only the old endpoint's work is revoked.
        changes.send()
    }

    func allowsLookup(_ expected: Snapshot) -> Bool {
        lookUpOnline && expected == snapshot
    }

    func trackRequest(_ id: UUID, cancel: @escaping @MainActor () -> Void) {
        activeRequests[id] = cancel
    }

    func cancelRequest(_ id: UUID) { activeRequests.removeValue(forKey: id)?() }
    func finishRequest(_ id: UUID) { activeRequests.removeValue(forKey: id) }

    private func invalidateRequests() {
        revision = UUID()
        let obsolete = activeRequests.values
        activeRequests.removeAll()
        for cancel in obsolete { cancel() }
    }
}

/// The exact relative names probed by the adjacent lyrics resolver, in order.
enum LyricsSidecar {
    static func candidates(for name: String) -> [String] {
        let basename = (name as NSString).lastPathComponent
        guard basename == name else { return [] }
        let stem = (basename as NSString).deletingPathExtension
        return [stem + ".lrc", stem + ".LRC"]
    }
}

/// Owned by PlaybackController, independent from the player surface's lifetime.
/// Receives its already-open asset, so lyric inspection never starts a second
/// audio download or replaces the AVPlayer / AirPlay item.
@MainActor
final class LyricsCoordinator: ObservableObject {
    @Published private(set) var state: LyricsLoadState = .idle {
        didSet { stateChanged?() }
    }
    var stateChanged: (() -> Void)?
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var context: Context?
    enum SyncPhase: Equatable {
        case idle, preparing, aligning, saving, saved(partial: Bool), changing
    }
    enum SyncIssue: Equatable {
        case model(LyricModelController.Failure), noMatch, analysis, save, remove, change, read, unchanged
    }
    @Published private(set) var canSync = false
    @Published private(set) var canRepairTiming = false
    @Published private(set) var syncPhase: SyncPhase = .idle
    @Published var syncIssue: SyncIssue?
    private var syncTask: Task<Void, Never>?
    private var operation = UUID()
    private var pressure: AnyCancellable?
    private struct PendingSave: Sendable {
        let result: SyncedLyricsStore.Alignment
        let original: SyncedLyricsStore.Original
        let previous: SyncedLyricsStore.Saved?
        let model: String
    }
    private var pendingSave: PendingSave?
    static let shelf = SyncedLyricsStore()
    private let store: SyncedLyricsStore

    private func invalidateSync() {
        operation = UUID()
        syncTask?.cancel()
        syncTask = nil
        syncIssue = nil
        syncPhase = .idle
        pendingSave = nil
    }

    func cancelSync() {
        guard syncPhase == .preparing || syncPhase == .aligning else { return }
        if syncPhase == .preparing, case .loaded(let track) = state, track.savedSync == nil {
            LyricModelController.shared.cancel()
        }
        invalidateSync()
    }

    private func display(_ value: TrackLyrics, for id: UUID) async {
        guard generation == id, !Task.isCancelled else { return }
        state = .loaded(value)
        guard let source = context?.sync, source.canAnalyze, let pin = LyricModelPin.current,
              (1...262_144).contains(value.original.text.utf8.count) else { return }
        if let old = value.savedSync {
            guard old.producer.algorithmVersion == 1, old.producer.modelVersion == pin.version,
                  !old.repairableSlots(restoredCues: value.restoredCues).isEmpty,
                  old.original.source == .embedded || old.original.source == .sidecar else { return }
        }
        // An old plain parse with *only* newly recognized indents has no
        // corresponding source slots. Never offer a save we couldn't display.
        if !value.restoredCues.isEmpty, value.original.lines.allSatisfy({ $0.time == nil }) { return }
        let eligible = await Self.preflight(source, value.original)
        guard generation == id, !Task.isCancelled, case .loaded(let current) = state else { return }
        if let old = value.savedSync {
            // Switching between clocks during preflight is not a new analysis.
            guard let saved = current.savedSync, saved.original == old.original,
                  saved.producer == old.producer, saved.alignment == old.alignment else { return }
            canRepairTiming = eligible
        } else if current == value { canSync = eligible }
    }

    // No model, download or analysis to compute eligibility. Check the decoded file
    // length as well as AVPlayer's container duration, which may be rounded.
    @concurrent private static func preflight(_ source: LyricSyncSource, _ original: SyncedLyricsStore.Original) async -> Bool {
        guard !Task.isCancelled, source.canAnalyze, source.recording.version == (try? source.recording.currentVersion()),
              let file = try? AVAudioFile(forReading:source.audio), (1...2).contains(file.processingFormat.channelCount),
              let rate = Int(exactly:file.processingFormat.sampleRate), (8_000...384_000).contains(rate),
              HyperSyncAudio.accepts(duration: Double(file.length) / Double(rate)),
              abs(Double(file.length) / Double(rate) - source.duration) <= 0.5,
              HyperSyncTokens.accepts(lines:original.lines.map(\.text)), !Task.isCancelled else { return false }
        return true
    }

    // Recheck local words, never call a server to refresh an opted-in lookup.
    // In-file words are already bound to the fully rechecked audio revision.
    private func currentOriginal(_ expected: SyncedLyricsStore.Original, ticket: UUID) async -> SyncedLyricsStore.Original? {
        guard operation == ticket, !Task.isCancelled, let context, context.sync != nil,
              case .loaded(let loaded) = state, loaded.original == expected else { return nil }
        if expected.source != .embedded {
            let text = await Self.sidecar(spec: context.spec, name: context.name, offline: true)
            guard operation == ticket, !Task.isCancelled else { return nil }
            if expected.source == .sidecar {
                guard let text, text.utf8.elementsEqual(expected.text.utf8) else { return nil }
            } else if text != nil { return nil }
        }
        return expected
    }

    func syncLyrics(allowDownload: Bool) {
        guard canSync, case .loaded(let value) = state, value.savedSync == nil else { return }
        analyze(value, allowDownload: allowDownload)
    }

    func repairTiming() {
        let controller = LyricModelController.shared
        guard canRepairTiming, controller.installed, !controller.busy, !controller.checking,
              case .loaded(let value) = state, value.savedSync?.useSyncedTiming == true else { return }
        analyze(value, allowDownload: false)
    }

    private func analyze(_ value: TrackLyrics, allowDownload: Bool) {
        guard syncPhase == .idle, let source = context?.sync, source.canAnalyze,
              let pin = LyricModelPin.current else { return }
        let previous = value.savedSync
        invalidateSync()
        let ticket = operation, original = value.original
        let restoredCues = value.restoredCues
        syncPhase = .preparing
        syncTask = Task { [weak self] in
            guard let self else { return }
            let controller = LyricModelController.shared
            do {
                guard await Self.preflight(source, original),
                      await currentOriginal(original, ticket:ticket) != nil else { throw SyncedLyricsStore.Failure.stale }
                guard HSHasHeadroom(source.duration) != 0 else { throw HyperSyncRuntime.Failure.invalidInput }
                if let previous {
                    guard try await store.load(source.recording, matching: original) == previous,
                          controller.installed, !controller.busy else { throw SyncedLyricsStore.Failure.stale }
                }
                let url = try await controller.requireModel(allowDownload: allowDownload && previous == nil)
                try Task.checkCancellation()
                guard operation == ticket, await currentOriginal(original,ticket:ticket) != nil,
                      controller.beginUse() else { throw SyncedLyricsStore.Failure.stale }
                let result: SyncedLyricsStore.Alignment
                do {
                    defer { controller.endUse() }
                    syncPhase = .aligning
                    let task = Task.detached(priority:.utility) {
                        guard try source.recording.currentVersion() == source.recording.version else { throw SyncedLyricsStore.Failure.stale }
                        return try HyperSyncAlignment.align(audio:source.audio, model:url, original:original, restoredCues:restoredCues)
                    }
                    result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
                }
                try Task.checkCancellation()
                guard operation == ticket else {return}
                await save(.init(result: result, original: original, previous: previous, model: pin.version),
                           for: source, ticket: ticket)
            } catch {
                guard ticket == operation else { return }
                syncPhase = .idle
                if error is CancellationError || Task.isCancelled { return }
                if let failure = error as? LyricModelController.Failure { syncIssue = .model(failure) }
                else if error is HyperSyncDecoder.Failure || error is HyperSyncAudio.Failure { syncIssue = previous == nil ? .noMatch : .unchanged }
                else if case HyperSyncRuntime.Failure.noReliableMatch = error { syncIssue = previous == nil ? .noMatch : .unchanged }
                else { syncIssue = .analysis }
            }
        }
    }

    private func save(_ pending: PendingSave, for source: LyricSyncSource, ticket: UUID) async {
        guard operation == ticket, !Task.isCancelled else { return }
        syncPhase = .saving
        let original = pending.original
        let producer = SyncedLyricsStore.Producer(modelVersion: pending.model, algorithmVersion: 2)
        let verify: @Sendable () async -> SyncedLyricsStore.Original? = { [weak self] in
            await self?.currentOriginal(original, ticket: ticket)
        }
        do {
            let saved: SyncedLyricsStore.Saved
            if let previous = pending.previous {
                // Also protect a retry of a failed write. Never infer again or
                // publish a pending repair after its model was removed.
                let controller = LyricModelController.shared
                guard controller.installed, !controller.busy,
                      LyricModelPin.current?.version == pending.model else { throw SyncedLyricsStore.Failure.stale }
                _ = try await controller.requireModel(allowDownload: false)
                guard operation == ticket, case .loaded(let current) = state,
                      current.savedSync == previous, controller.beginUse() else { throw SyncedLyricsStore.Failure.stale }
                defer { controller.endUse() }
                guard let better = try await store.improve(source.recording, expected: previous, producer: producer,
                    result: pending.result, currentOriginal: verify) else {
                    guard operation == ticket else { return }
                    pendingSave = nil
                    syncPhase = .idle
                    syncIssue = .unchanged
                    return
                }
                saved = better
            } else {
                saved = try await store.synchronize(source.recording, original: original, producer: producer,
                                                   currentOriginal: verify) { pending.result }
            }
            guard operation == ticket else { return }
            pendingSave = nil
            canSync = false
            canRepairTiming = false
            let partial = saved.partialTiming != nil
            state = .loaded(TrackLyrics(saved:saved))
            syncPhase = .saved(partial:partial)
            try? await Task.sleep(for: .seconds(2))
            if operation == ticket { syncPhase = .idle }
        } catch {
            guard operation == ticket, !Task.isCancelled else { return }
            syncPhase = .idle
            if let failure = error as? LyricModelController.Failure {
                pendingSave = nil
                syncIssue = .model(failure)
            } else if let problem = error as? SyncedLyricsStore.Failure, problem != .capacity {
                pendingSave = nil
                syncIssue = problem == .invalidAlignment ? .noMatch : .analysis
            } else {
                pendingSave = pending
                syncIssue = .save
            }
        }
    }

    func retrySave() {
        guard let pending = pendingSave, syncPhase == .idle, let source = context?.sync,
              LyricModelPin.current?.version == pending.model, case .loaded(let value) = state,
              value.savedSync == pending.previous, value.original == pending.original else { return }
        invalidateSync()
        let ticket = operation
        syncPhase = .saving
        syncTask = Task { [weak self] in
            await self?.save(pending, for: source, ticket: ticket)
        }
    }

    func setSynced(_ enabled: Bool) { changeSaved(enabled) }
    func removeSavedLyrics() { changeSaved(nil) }

    private func changeSaved(_ selected: Bool?) {
        guard case .loaded(let value) = state, let saved = value.savedSync, let source = context?.sync,
              syncPhase != .changing, selected != saved.useSyncedTiming else { return }
        invalidateSync()
        let ticket = operation
        syncPhase = .changing
        syncTask = Task { [weak self] in
            guard let self, self.operation == ticket, !Task.isCancelled else { return }
            do {
                if let selected {
                    let next = try await store.setUseSyncedTiming(selected, for:source.recording, matching:saved.original)
                    guard ticket == operation else { return }
                    state = .loaded(TrackLyrics(saved:next))
                    syncPhase = .idle
                } else {
                    try await store.remove(source.recording)
                    guard ticket == operation else { return }
                    // Don't start a lookup just because the user removed a save.
                    reload(.localOnly)
                }
            } catch {
                guard ticket == operation else { return }
                syncPhase = .idle
                syncIssue = selected == nil ? .remove : .change
            }
        }
    }

    private var preferencesSubscription: AnyCancellable?
    private let preferences: LyricsPreferences
    private let provider: LRCLIBProvider

    private struct Context {
        let asset: AVURLAsset
        let spec: EngineSpec
        let name: String
        let metadata: LyricsMetadata
        let offline: Bool
        let sync: LyricSyncSource?
        let cached: (@MainActor () async -> TrackLyrics?)?
    }

    init(preferences: LyricsPreferences = .shared, provider: LRCLIBProvider = LRCLIBProvider(),
         store: SyncedLyricsStore = LyricsCoordinator.shelf) {
        self.preferences = preferences
        self.provider = provider
        self.store = store
        pressure = NotificationCenter.default.publisher(for:UIApplication.didReceiveMemoryWarningNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.syncPhase == .aligning || self.syncPhase == .preparing else { return }
                    self.invalidateSync()
                    self.syncIssue = .analysis
                }
            }
        preferencesSubscription = preferences.changes.sink { [weak self] in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    deinit {
        syncTask?.cancel()
        task?.cancel()
    }

    /// Call immediately on a track switch, close or playback failure.
    func cancel() {
        invalidateSync()
        canSync = false
        canRepairTiming = false
        generation = UUID()
        task?.cancel()
        task = nil
        context = nil
        state = .idle
    }

    /// `spec` is rooted at the audio file's containing directory, exactly like
    /// StreamSession.open; `name` is the listed file name and is used only to
    /// read the same-folder sidecar through the engine, never sent online.
    func start(asset: AVURLAsset, spec: EngineSpec, name: String, metadata: LyricsMetadata, offline: Bool = false, sync: LyricSyncSource? = nil,
               cached: (@MainActor () async -> TrackLyrics?)? = nil) {
        cancel()
        context = Context(asset: asset, spec: spec, name: name, metadata: metadata, offline: offline, sync: sync, cached: cached)
        reload()
    }

    func retry() {
        if syncIssue == .read { reload(.savedOnly) }
        else if state == .failed { reload() }
    }

    private enum Lookup { case normal, localOnly, savedOnly }

    private func reload(_ lookup: Lookup = .normal) {
        invalidateSync()
        canSync = false
        canRepairTiming = false
        generation = UUID()
        let id = generation
        task?.cancel()
        guard let context else { state = .idle; return }
        // Retrying a private save only reopens that record. Keep any current
        // original visible and never start another source or provider request.
        let existing: TrackLyrics?
        if lookup == .savedOnly, case .loaded(let words) = state {
            existing = words
        } else {
            existing = nil
            state = .loading
        }
        let online = lookup == .normal && preferences.lookUpOnline && !context.offline ? preferences.snapshot : nil
        task = Task { [weak self] in
            let local = lookup == .savedOnly ? existing : await Self.localLyrics(context)
            guard let self, !Task.isCancelled, generation == id else { return }
            if let source = context.sync {
                do {
                    let saved = try await store.load(source.recording, matching: local?.original)
                    guard !Task.isCancelled, generation == id else { return }
                    if let saved {
                        let track = TrackLyrics(saved: saved)
                        // Recovery requires a verified, matching local source now.
                        // A missing original still reopens normally, without work.
                        if local?.original == saved.original { await display(track, for: id) }
                        else { state = .loaded(track) }
                        return
                    }
                } catch {
                    guard !Task.isCancelled, generation == id else { return }
                    // A read failure is not a miss. Don't offer to overwrite the
                    // save, trust its contents, or fall through to online lookup.
                    syncIssue = .read
                    if existing == nil {
                        if let local, !local.lines.isEmpty { state = .loaded(local.asOriginal) }
                        else { state = .failed }
                    }
                    return
                }
            }
            if let local { await display(local,for:id); return }
            guard let online, preferences.allowsLookup(online) else { state = .unavailable; return }
            let metadata = context.metadata
            // Do not infer missing metadata from filenames or location labels.
            guard !metadata.title.isEmpty else { state = .unavailable; return }
            do {
                let result = try await provider.lyrics(for: metadata, preferences: preferences, snapshot: online)
                guard !Task.isCancelled, generation == id, preferences.allowsLookup(online) else { return }
                switch result {
                case .lyrics(let lyrics): await display(lyrics,for:id)
                case .instrumental: state = .instrumental
                case .unavailable: state = .unavailable
                }
            } catch {
                guard !Task.isCancelled, generation == id, preferences.allowsLookup(online) else { return }
                // Never surface server errors containing request URLs or metadata.
                state = .failed
            }
        }
    }

    private static func localLyrics(_ context: Context) async -> TrackLyrics? {
        let embedded = await EmbeddedLyricsReader.read(from: context.asset)
        guard !Task.isCancelled else { return nil }
        if let embedded { return TrackLyrics(contents: embedded, source: "Song file") }
        if context.spec.kind == "telegram", let saved = await context.cached?() { return saved }
        let text = await sidecar(spec: context.spec, name: context.name, offline: context.offline)
        guard !Task.isCancelled else { return nil }
        return text.map { TrackLyrics(contents: $0, source: "Lyrics file") }
    }

    private static func sidecar(spec: EngineSpec, name: String, offline: Bool) async -> String? {
        guard !(offline && spec.kind != "local"), !Task.isCancelled else { return nil }
        for path in LyricsSidecar.candidates(for: name) {
            guard !Task.isCancelled else { return nil }
            let response = try? await EngineClient.call(EngineRequest(op: "readText", spec: spec, path: path, maxBytes: 1_048_576))
            guard !Task.isCancelled else { return nil }
            guard let encoded = response?.data?.data, let data = Data(base64Encoded: encoded), data.count <= 1_048_576 else { continue }
            let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .utf16)
            if let text, !LRCParser.lines(from: text).lines.isEmpty { return text }
        }
        return nil
    }
}

/// Embedded tags of the open asset, for Now Playing and a later Music view.
/// Read once per track from the AVURLAsset PlaybackController already opened.
struct SongMetadata: Sendable {
    var title: String?
    var artist: String?
    var album: String?
    var artwork: Data?

    // Keep AVFoundation's lazy item out of SongMetadata and never copy or
    // reload it. Only one consumer can take it, with no lock held over I/O.
    final class EmbeddedArtwork: Sendable {
        private let pending: Mutex<AVMetadataItem?>

        init(_ item: sending AVMetadataItem) { pending = Mutex(item) }

        nonisolated func read() async -> Data? {
            let item: AVMetadataItem? = pending.withLock { stored in
                let value = stored
                stored = nil
                return value
            }
            guard let item, !Task.isCancelled, let data = try? await item.load(.dataValue),
                  !Task.isCancelled, !data.isEmpty, data.count <= MusicArtwork.inputLimit else { return nil }
            return data
        }
    }

    nonisolated static func prepare(from asset: AVURLAsset) async -> (SongMetadata, EmbeddedArtwork?) {
        guard let items = try? await asset.load(.commonMetadata) else { return (SongMetadata(), nil) }
        func text(_ identifier: AVMetadataIdentifier) async -> String? {
            guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: identifier).first,
                  let value = try? await item.load(.stringValue) else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        var result = SongMetadata()
        result.title = await text(.commonIdentifierTitle)
        result.artist = await text(.commonIdentifierArtist)
        result.album = await text(.commonIdentifierAlbumName)
        guard !Task.isCancelled, let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first
        else { return (result, nil) }
        return (result, EmbeddedArtwork(item))
    }

    // The catalog still needs both values before constructing its row.
    nonisolated static func load(from asset: AVURLAsset) async -> SongMetadata {
        let (tags, picture) = await prepare(from: asset)
        var result = tags
        result.artwork = await picture?.read()
        return result
    }

    /// The four values a lyrics server may receive. Missing tags stay empty:
    /// never a file name, folder, chat or account label.
    func lyricsMetadata(duration: Double?) -> LyricsMetadata {
        LyricsMetadata(
            title: LyricsMetadata.safeTag(title ?? ""),
            artist: LyricsMetadata.safeTag(artist ?? ""),
            album: LyricsMetadata.safeTag(album ?? ""),
            duration: duration ?? 0
        )
    }
}

/// Adapted from Telisten 78b7506 EmbeddedLyricsReader; see LyricsService.swift
/// for Copyright (c) 2026 Kitta Ltd and BSD-3-Clause license.
enum EmbeddedLyricsReader {
    static func read(from asset: AVURLAsset) async -> String? {
        var candidates: [String] = []
        if let text = try? await asset.load(.lyrics), !text.isEmpty { candidates.append(text) }
        for format in (try? await asset.load(.availableMetadataFormats)) ?? [] {
            guard !Task.isCancelled else { return nil }
            for item in (try? await asset.loadMetadata(for: format)) ?? [] {
                let key = (item.key as? String)?.uppercased() ?? ""
                var isLyrics = isLyricsKey(key)
                if key == "TXXX" || key == "TXX" {
                    let attributes = try? await item.load(.extraAttributes)
                    isLyrics = (attributes?[.info] as? String).map { isLyricsKey($0.uppercased()) } ?? false
                }
                if isLyrics, let text = try? await item.load(.stringValue) { candidates.append(text) }
            }
        }
        return candidates.filter { !LRCParser.lines(from: $0).lines.isEmpty }
            .sorted { LRCParser.lines(from: $0).isSynced && !LRCParser.lines(from: $1).isSynced }.first
    }

    private static func isLyricsKey(_ key: String) -> Bool {
        ["USLT", "ULT", "LYRICS", "UNSYNCEDLYRICS", "UNSYNCED LYRICS", "SYNCEDLYRICS"].contains(key)
    }
}
