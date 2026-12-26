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
                    PlaylistOfflineLabel()
                } else {
                    Text("Unavailable")
                }
            }
            .font(.footnote)
            .foregroundStyle(WharfColor.mutedForeground)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("playlist-cache-note")
        }
    }

    @ViewBuilder private var telegramNote: some View {
        switch model.localPlaylists.musicCache.status(for: track) {
        case .ready:
            PlaylistOfflineLabel()
        case .waiting, .caching:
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

private struct PlaylistOfflineLabel: View {
    var body: some View {
        WharfStatusLabel("Ready to Play Offline", systemImage: "checkmark.circle.fill", tone: .success)
            .labelStyle(.titleAndIcon)
            .accessibilityLabel("Ready to Play Offline")
    }
}

/// Keep transfer controls outside the Play button. A failed download doesn't
/// disable streaming, and an unavailable Play action mustn't disable Storage.
struct PlaylistCacheRow: View {
    let track: LocalPlaylistTrack
    let openStorage: () -> Void
    @EnvironmentObject private var model: AppModel
    @Environment(\.dynamicTypeSize) private var textSize

    private var cache: PlaylistMusicCache { model.localPlaylists.musicCache }

    var body: some View {
        if track.isCurrent(in: model) {
            VStack(alignment: .leading, spacing: 4) {
                if track.isTelegram {
                    telegramStatus
                } else {
                    // Only shown for local rows that passed the playlist's filesystem check.
                    PlaylistOfflineLabel()
                }
            }
            .font(.footnote)
            .foregroundStyle(WharfColor.mutedForeground)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, textSize >= .xLarge ? 0 : 64)
            .padding(.bottom, 8)
        }
    }

    @ViewBuilder private var telegramStatus: some View {
        switch cache.status(for: track) {
        case .ready:
            PlaylistOfflineLabel()
        case .waiting:
            PlaylistCacheProgress(track: track, waiting: true, fraction: nil)
        case .caching(let fraction):
            PlaylistCacheProgress(track: track, waiting: false, fraction: fraction)
        case .off:
            Text("Music Cache is off.")
            storageButton
        case .offline:
            Text("Not Cached")
        case .failed:
            WharfStatusLabel("Couldn’t Cache Track", systemImage: "exclamationmark.circle", tone: .failure)
                .labelStyle(.titleAndIcon)
            Text("The track is still in your playlist.")
            recovery(failed: true)
        case nil:
            Text("Not Cached")
            if cache.canRetry(track) { recovery(failed: false) }
        }
    }

    @ViewBuilder private func recovery(failed: Bool) -> some View {
        let limit = model.offlinePlayback.limitBytes
        if model.offlinePlayback.loadFailed {
            Text("Couldn’t Load Cached Music")
            storageButton
        } else if let bytes = track.resolve(in: model)?.file.size, bytes > limit {
            Text("This track is larger than your \(PlaybackCacheLimit.formattedBytes(limit)) music cache limit.")
            if PlaybackCacheLimit.choices.contains(where: { $0 >= bytes }) { storageButton }
        } else if cache.canRetry(track) {
            Button(failed ? LocalizedStringKey("Try Again") : "Cache for Offline Playback") {
                cache.retry(track)
            }
            .buttonStyle(.wharfRowAction)
            .accessibilityValue(Text(verbatim: track.title))
            .accessibilityIdentifier("playlist-cache-retry-\(track.id.uuidString)")
        }
    }

    private var storageButton: some View {
        Button("Open Storage", action: openStorage)
            .buttonStyle(.wharfRowAction)
            .accessibilityIdentifier("playlist-cache-storage-\(track.id.uuidString)")
    }
}

private struct PlaylistCacheProgress: View {
    let track: LocalPlaylistTrack
    let waiting: Bool
    let fraction: Double?
    @EnvironmentObject private var model: AppModel
    @State private var receivedBytes = false

    private var stage: LocalizedStringKey {
        if waiting { return "Caching…" }
        if let fraction { return fraction < 1 ? "Caching…" : "Checking track…" }
        return receivedBytes ? "Checking track…" : "Checking permission…"
    }

    var body: some View {
        HStack(spacing: 8) {
            ProgressView(value: fraction).progressViewStyle(.circular).controlSize(.small)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(stage)
                if let fraction, fraction < 1 {
                    Text(fraction, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button {
                model.localPlaylists.musicCache.cancel(track)
            } label: {
                Label("Cancel Transfer", systemImage: "xmark.circle")
                    .labelStyle(.iconOnly).font(.title3)
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.wharfRowAction)
            .accessibilityLabel("Cancel Transfer for \(track.title)")
            .accessibilityIdentifier("playlist-cache-cancel-\(track.id.uuidString)")
        }
        .onChange(of: fraction, initial: true) { _, progress in
            if progress != nil && !receivedBytes { receivedBytes = true }
        }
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
