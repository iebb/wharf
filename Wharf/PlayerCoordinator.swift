import AVFoundation
import Combine
import Foundation
import Synchronization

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
    #if DEBUG && targetEnvironment(simulator)
    var beforeEmbeddedRead: (@Sendable () async throws -> Void)?
    #endif
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var context: Context?
    private var preferencesSubscription: AnyCancellable?
    private let preferences: LyricsPreferences
    private let provider: LRCLIBProvider

    private struct Context {
        let asset: AVURLAsset
        let spec: EngineSpec
        let name: String
        let metadata: LyricsMetadata
        let offline: Bool
    }

    init(preferences: LyricsPreferences = .shared, provider: LRCLIBProvider = LRCLIBProvider()) {
        self.preferences = preferences
        self.provider = provider
        preferencesSubscription = preferences.changes.sink { [weak self] in
            MainActor.assumeIsolated { self?.reload() }
        }
    }

    deinit {
        task?.cancel()
    }

    /// Call immediately on a track switch, close or playback failure.
    func cancel() {
        generation = UUID()
        task?.cancel()
        task = nil
        context = nil
        state = .idle
    }

    /// `spec` is rooted at the audio file's containing directory, exactly like
    /// StreamSession.open; `name` is the listed file name and is used only to
    /// read the same-folder sidecar through the engine, never sent online.
    func start(asset: AVURLAsset, spec: EngineSpec, name: String, metadata: LyricsMetadata, offline: Bool = false) {
        cancel()
        context = Context(asset: asset, spec: spec, name: name, metadata: metadata, offline: offline)
        reload()
    }

    func retry() { reload() }

    private func reload() {
        generation = UUID()
        let id = generation
        task?.cancel()
        guard let context else { state = .idle; return }
        state = .loading
        let online = preferences.lookUpOnline && !context.offline ? preferences.snapshot : nil
        task = Task { [weak self] in
            #if DEBUG && targetEnvironment(simulator)
            if let delay = self?.beforeEmbeddedRead {
                do { try await delay() } catch { return }
                guard !Task.isCancelled else { return }
            }
            #endif
            let embedded = await EmbeddedLyricsReader.read(from: context.asset)
            guard let self, !Task.isCancelled, generation == id else { return }
            if let embedded {
                state = .loaded(TrackLyrics(contents: embedded, source: "Song file"))
                return
            }
            let sidecar = await Self.sidecar(spec: context.spec, name: context.name, offline: context.offline)
            guard !Task.isCancelled, generation == id else { return }
            if let sidecar {
                state = .loaded(TrackLyrics(contents: sidecar, source: "Lyrics file"))
                return
            }
            guard let online, preferences.allowsLookup(online) else { state = .unavailable; return }
            let metadata = context.metadata
            // Do not infer missing metadata from filenames or location labels.
            guard !metadata.title.isEmpty else { state = .unavailable; return }
            do {
                let result = try await provider.lyrics(for: metadata, preferences: preferences, snapshot: online)
                guard !Task.isCancelled, generation == id, preferences.allowsLookup(online) else { return }
                switch result {
                case .lyrics(let lyrics): state = .loaded(lyrics)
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
