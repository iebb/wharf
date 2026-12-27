import SwiftUI

/// The same read-only disclosure precedes both ways of committing an Add.
/// A playlist draft alone isn't proof that this format can be exported.
struct PlaylistCacheNote: View {
    let track: LocalPlaylistTrack
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if track.isCurrent(in: model) {
            VStack(alignment: .leading, spacing: 4) {
                if track.isTelegram {
                    telegramNote
                } else if track.localIssue(root: model.localRoot) == nil {
                    Text("Ready to Play Offline")
                } else {
                    Text("Unavailable")
                }
            }
            .font(.footnote)
            .foregroundStyle(PlaylistStyle.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("playlist-cache-note")
        }
    }

    @ViewBuilder private var telegramNote: some View {
        switch model.localPlaylists.musicCache.status(for: track) {
        case .ready:
            Text("Ready to Play Offline")
        case .waiting:
            Text("Queued")
        case .caching:
            Text("Caching…")
        case .off:
            Text("Music Cache is off. You can still add this track to the playlist.")
        case .offline:
            Text("Not Cached")
        case .failed, nil:
            if let request = track.cacheRequest(in: model) {
                let limit = model.offlinePlayback.limitBytes
                if let bytes = request.file.size, bytes > limit {
                    Text("This track is larger than your \(PlaybackCacheLimit.formattedBytes(limit)) music cache limit.")
                } else {
                    Text("Wharf will cache this track for offline playback.")
                    if let bytes = request.file.size, bytes > 0 {
                        Text("Download: \(PlaybackCacheLimit.formattedBytes(bytes))").monospacedDigit()
                    }
                }
            } else {
                Text("Not Cached")
            }
        }
    }
}

/// Separate the status spoken with Play from its optional, independently
/// actionable remedy. A percentage change is not a new announcement.
struct PlaylistSongStatus {
    enum Action: Equatable { case cancel, retry, cache, storage }
    var title: String?
    var detail: String?
    var reason: String?
    var progress: Double?
    var failed = false
    var action: Action?

    @MainActor init(track: LocalPlaylistTrack, playable: Bool?, model: AppModel) {
        if !track.isTelegram {
            if playable == true { title = String(localized: "Ready to Play Offline") }
            return
        }
        let cache = model.localPlaylists.musicCache
        let status = cache.status(for: track)
        switch status {
        case .ready:
            title = String(localized: "Ready to Play Offline")
        case .waiting:
            title = String(localized: "Queued")
            action = .cancel
        case .caching(let fraction):
            if let fraction {
                if fraction < 1 {
                    title = String(localized: "Caching…")
                    progress = fraction
                } else { title = String(localized: "Checking track…") }
            } else { title = String(localized: "Checking permission…") }
            action = .cancel
        case .off:
            title = String(localized: "Music Cache is off.")
            action = .storage
        case .offline:
            title = String(localized: "Not Cached")
        case .failed, nil:
            if playable == false, !model.offline {
                title = String(localized: "Unavailable")
                return
            }
            failed = status == .failed
            if failed {
                title = String(localized: "Couldn’t Cache Track")
                detail = String(localized: "The track is still in your playlist.")
            } else { title = String(localized: "Not Cached") }
            let canRetry = cache.canRetry(track)
            // Saved rows don't retain a live export request. Never reconstruct
            // one, or suggest a transfer for a masked or unsupported source.
            let file = track.resolve(in: model)?.file
            let suggestSource = !failed && !canRetry && playable == true && !model.offline
                && file?.telegramSource != nil && file.map { TelegramMusicSave.supportsName($0.name) } == true
            guard failed || canRetry || suggestSource else { return }
            let limit = model.offlinePlayback.limitBytes
            if model.offlinePlayback.loadFailed {
                reason = String(localized: "Couldn’t Load Cached Music")
                action = .storage
            } else if let bytes = file?.size, bytes > limit {
                reason = String(localized: "This track is larger than your \(PlaybackCacheLimit.formattedBytes(limit)) music cache limit.")
                if PlaybackCacheLimit.choices.contains(where: { $0 >= bytes }) { action = .storage }
            } else if canRetry {
                action = failed ? .retry : .cache
            } else if suggestSource {
                detail = String(localized: "In the original chat, open the track’s menu and choose Cache for Offline Playback if available.")
            }
        }
    }

