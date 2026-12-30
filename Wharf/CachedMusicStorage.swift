import AVFoundation
import SwiftUI

/// Asking for a change never writes through the picker. In particular, querying
/// the effect of a lower limit must not fence a writer or evict any tracks.
enum CachedMusicConfirmation: Equatable {
    case turnOff, reduce(Int64), stopTransfer(Int64), clear

    @MainActor static func changingLimit(to bytes: Int64, in store: OfflinePlaybackStore, stopsTransfer: Bool = false) -> Self? {
        guard bytes < store.limitBytes else { return nil }
        if bytes == 0 { return store.canClear || store.pendingRemoval || stopsTransfer ? .turnOff : nil }
        // The store trims published copies, not the reported usage (which can
        // include a stage or an already retired copy held by the player).
        if store.loadFailed { return .reduce(bytes) }
        var remaining = bytes
        for entry in store.entries {
            let size = store.retainedSize(of: entry)
            if size > remaining { return .reduce(bytes) }
            remaining -= size
        }
        // Lowering the limit also fences a transfer even when all published
        // tracks fit. Don't tell the user we'll be removing tracks in this case.
        return stopsTransfer ? .stopTransfer(bytes) : nil
    }

    var title: Text {
        switch self {
        case .turnOff: Text("Turn Off Music Caching?")
        case .reduce(let bytes), .stopTransfer(let bytes): Text("Reduce Music Cache to \(PlaybackCacheLimit.formattedBytes(bytes))?")
        case .clear: Text("Clear Music Cache?")
        }
    }

    var action: LocalizedStringKey {
        switch self {
        case .turnOff: "Turn Off and Clear"
        case .reduce, .stopTransfer: "Reduce Limit"
        case .clear: "Clear Music Cache"
        }
    }

    static func transferWarning(current: Bool, queued: Bool, automaticCurrent: Bool = false) -> String? {
        switch (current, queued) {
        case (true, true) where automaticCurrent: String(localized: "This also cancels current and queued cache transfers.")
        case (true, true): String(localized: "This also cancels current and queued cache transfers. The tracks will stay in your playlists.")
        case (false, true): String(localized: "This also cancels queued cache transfers. The tracks will stay in your playlists.")
        case (true, false): String(localized: "This also stops the current cache transfer.")
        case (false, false): nil
        }
    }

    func message(playing: Bool, stopsTransfer: Bool, queued: Bool = false, automaticCurrent: Bool = false) -> String {
        let message: String = switch self {
        case .turnOff:
            String(localized: "Wharf will clear cached music. Your downloads, original files, history and playlists won’t change.")
        case .reduce:
            String(localized: "Wharf will remove some cached tracks to make room. Your downloads won’t change.")
        case .stopTransfer:
            String(localized: "Your downloads won’t change.")
        case .clear:
            String(localized: "This removes cached tracks, covers and lyrics. Your playlists, downloaded files and saved synced lyrics won’t change.")
        }
        var sentences = [message]
        if let warning = Self.transferWarning(current: stopsTransfer, queued: queued, automaticCurrent: automaticCurrent) {
            sentences.append(warning)
        }
        if playing { sentences.append(String(localized: "The current track will keep playing.")) }
        return sentences.joined(separator: " ")
    }
}

/// The same measured usage, cleanup state and clear action in Settings and
/// Cached Music. The list doesn't offer a second limit picker.
struct CachedMusicStorage: View {
    enum Placement { case settings, list, shortcut }
    var placement: Placement = .settings
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var viewer: ViewerCenter
    @AccessibilityFocusState private var usageFocused: Bool
    @State private var confirmation: CachedMusicConfirmation?

