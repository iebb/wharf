import SwiftUI
import UIKit

/// Kept by ViewerCenter, not by an individual sheet or column. Navigation
/// never changes the player item, the queue, position or play intent.
enum PlayerSection: String, Hashable, CaseIterable {
    case cover, lyrics, queue

    var label: LocalizedStringResource {
        switch self {
        case .cover: "Cover"
        case .lyrics: "Lyrics"
        case .queue: "Up Next"
        }
    }

    var hint: LocalizedStringResource {
        switch self {
        case .cover: "Shows the main player."
        case .lyrics: "Shows the lyrics without changing playback."
        case .queue: "Shows what plays next."
        }
    }

    /// Derive the default, never write it back as a choice. A pending lookup
    /// stays on Lyrics; a failed lookup still offers its normal retry action.
    static func resolve(choice: Self?, available: [Self], sideways: Bool, lyrics: LyricsLoadState) -> Self {
        if let choice, available.contains(choice) { return choice }
        guard sideways, available.contains(.lyrics) else { return .cover }
        switch lyrics {
        case .unavailable, .instrumental: return .cover
        case .loaded(let track): return track.hasKaraokeLyrics ? .lyrics : .cover
        case .idle, .loading, .failed: return .lyrics
        }
    }

    static func available(lyrics: Bool, queue: Bool) -> [Self] {
        var sections: [Self] = [.cover]
        if lyrics { sections.append(.lyrics) }
        if queue { sections.append(.queue) }
        return sections
    }
}

/// Full-player presentation only. A paused song can still be looking for lyrics.
enum NowPlayingStatus {
    case inactive, opening, buffering, ready

    init(phase: PlaybackController.Phase, buffering: Bool) {
        switch phase {
        case .idle, .failed: self = .inactive
        case .loading: self = .opening
        case .ready: self = buffering ? .buffering : .ready
        }
    }

    var wait: String? {
        switch self {
        case .opening: String(localized: "Loading track…")
        case .buffering: String(localized: "Buffering…")
        case .inactive, .ready: nil
        }
    }

    func sections(video: Bool, email: Bool, offline: Bool, hasOfflineLyrics: Bool) -> [PlayerSection] {
        // The failure screen replaces every section, including Up Next.
        guard self != .inactive else { return [.cover] }
        let lyrics = !video && !email && (!offline || hasOfflineLyrics)
        return PlayerSection.available(lyrics: lyrics, queue: !offline && !email)
    }

    func visibleLyrics(_ state: LyricsLoadState) -> LyricsLoadState {
        switch self {
        case .ready: state
        case .buffering where state != .loading: state
        default: .idle
        }
    }
}

struct PlayerSectionPicker: View {
    let sections: [PlayerSection]
    let selection: PlayerSection
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        if sections.count > 1 {
            if type.isAccessibilitySize {
                VStack(spacing: 4) {
                    ForEach(sections, id: \.self) { section in
                        Button {
                            viewer.playerSection = section
                        } label: {
                            HStack(spacing: 12) {
                                Text(section.label).font(.body.weight(.medium))
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                                if section == selection {
                                    Image(systemName: "checkmark").accessibilityHidden(true)
                                }
                            }
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .frame(minHeight: 44)
                            .background(WharfColor.accent.opacity(section == selection ? 0.12 : 0),
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(section == selection ? [.isSelected] : [])
                        .accessibilityHint(Text(section.hint))
                    }
                }
            } else {
                PlayerSegments(sections: sections, selected: selection, viewer: viewer)
                    .id(sections)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
        }
    }
}

/// Keep one native control for the lifetime of a set of tabs. Playback can
/// redraw the surrounding sheet while a finger is down. Only an actual
/// section change should write the selection, never a progress update.
private struct PlayerSegments: UIViewRepresentable {
    let sections: [PlayerSection]
    let selected: PlayerSection
    let viewer: ViewerCenter

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UISegmentedControl {
        let control = UISegmentedControl(items: sections.map { String(localized: $0.label) })
        control.setContentHuggingPriority(.defaultLow, for: .horizontal)
        control.setContentHuggingPriority(.required, for: .vertical)
        // A deliberate tap on the automatic selection is also a choice,
        // even though UISegmentedControl doesn't change its value.
        control.addTarget(context.coordinator, action: #selector(Coordinator.changed),
                          for: [.valueChanged, .touchUpInside, .primaryActionTriggered])
        if control.accessibilityElementCount() == sections.count {
            for (index, section) in sections.enumerated() {
                let item = control.accessibilityElement(at: index) as? NSObject
                item?.accessibilityHint = String(localized: section.hint)
            }
        }
        return control
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UISegmentedControl, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite else { return nil }
        return CGSize(width: width, height: uiView.intrinsicContentSize.height)
    }

    func updateUIView(_ control: UISegmentedControl, context: Context) {
        let coordinator = context.coordinator
        coordinator.owner = self
        if control.isEnabled != context.environment.isEnabled {
            control.isEnabled = context.environment.isEnabled
        }
        guard !control.isTracking, coordinator.applied != selected,
              let index = sections.firstIndex(of: selected) else { return }
        coordinator.applied = selected
        if control.selectedSegmentIndex != index { control.selectedSegmentIndex = index }
    }

    @MainActor final class Coordinator: NSObject {
        var owner: PlayerSegments?
        var applied: PlayerSection?

        @objc func changed(_ control: UISegmentedControl) {
            let index = control.selectedSegmentIndex
            guard let owner, owner.sections.indices.contains(index) else { return }
            let section = owner.sections[index]
            applied = section
            if owner.viewer.playerSection != section { owner.viewer.playerSection = section }
        }
    }
}

/// The labels describe what the active control will *do*, not its glyph.
enum PreviousTrackAction: Equatable {
    case disabled, restart, previous

    static func resolve(canSeek: Bool, elapsed: Double, index: Int?) -> Self {
        let hasPrevious = (index ?? 0) > 0
        if canSeek && (elapsed > 3 || !hasPrevious) { return .restart }
        return hasPrevious ? .previous : .disabled
    }
}

extension PlaybackController {
    var nowPlayingStatus: NowPlayingStatus {
        NowPlayingStatus(phase: phase, buffering: isBuffering)
    }

    var playerSections: [PlayerSection] {
        nowPlayingStatus.sections(video: hasVideo, email: isPlayingEmail, offline: isOfflinePlayback,
                                  hasOfflineLyrics: offlineLyrics != nil)
    }

    var playerStateLabel: String? {
        switch phase {
        case .loading: String(localized: "Loading…")
        case .ready where isBuffering: String(localized: "Buffering…")
        case .ready: isPlaying ? String(localized: "Playing") : String(localized: "Paused")
        case .failed: String(localized: "Can’t Play")
        case .idle: nil
        }
    }

    var playActionLabel: Text {
        if title.isEmpty { return isPlaying ? Text("Pause") : Text("Play") }
        return isPlaying ? Text("Pause \(title)") : Text("Play \(title)")
    }

    var failureCloseNotice: Text? {
        hasNext ? Text("Closing the player clears Up Next.") : nil
    }

    var closePlayerHint: Text {
        !hasNext ? Text("Stops playback.") : Text("Stops playback and clears Up Next.")
    }
}

/// Loading an asset to display its cover is not a request to play it.
struct TrackChangeIntent {
    private(set) var playing = false
    mutating func setPlaying(_ play: Bool) { playing = play }
    func continueAfterSkip(ready: Bool, paused: Bool) -> Bool {
        playing && (!ready || !paused)
    }
}