    var spoken: String {
        [title, progress?.formatted(.percent.precision(.fractionLength(0))), detail, reason]
            .compactMap { $0 }.joined(separator: ", ")
    }

    @MainActor @ViewBuilder var caption: some View {
        if let title {
            VStack(alignment: .leading, spacing: 2) {
                if let progress {
                    Text("\(title) \(progress, format: .percent.precision(.fractionLength(0)))").monospacedDigit()
                } else {
                    Text(verbatim: title).fontWeight(failed ? .semibold : .regular)
                        .foregroundStyle(failed ? PlaylistStyle.error : PlaylistStyle.secondary)
                }
                if let detail { Text(verbatim: detail) }
                if let reason { Text(verbatim: reason) }
            }
            .font(.footnote).foregroundStyle(PlaylistStyle.secondary)
        }
    }
}

/// A failed download doesn't disable streaming. Conversely a disabled Play
/// button shouldn't block Cancel, retry, or the storage shortcut.
struct PlaylistCacheRow: View {
    let track: LocalPlaylistTrack
    let current: Bool
    let playable: Bool?
    let focused: AccessibilityFocusState<UUID?>.Binding
    let play: () -> Void
    let openStorage: () -> Void
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let status = current ? PlaylistSongStatus(track: track, playable: playable, model: model) : nil
        let stacked = textSize >= .xLarge || status?.action == .cache || status?.action == .storage
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                             : AnyLayout(HStackLayout(spacing: 12))
        VStack(alignment: .leading, spacing: 3) {
            layout {
                Button(action: play) {
                    PlaylistSong(track: track, current: current, status: status)
                }
                .buttonStyle(.plain)
                .disabled(!current || playable != true)
                .accessibilityLabel(current ? Text("Play \(track.title)") : Text("Unavailable"))
                .accessibilityHint(current && playable == true ? Text("Plays from this track in playlist order.") : Text(""))
                .accessibilityIdentifier("playlist-track-\(track.id.uuidString)")
                .accessibilityFocused(focused, equals: track.id)
                if let action = status?.action {
                    control(action)
                        .buttonStyle(PlaylistRecoveryStyle())
                        .fixedSize(horizontal: !stacked, vertical: true)
                        .padding(.leading, stacked && !textSize.isAccessibilitySize ? 64 : 0)
                }
            }
            if playable == false, track.needsSourceChat(in: model) {
                Text("Open the source chat in Wharf, then return here.")
                    .font(.footnote).foregroundStyle(PlaylistStyle.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("playlist-open-source-chat-\(track.id.uuidString)")
            }
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, minHeight: 78, alignment: .leading)
        .onChange(of: status?.title) { previous, next in
            guard phase == .active, current, previous != nil, let next, track.isTelegram,
                  track.isCurrent(in: model) else { return }
            let announcement = status?.failed == true ? status?.spoken ?? next : next
            AccessibilityNotification.Announcement(String(localized: "\(track.title), \(announcement)")).post()
        }
    }

    @ViewBuilder private func control(_ action: PlaylistSongStatus.Action) -> some View {
        switch action {
        case .cancel:
            Button {
                model.localPlaylists.musicCache.cancel(track)
            } label: {
                Label("Cancel Transfer", systemImage: "xmark.circle")
                    .labelStyle(.iconOnly).font(.title3)
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Cancel Transfer for \(track.title)")
            .accessibilityIdentifier("playlist-cache-cancel-\(track.id.uuidString)")
        case .storage:
            Button("Open Storage", action: openStorage)
                .accessibilityIdentifier("playlist-cache-storage-\(track.id.uuidString)")
        case .retry, .cache:
            Button(action == .retry ? LocalizedStringKey("Try Again") : "Cache for Offline Playback") {
                model.localPlaylists.musicCache.retry(track)
            }
            .accessibilityValue(Text(verbatim: track.title))
            .accessibilityIdentifier("playlist-cache-retry-\(track.id.uuidString)")
        }
    }
}

private struct PlaylistRecoveryStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .multilineTextAlignment(.leading)
            .foregroundStyle(PlaylistStyle.accent)
            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}

struct PlaylistStorageShortcut: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView { CachedMusicStorage(placement: .shortcut).wharfCard().padding(20) }
                .background(WharfColor.page)
                .navigationTitle("Storage")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
    }
}