    private var store: OfflinePlaybackStore { model.offlinePlayback }
    private var canClear: Bool { store.limitBytes > 0 && (store.canClear || store.hasQueuedTransfers) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if placement != .list {
                settingsHeader("Music Cache")
                limitPicker
                if store.limitBytes > 0 {
                    settingsSeparator()
                    Toggle(isOn: cacheAsYouPlay) {
                        Text("Cache as You Play").font(.body).fixedSize(horizontal: false, vertical: true)
                    }
                    .toggleStyle(SettingsSwitchStyle())
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("cache-as-you-play")
                    footnote("Wharf can cache Telegram songs as you play them. Any extra download for this uses Wi-Fi. Turning this off won’t clear cached songs.")
                } else {
                    footnote("Choose a limit to cache Telegram songs.")
                }
                settingsSeparator()
            }
            usage
            if store.loadFailed {
                footnote("Couldn’t Load Cached Music")
                Button("Try Again") { model.reconcileCachedMusic() }
                    .buttonStyle(.wharfRowAction)
                    .padding(.horizontal, 16)
            } else if store.pendingRemoval {
                if let id = viewer.playback.offlineEntryID, !store.entries.contains(where: { $0.id == id }) {
                    footnote("Wharf will free the space when the track is no longer in use.")
                } else if model.automaticTelegramWriter?.claimed != false {
                    // Discarding an unfinished automatic transfer does not clear cached songs.
                    footnote("Clearing cached music…")
                }
            }
            if placement == .settings && store.limitBytes > 0 {
                settingsSeparator()
                NavigationLink {
                    CachedMusicList()
                } label: {
                    HStack {
                        Text("Cached Music").fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary).accessibilityHidden(true)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("manage-cached-music")
            }
            if canClear {
                settingsSeparator()
                Button(role: .destructive) { confirmation = .clear } label: {
                    Text("Clear Music Cache")
                        .foregroundStyle(WharfColor.error)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("clear-music-cache")
            }
            if placement != .list && store.limitBytes > 0 {
                footnote("Wharf caches eligible Telegram songs you add to local playlists. Wharf or your device may remove cached songs to free up space. To keep a file, choose Download… in the original track’s menu.")
            }
        }
        .onAppear {
            // CachedMusicList owns the refresh while its footer is conditional.
            if placement != .list { model.reconcileCachedMusic() }
        }
        .alert(confirmation?.title ?? Text(""), isPresented: isConfirming, presenting: confirmation) { request in
            Button(request.action, role: .destructive) { apply(request) }
            Button("Cancel", role: .cancel) { }
        } message: { request in
            let playback = viewer.playback
            let playing = playback.offlineEntryID != nil && !playback.isRoutedVideo && playback.player.timeControlStatus == .playing
            Text(verbatim: request.message(playing: playing, stopsTransfer: store.hasAdmittedWriter,
                                           queued: store.hasQueuedTransfers, automaticCurrent: model.automaticTelegramWriter?.claimed == false))
        }
    }

    private func footnote(_ text: LocalizedStringKey) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(WharfColor.mutedForeground)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 12)
    }

    private var limitPicker: some View {
        Menu {
            Picker("Music Cache Limit", selection: limit) {
                ForEach(PlaybackCacheLimit.choices, id: \.self) { bytes in
                    PlaybackCacheLimit.label(bytes).tag(bytes)
                }
            }
            .pickerStyle(.inline)
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text("Music Cache Limit").fixedSize()
                    Spacer(minLength: 8)
                    limitValue.fixedSize()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Music Cache Limit")
                    limitValue
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .font(.body)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Music Cache Limit")
        .accessibilityValue(PlaybackCacheLimit.label(store.limitBytes))
        .accessibilityHint("Sets a space limit or turns music caching off.")
        .accessibilityIdentifier("music-cache-limit")
    }

    private var limitValue: some View {
        HStack(spacing: 6) {
            PlaybackCacheLimit.label(store.limitBytes)
            Image(systemName: "chevron.up.chevron.down").font(.footnote.weight(.semibold))
        }
        .foregroundStyle(SettingsColor.value)
    }

    // Bind the number to its unit only in the displayed quantity. Leave the
    // formatter's grouping, precision, order and any nonbreaking spaces intact.
    private func usageAmount(_ bytes: Int64) -> String {
        PlaybackCacheLimit.formattedBytes(bytes).replacingOccurrences(
            of: #"(?<=\p{Nd}) (?=\p{L})|(?<=\p{L}) (?=\p{Nd})"#,
            with: "\u{00A0}", options: .regularExpression
        )
    }

    private var usage: some View {
        Group {
            if !store.loadFailed, let bytes = store.usedBytes {
                if store.limitBytes > 0 {
                    Text("\(usageAmount(bytes)) of \(usageAmount(store.limitBytes)) used")
                        .accessibilityLabel("\(spoken(bytes)) of \(spoken(store.limitBytes)) used")
                } else {
                    Text("\(usageAmount(bytes)) used")
                        .accessibilityLabel("\(spoken(bytes)) used")
                }
            } else {
                Text("Storage usage unavailable")
            }
        }
        .font(.body.monospacedDigit())
        .foregroundStyle(SettingsColor.value)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityFocused($usageFocused)
        .accessibilityIdentifier("music-cache-usage")
    }

    private func spoken(_ bytes: Int64) -> String {
        let unit: UnitInformationStorage = switch bytes {
        case 1_000_000_000...: .gigabytes
        case 1_000_000...: .megabytes
        case 1_000...: .kilobytes
        default: .bytes
        }
        let size = Measurement(value: Double(bytes), unit: UnitInformationStorage.bytes).converted(to: unit)
        return size.formatted(.measurement(width: .wide, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(0...2))))
    }

    private var cacheAsYouPlay: Binding<Bool> {
        Binding(get: { store.automaticallyCacheTelegramMusic }, set: { store.setAutomaticallyCacheTelegramMusic($0) })
    }

    private var limit: Binding<Int64> {
        Binding(get: { store.limitBytes }, set: { bytes in
            guard bytes != store.limitBytes else { return }
            if let request = CachedMusicConfirmation.changingLimit(to: bytes, in: store,
                                                                  stopsTransfer: store.hasAdmittedWriter || store.hasQueuedTransfers) {
                confirmation = request
            } else {
                store.setLimit(bytes)
            }
        })
    }

    private var isConfirming: Binding<Bool> {
        Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } })
    }

    private func apply(_ request: CachedMusicConfirmation) {
        switch request {
        case .turnOff: store.setLimit(0)
        case .reduce(let bytes): store.setLimit(bytes)
        case .stopTransfer(let bytes):
            // A transfer can finish while its confirmation is on screen.
            // Consent to stop it isn't consent to evict a published track.
            if let eviction = CachedMusicConfirmation.changingLimit(to: bytes, in: store) {
                Task { @MainActor in
                    await Task.yield()
                    if confirmation == nil { confirmation = eviction }
                }
                return
            }
            store.setLimit(bytes)
        case .clear:
            guard canClear else { return }
            store.clear()
        }
        Task { @MainActor in
            await Task.yield()
            usageFocused = true
        }
    }
}
