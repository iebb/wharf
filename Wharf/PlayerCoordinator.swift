import AVFoundation
import Combine
import Foundation

@MainActor
final class LyricsPreferences: ObservableObject {
    static let shared = LyricsPreferences()
    static let changed = Notification.Name("WharfLyricsPreferencesChanged")
    @Published var lookUpOnline: Bool {
        didSet {
            UserDefaults.standard.set(lookUpOnline, forKey: Self.lookupKey)
            NotificationCenter.default.post(name: Self.changed, object: nil)
        }
    }
    @Published private(set) var serverURL: URL

    private init() {
        lookUpOnline = Self.storedLookup()
        serverURL = UserDefaults.standard.string(forKey: "lyrics.serverURL")
            .flatMap(LyricsServerConfiguration.normalizedURL(from:)) ?? LyricsServerConfiguration.defaultURL
    }

    /// `lyrics.lookupOnline`. A value already stored as `lyrics.lookUpOnline` moves across
    /// once, so turning lookup off is not forgotten.
    nonisolated static let lookupKey = "lyrics.lookupOnline"

    nonisolated static func storedLookup(_ defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: lookupKey) == nil, let previous = defaults.object(forKey: "lyrics.lookUpOnline") as? Bool {
            defaults.set(previous, forKey: lookupKey)
        }
        return defaults.object(forKey: lookupKey) as? Bool ?? true
    }

    func setServer(_ url: URL) {
        guard let normalized = LyricsServerConfiguration.normalizedURL(from: url.absoluteString) else { return }
        serverURL = normalized
        UserDefaults.standard.set(normalized.absoluteString, forKey: "lyrics.serverURL")
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }
}

/// Owned by PlaybackController, independent from the player surface's lifetime.
/// Receives its already-open asset, so lyric inspection never starts a second
/// audio download or replaces the AVPlayer / AirPlay item.
@MainActor
final class LyricsCoordinator: ObservableObject {
    @Published private(set) var state: LyricsLoadState = .idle
    private var task: Task<Void, Never>?
    private var generation = UUID()
    private var context: Context?
    private var preferencesSubscription: AnyCancellable?

    private struct Context {
        let asset: AVURLAsset
        let spec: EngineSpec
        let name: String
        let metadata: LyricsMetadata
        let offline: Bool
    }

    init() {
        preferencesSubscription = NotificationCenter.default.publisher(for: LyricsPreferences.changed).sink { [weak self] _ in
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
        let online = LyricsPreferences.shared.lookUpOnline && !context.offline
        let server = LyricsPreferences.shared.serverURL
        task = Task { [weak self] in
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
            guard online else { state = .unavailable; return }
            let metadata = context.metadata
            // Do not infer missing metadata from filenames or location labels.
            guard !metadata.title.isEmpty else { state = .unavailable; return }
            do {
                let result = try await LRCLIBProvider(serverURL: server).lyrics(for: metadata)
                guard !Task.isCancelled, generation == id, LyricsPreferences.shared.lookUpOnline else { return }
                switch result {
                case .lyrics(let lyrics): state = .loaded(lyrics)
                case .instrumental: state = .instrumental
                case .unavailable: state = .unavailable
                }
            } catch {
                guard !Task.isCancelled, generation == id else { return }
                // Never surface server errors containing request URLs or metadata.
                state = .failed
            }
        }
    }

    private static func sidecar(spec: EngineSpec, name: String, offline: Bool) async -> String? {
        guard !(offline && spec.kind != "local"), !Task.isCancelled else { return nil }
        let basename = (name as NSString).lastPathComponent
        guard basename == name else { return nil }
        let stem = (basename as NSString).deletingPathExtension
        for suffix in ["lrc", "LRC"] {
            guard !Task.isCancelled else { return nil }
            let response = try? await EngineClient.call(EngineRequest(op: "readText", spec: spec, path: stem + "." + suffix, maxBytes: 1_048_576))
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

    nonisolated static func load(from asset: AVURLAsset) async -> SongMetadata {
        guard let items = try? await asset.load(.commonMetadata) else { return SongMetadata() }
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
        if let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first {
            result.artwork = try? await item.load(.dataValue)
        }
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
