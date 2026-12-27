import SwiftUI

/// The same explicit preference is available from Lyrics and Karaoke. The
/// caller checks that the menu still belongs to the current item on selection.
struct LyricTimingChoice: View {
    let saved: SyncedLyricsStore.Saved
    let choose: (Bool) -> Void

    var body: some View {
        if saved.useSyncedTiming {
            let timed = saved.original.lines.contains { $0.time != nil }
            let original: LocalizedStringKey = timed ? "Use Original Timing" : "Show Untimed Lyrics"
            Button(original) { choose(false) }
        } else {
            Button("Use Synced Timing") { choose(true) }
                .accessibilityHint("Uses the timing saved in Wharf.")
        }
    }
}

/// Presentation only. The coordinator owns the operation across section changes.
struct LyricSyncRow: View {
    @ObservedObject var lyrics: LyricsCoordinator
    let value: TrackLyrics
    var iconOnly = false
    @ObservedObject private var model = LyricModelController.shared
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var consent: Target?
    @State private var confirmRemoval = false
    @AccessibilityFocusState private var focus: Focus?

    private enum Focus: Hashable { case action, progress, cancel }

    private struct Target: Identifiable {
        let id: UUID
        let words: TrackLyrics
    }

    private func current(_ target: Target) -> Bool {
        target.id == playback.itemID && lyrics.state == .loaded(target.words)
    }

    private var needsModel: Bool { value.savedSync == nil && lyrics.canSync }

    var body: some View {
        let target = Target(id: playback.itemID, words: value)
        VStack(alignment: .leading, spacing: 0) {
            content(for: target)
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.plain)
                .foregroundStyle(LyricsInk.action)
                .tint(LyricsInk.action)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .fixedSize(horizontal: false, vertical: true)
        .task(id: needsModel) {
            guard needsModel, current(target), lyrics.syncPhase == .idle else { return }
            await model.refresh()
        }
        .sheet(item: $consent, onDismiss: { focus = lyrics.syncPhase == .idle ? .action : .progress }) { selection in
            LyricModelConsent(forSong: true) {
                guard current(selection), lyrics.canSync, selection.words.savedSync == nil else { return }
                lyrics.syncLyrics(allowDownload: true)
            }
        }
        .confirmationDialog("Remove Saved Lyrics?", isPresented: $confirmRemoval, titleVisibility: .visible) {
            Button("Remove Saved Lyrics", role: .destructive) {
                if current(target) { lyrics.removeSavedLyrics() }
            }
            Button("Cancel", role: .cancel) { focus = .action }
        } message: {
            Text("“\(playback.title)”\n\nThis removes the words and timing saved in Wharf for this recording only. Your music and original lyrics files won’t change.")
        }
        .onChange(of: lyrics.syncPhase) { _, phase in
            guard case .saved(let partial) = phase else { return }
            // Return focus only if the listener is still on this control.
            if focus != nil { focus = .action }
            let notice = partial ? String(localized: "Lyrics synced and saved in Wharf. Some lines couldn’t be synced.")
                                 : String(localized: "Lyrics synced and saved in Wharf.")
            AccessibilityNotification.Announcement(notice).post()
        }
        .onChange(of: lyrics.syncIssue) { _, issue in
            if let issue { AccessibilityNotification.Announcement(message(for: issue)).post() }
        }
    }

    @ViewBuilder private func content(for target: Target) -> some View {
        if let issue = lyrics.syncIssue, lyrics.syncPhase == .idle {
            recovery(issue, for: target)
        } else if lyrics.syncPhase == .changing {
            progress("Updating lyrics…")
        } else if let saved = value.savedSync {
            timingMenu(saved, for: target)
        } else {
            switch lyrics.syncPhase {
            case .aligning: progress("Syncing lyrics…", cancel: "Cancel Lyric Sync")
            case .saving: progress("Syncing lyrics…")
            case .idle, .preparing:
                switch model.phase {
                case .downloading(let bytes):
                    progress("Downloading model…", received: bytes, cancel: "Cancel Model Download")
                case .installing:
                    progress("Installing model…", cancel: "Cancel Installation")
                case .removing:
                    progress("Removing model…")
                case .idle where lyrics.syncPhase == .preparing:
                    progress("Checking model…", cancel: "Cancel Lyric Sync")
                case .idle where model.checking || model.inUse:
                    progress("Checking model…")
                case .idle:
                    Button { start(target) } label: { title("Sync Lyrics", symbol: "waveform") }
                        .accessibilityLabel("Sync Lyrics")
                        .accessibilityHint("Matches these words to the vocals on this device.")
                        .accessibilityIdentifier("lyric-sync")
                        .accessibilityFocused($focus, equals: .action)
                }
            case .saved, .changing: EmptyView()
            }
        }
    }

    private func start(_ target: Target) {
        guard current(target), needsModel, lyrics.syncPhase == .idle else { return }
        if model.installed || model.failure == .check {
            lyrics.syncLyrics(allowDownload: false)
        } else if model.isAvailable {
            consent = target
        }
    }

