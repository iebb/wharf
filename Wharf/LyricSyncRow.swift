import SwiftUI
import UIKit

extension SyncedLyricsStore.Saved {
    enum PartialTiming: Equatable, Sendable {
        case lineStarts, untimed, mixed

        var note: String {
            switch self {
            case .lineStarts:
                String(localized: "Some lines keep their original start times but don’t light up word by word.")
            case .untimed:
                String(localized: "Some lines have no timing. You can still read them in Lyrics.")
            case .mixed:
                String(localized: "Some lines keep only their original start times. Others have no timing but are still in Lyrics.")
            }
        }
    }

    /// The store validates one slot per original occurrence. Display-only rows
    /// and the selected playback clock are not part of that pairing.
    var partialTiming: PartialTiming? {
        var missing: PartialTiming?
        for (line, timing) in zip(original.lines, alignment.lines) {
            guard timing == nil, SyncedLyricsStore.isLyricRow(line.text) else { continue }
            let kind: PartialTiming = line.time == nil ? .untimed : .lineStarts
            if let missing, missing != kind { return .mixed }
            missing = kind
        }
        return missing
    }
}

/// The same explicit preference is available from Lyrics and Karaoke. The
/// caller checks that the menu still belongs to the current item on selection.
struct LyricTimingChoice: View {
    let saved: SyncedLyricsStore.Saved
    let choose: (Bool) -> Void
    let partial: SyncedLyricsStore.Saved.PartialTiming?
    private let repair: (() -> Void)?

    init(saved: SyncedLyricsStore.Saved, repair: (() -> Void)? = nil, choose: @escaping (Bool) -> Void) {
        self.saved = saved
        self.choose = choose
        self.repair = repair
        partial = saved.partialTiming
    }

    var body: some View {
        if let partial {
            let note = Text(partial.note)
            Section(header: note) {
                choice.accessibilityValue(note)
                if saved.useSyncedTiming, let repair {
                    Button("Sync Lyrics Again", action: repair)
                }
            }
        } else {
            choice
        }
    }

