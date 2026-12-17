import SwiftUI

/// Kept by ViewerCenter, not by an individual sheet or column. Navigation
/// never changes the player item, the queue, position or play intent.
enum PlayerSection: String, Hashable, CaseIterable {
    case cover, lyrics, queue

    var label: LocalizedStringKey {
        switch self {
        case .cover: "Cover"
        case .lyrics: "Lyrics"
        case .queue: "Up Next"
        }
    }

    var hint: LocalizedStringKey {
        switch self {
        case .cover: "Shows the main player."
        case .lyrics: "Shows the lyrics without changing playback."
        case .queue: "Shows what plays next."
        }
    }

    static func available(lyrics: Bool, queue: Bool) -> [Self] {
        var sections: [Self] = [.cover]
        if lyrics { sections.append(.lyrics) }
        if queue { sections.append(.queue) }
        return sections
    }
}

struct PlayerSectionPicker: View {
    let sections: [PlayerSection]
    // Observe selection here, not through a new binding that captures the
    // entire NowPlayingView each time the playback clock ticks. Keep the
    // native control and its touch tracking independent of the scrubber.
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.dynamicTypeSize) private var type

    private var selection: PlayerSection {
        sections.contains(viewer.playerSection) ? viewer.playerSection : .cover
    }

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
                        .accessibilityHint(section.hint)
                    }
                }
            } else {
                Picker("Now Playing", selection: Binding(
                    get: { selection }, set: { viewer.playerSection = $0 }
                )) {
                    ForEach(sections, id: \.self) { section in
                        Text(section.label).tag(section).accessibilityHint(section.hint)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(minHeight: 44)
            }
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
    var playerStateLabel: String? {
        switch phase {
        case .loading: String(localized: "Loading…")
        case .ready where isBuffering: String(localized: "Buffering…")
        case .ready: isPlaying ? String(localized: "Playing") : String(localized: "Paused")
        default: nil
        }
    }

    var playActionLabel: Text {
        if title.isEmpty { return isPlaying ? Text("Pause") : Text("Play") }
        return isPlaying ? Text("Pause \(title)") : Text("Play \(title)")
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