    @ViewBuilder private func title(_ text: LocalizedStringKey, symbol: String, menu: Bool = false) -> some View {
        if iconOnly {
            Image(systemName: symbol).font(.body)
                .frame(width: 44, height: 44).contentShape(Rectangle())
                .accessibilityLabel(Text(text))
        } else {
            fullTitle(text, symbol: symbol, menu: menu)
        }
    }

    private func fullTitle(_ text: LocalizedStringKey, symbol: String, menu: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).font(.body).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Text(text)
                if menu && lyrics.syncPhase == .saved(partial: true) {
                    Text("Some lines couldn’t be synced.")
                        .font(.caption).foregroundStyle(WharfColor.mutedForeground)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if menu {
                Image(systemName: "chevron.down").font(.caption.weight(.semibold)).accessibilityHidden(true)
            }
        }
        .frame(minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func timingMenu(_ saved: SyncedLyricsStore.Saved, for target: Target) -> some View {
        let timed = saved.original.lines.contains { $0.time != nil }
        let currentTitle: LocalizedStringKey = saved.useSyncedTiming ? "Synced Timing" : (timed ? "Original Timing" : "Untimed Lyrics")
        let receipt = if case .saved = lyrics.syncPhase { true } else { false }
        return Menu {
            LyricTimingChoice(saved: saved) { enabled in
                if current(target) { lyrics.setSynced(enabled) }
            }
            Divider()
            Button("Remove Saved Lyrics", systemImage: "trash", role: .destructive) {
                if current(target) { confirmRemoval = true }
            }
        } label: {
            title(receipt ? "Saved in Wharf" : currentTitle,
                  symbol: receipt ? "checkmark.circle.fill" : "waveform", menu: true)
        }
        .menuIndicator(.hidden)
        .accessibilityIdentifier("lyric-timing")
        .accessibilityLabel("Lyric Timing")
        .accessibilityValue(Text(currentTitle))
        .accessibilityFocused($focus, equals: .action)
    }

    private var adaptiveRow: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
                                     : AnyLayout(HStackLayout(spacing: 8))
    }

    private func progress(_ label: LocalizedStringKey, received: Int64? = nil,
                          cancel: LocalizedStringKey? = nil) -> some View {
        adaptiveRow {
            HStack(spacing: 7) {
                if let received, let total = LyricModelPin.current?.bytes, total > 0, (0...total).contains(received) {
                    ProgressView(value: Double(received), total: Double(total))
                        .progressViewStyle(.circular).controlSize(.small).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(label)
                        Text("\(received, format: .byteCount(style: .file, spellsOutZero: false)) of \(total, format: .byteCount(style: .file))")
                            .font(.caption).monospacedDigit()
                    }
                } else {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(label)
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(contrast == .increased ? WharfColor.mutedForeground : NowPlayingPalette.detail(scheme))
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityFocused($focus, equals: .progress)
            if let cancel {
                Button {
                    if lyrics.syncPhase == .idle { model.cancel() } // Settings owns the transfer.
                    else { lyrics.cancelSync() }
                    focus = .action
                } label: {
                    Text("Cancel").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .fixedSize()
                .accessibilityLabel(Text(cancel))
                .accessibilityFocused($focus, equals: .cancel)
            }
        }
    }

    private func message(for issue: LyricsCoordinator.SyncIssue) -> String {
        switch issue {
        case .model(let problem): problem.message
        case .noMatch: String(localized: "Wharf couldn’t match these lyrics to the vocals.")
        case .analysis: String(localized: "Couldn’t Sync Lyrics\nYour original lyrics are still available.")
        case .save: String(localized: "Couldn’t Save Synced Lyrics\nYour original lyrics haven’t changed.")
        case .remove: String(localized: "Couldn’t Remove Saved Lyrics")
        case .change: String(localized: "Couldn’t Change Lyric Timing")
        case .read: String(localized: "Couldn’t read saved timing. Showing the original lyrics.")
        }
    }

    private func recovery(_ issue: LyricsCoordinator.SyncIssue, for target: Target) -> some View {
        let retry = issue != .noMatch && issue != .model(.unavailable) && issue != .model(.busy)
        let download = issue == .model(.verification) || issue == .model(.installation)
        return adaptiveRow {
            Text(message(for: issue))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(WharfColor.error)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 4) {
                if retry {
                    Button {
                        guard current(target), lyrics.syncIssue == issue else { return }
                        switch issue {
                        case .read: lyrics.retry()
                        case .save: lyrics.retrySave()
                        case .remove: lyrics.removeSavedLyrics()
                        case .change:
                            if let saved = value.savedSync { lyrics.setSynced(!saved.useSyncedTiming) }
                        case .analysis, .model: start(target)
                        case .noMatch: break
                        }
                    } label: {
                        let label: LocalizedStringKey = download ? "Download Again" : "Try Again"
                        Text(label).frame(minHeight: 44).contentShape(Rectangle())
                    }
                    .accessibilityFocused($focus, equals: .action)
                }
                Button {
                    guard current(target), lyrics.syncIssue == issue else { return }
                    lyrics.syncIssue = nil
                    focus = .action
                } label: {
                    Group {
                        if retry { Image(systemName: "xmark") } else { Text("OK") }
                    }
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(retry ? Text("Dismiss") : Text("OK"))
            }
            .fixedSize()
        }
    }
}