    @ViewBuilder private var choice: some View {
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

struct LyricTimingMenu: View {
    let saved: SyncedLyricsStore.Saved
    let iconOnly: Bool
    let receipt: Bool
    let repair: (() -> Void)?
    let choose: (Bool) -> Void
    let remove: () -> Void

    var body: some View {
        let timed = saved.original.lines.contains { $0.time != nil }
        let currentTitle: LocalizedStringKey = saved.useSyncedTiming ? "Synced Timing" : (timed ? "Original Timing" : "Untimed Lyrics")
        let choice = LyricTimingChoice(saved: saved, repair: repair, choose: choose)
        Menu {
            choice
            Divider()
            Button("Remove Saved Lyrics", systemImage: "trash", role: .destructive, action: remove)
        } label: {
            LyricSyncTitle(text: receipt ? "Saved in Wharf" : currentTitle, iconOnly: iconOnly, menu: true,
                           receipt: receipt, partial: saved.useSyncedTiming && choice.partial != nil)
        }
        .menuIndicator(.hidden)
        .accessibilityIdentifier("lyric-timing")
        .accessibilityLabel("Lyric Timing")
        .accessibilityValue(choice.partial.map { Text("\(Text(currentTitle)). \(Text($0.note))") } ?? Text(currentTitle))
    }
}

private struct LyricSyncTitle: View {
    let text: LocalizedStringKey
    let iconOnly: Bool
    var menu = false
    var receipt = false
    var partial = false

    private static let badgedWaveform = "waveform.badge.exclamationmark"
    private static let hasBadge = UIImage(systemName: badgedWaveform) != nil

    // The plain symbol always reserves the same width for the reader’s fit check.
    @ViewBuilder private var symbol: some View {
        if receipt {
            Image(systemName: "checkmark.circle.fill")
        } else if partial && Self.hasBadge {
            Image(systemName: "waveform").hidden().overlay {
                Image(systemName: Self.badgedWaveform).resizable().scaledToFit()
                    .symbolRenderingMode(.monochrome)
            }
        } else {
            Image(systemName: "waveform").overlay(alignment: .bottomTrailing) {
                if partial {
                    Image(systemName: "exclamationmark.circle.fill")
                        .symbolRenderingMode(.monochrome)
                        .font(.caption2.bold()).imageScale(.small)
                        .background(.background, in: Circle())
                }
            }
        }
    }

    var body: some View {
        if iconOnly {
            symbol.font(.body)
                .frame(width: 44, height: 44).contentShape(Rectangle())
                .accessibilityLabel(Text(text))
        } else {
            HStack(spacing: 7) {
                symbol.font(.body).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(text)
                    if receipt && partial {
                        Text("Not all lines have word timing.")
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
    }
}

/// Presentation only. The coordinator owns the operation across section changes.
struct LyricSyncRow: View {
    @ObservedObject var lyrics: LyricsCoordinator
    let value: TrackLyrics
    var iconOnly = false
    var allowsRepair = true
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

    private var canStart: Bool { value.savedSync == nil && lyrics.canSync }

    private var repairCandidate: Bool {
        allowsRepair && value.savedSync?.useSyncedTiming == true && lyrics.canRepairTiming
    }

    private func canRepair(_ target: Target) -> Bool {
        repairCandidate && model.installed && !model.busy && !model.checking &&
            lyrics.syncPhase == .idle && lyrics.syncIssue == nil && current(target)
    }

    private func repairAction(for target: Target) -> (() -> Void)? {
        guard canRepair(target) else { return nil }
        return {
            // The recording or model can change while the native menu is open.
            guard canRepair(target) else { return }
            lyrics.repairTiming()
        }
    }

    var body: some View {
        let target = Target(id: playback.itemID, words: value)
        let inspect = (canStart || repairCandidate) && lyrics.syncPhase == .idle && lyrics.syncIssue == nil && !model.busy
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
        .task(id: inspect ? target.id : nil) {
            guard inspect, !Task.isCancelled, current(target), lyrics.syncPhase == .idle else { return }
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
            let notice = partial ? String(localized: "Lyrics saved in Wharf. Not all lines have word timing.")
                                 : String(localized: "Lyrics synced and saved in Wharf.")
            AccessibilityNotification.Announcement(notice).post()
        }
        .onChange(of: lyrics.syncIssue) { _, issue in
            if let issue, issue != .unchanged || allowsRepair {
                AccessibilityNotification.Announcement(message(for: issue)).post()
            }
        }
    }

    @ViewBuilder private func content(for target: Target) -> some View {
        let receipt = if case .saved = lyrics.syncPhase { true } else { false }
        if let issue = lyrics.syncIssue, lyrics.syncPhase == .idle {
            recovery(issue, for: target)
        } else if let saved = value.savedSync, lyrics.syncPhase == .idle || receipt {
            LyricTimingMenu(saved: saved, iconOnly: iconOnly, receipt: receipt, repair: repairAction(for: target)) { enabled in
                if current(target) { lyrics.setSynced(enabled) }
            } remove: {
                if current(target) { confirmRemoval = true }
            }
            .accessibilityFocused($focus, equals: .action)
        } else {
            switch lyrics.syncPhase {
            case .changing: progress("Updating lyrics…")
            case .aligning: progress("Syncing lyrics…", cancel: "Cancel Lyric Sync")
            case .saving: progress("Syncing lyrics…")
            case .preparing where value.savedSync != nil:
                progress("Checking model…", cancel: "Cancel Lyric Sync")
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
                    Button { start(target) } label: { LyricSyncTitle(text: "Sync Lyrics", iconOnly: iconOnly) }
                        .accessibilityLabel("Sync Lyrics")
                        .accessibilityHint("Matches these words to the vocals on this device.")
                        .accessibilityIdentifier("lyric-sync")
                        .accessibilityFocused($focus, equals: .action)
                }
            case .saved: EmptyView()
            }
        }
    }

    private func start(_ target: Target) {
        guard current(target), canStart, lyrics.syncPhase == .idle else { return }
        if model.installed || model.failure == .check {
            lyrics.syncLyrics(allowDownload: false)
        } else if model.isAvailable {
            consent = target
        }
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
        case .unchanged: String(localized: "No new word timing was added. Your saved timing hasn’t changed.")
        case .noMatch: String(localized: "Wharf couldn’t match these lyrics to the vocals.")
        case .analysis: String(localized: "Couldn’t Sync Lyrics\nYour original lyrics are still available.")
        case .save: String(localized: "Couldn’t Save Synced Lyrics\nYour original lyrics haven’t changed.")
        case .remove: String(localized: "Couldn’t Remove Saved Lyrics")
        case .change: String(localized: "Couldn’t Change Lyric Timing")
        case .read: String(localized: "Couldn’t read saved timing. Showing the original lyrics.")
        }
    }

    private func recovery(_ issue: LyricsCoordinator.SyncIssue, for target: Target) -> some View {
        let fresh = target.words.savedSync == nil
        let retry = switch issue {
        case .noMatch, .unchanged, .model(.unavailable), .model(.busy): false
        case .analysis, .model: fresh
        case .read, .save, .remove, .change: true
        }
        let download = fresh && (issue == .model(.verification) || issue == .model(.installation))
        return adaptiveRow {
            Text(message(for: issue))
                .font(.subheadline.weight(.medium))
                .foregroundStyle(issue == .unchanged ? WharfColor.mutedForeground : WharfColor.error)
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
                        case .analysis, .model:
                            if fresh { start(target) }
                        case .noMatch, .unchanged: break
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
