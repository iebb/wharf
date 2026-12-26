import SwiftUI
import UIKit

enum KaraokePalette {
    static let base = Color(WharfColor.hex(0x10182A))
    static let past = Color(WharfColor.hex(0xBDC2D9))
    static let next = Color(WharfColor.hex(0xE3E8FA))
    static let accent = Color(WharfColor.hex(0xA3D7FF))
}

/// A second presentation of Now Playing, not a new player or lyric session.
struct KaraokeView: View {
    @ObservedObject var lyrics: LyricsCoordinator
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ScaledMetric(relativeTo: .subheadline) private var artistSize: CGFloat = 14

    @Binding var poster: Bool
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private var content: KaraokeContent {
        guard !playback.hasVideo, !playback.isPlayingEmail else { return .unavailable }
        return KaraokeContent(status: playback.nowPlayingStatus, offline: playback.isOfflinePlayback,
                              cached: playback.offlineLyrics, lyrics: lyrics.state)
    }

    var body: some View {
        let state = content
        GeometryReader { bounds in
            let compact = bounds.size.height < 480
            let inline = compact && bounds.size.width >= 520
            let showArt = !compact && (!typeSize.isAccessibilitySize || bounds.size.width >= 520)
            VStack(spacing: 0) {
                header(state, showArt: showArt, compact: compact)
                    .padding(.bottom, compact ? 4 : 18)
                // In a short pane keep the lyric viewport available. All
                // status and cancellation actions remain in Lyrics Options.
                if case .ready = state, !compact, !typeSize.isAccessibilitySize {
                    TrackReadingStatus(readings: playback.readings)
                }
                Group {
                    switch state {
                    case .ready(let value):
                        KaraokeWords(track: value, poster: poster)
                            .id(playback.itemID)
                    case .waiting:
                        if playback.nowPlayingStatus.wait == nil {
                            ProgressView("Finding lyrics…")
                        } else {
                            Color.clear.accessibilityHidden(true)
                        }
                    case .unavailable:
                        Color.clear.accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                let controls = inline ? AnyLayout(HStackLayout(spacing: 24)) : AnyLayout(VStackLayout(spacing: 12))
                controls {
                    PlaybackScrubber(karaoke: true)
                    PlaybackTransport(tracksOnly: true)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, compact ? 2 : 9)
            .padding(.bottom, compact ? 2 : 11)
            .padding(.horizontal, bounds.size.width < 350 ? 16 : 24)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background { backdrop.ignoresSafeArea() }
        .onChange(of: state, initial: true) { _, newState in
            if case .ready(let track) = newState, !track.isSynced { poster = false }
        }
        .preferredColorScheme(.dark)
        .foregroundStyle(.white)
        .tint(.white)
        .accessibilityAction(.escape) { dismiss() }
        // A skip to a track with no words belongs in Lyrics, which already
        // handles instrumental, unavailable and retry states.
        .onChange(of: state == .unavailable, initial: true) { _, unavailable in
            if unavailable { dismiss() }
        }
    }

    private var backdrop: some View {
        KaraokePalette.base.overlay {
            if let image = playback.artwork, !reduceTransparency, contrast != .increased {
                GeometryReader { bounds in
                    Image(uiImage: image).resizable().scaledToFill()
                        .frame(width: bounds.size.width, height: bounds.size.height)
                        .scaleEffect(1.25)
                        .blur(radius: 64, opaque: true)
                        .overlay {
                            LinearGradient(colors: [Color(WharfColor.hex(0x080E21)).opacity(0.69),
                                                    Color(WharfColor.hex(0x050C1C)).opacity(0.72),
                                                    Color(WharfColor.hex(0x070E21)).opacity(0.82)],
                                           startPoint: .top, endPoint: .bottom)
                        }
                        .clipped()
                }
            }
        }
        .transaction { $0.animation = nil }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func header(_ state: KaraokeContent, showArt: Bool, compact: Bool) -> some View {
        HStack(spacing: 10) {
            if showArt { MusicSleeve(image: playback.artwork, side: 46, radius: 8) }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: playback.title).font(.callout.weight(.semibold))
                if !compact, let artist = playback.artist, !artist.isEmpty {
                    Text(verbatim: artist).font(.system(size: artistSize)).foregroundStyle(KaraokePalette.next)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: [playback.title, playback.artist].compactMap { $0 }.joined(separator: ", ")))
            .accessibilityValue(Text(verbatim: playback.nowPlayingStatus.wait ?? playback.playerStateLabel ?? ""))
            .accessibilityAddTraits(.isHeader)
            if case .ready(let value) = state {
                options(for: value).id(playback.itemID)
            }
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 23, weight: .medium))
                    .frame(width: 44, height: 44)
                    .background(reduceTransparency || contrast == .increased ? Color(WharfColor.hex(0x31394D)) : .white.opacity(0.12), in: Circle())
                    .overlay { Circle().strokeBorder(.white.opacity(0.16), lineWidth: 0.5) }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close Karaoke")
            .accessibilityHint("Returns to Lyrics without pausing.")
            .accessibilityIdentifier("nowPlaying.karaoke.close")
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func options(for value: TrackLyrics) -> some View {
        let item = playback.itemID
        return Menu {
            stylePicker(for: value, item: item)
            if let saved = value.savedSync, !playback.isOfflinePlayback {
                LyricTimingChoice(saved: saved) { enabled in
                    guard playback.itemID == item, lyrics.state == .loaded(value) else { return }
                    lyrics.setSynced(enabled)
                }
                .disabled(lyrics.syncPhase == .changing)
            }
            Button("Copy Original Lyrics", systemImage: "doc.on.doc") {
                guard playback.itemID == item, content == .ready(value) else { return }
                UIPasteboard.general.string = value.original.text
            }
            TrackReadingMenuItems(readings: playback.readings)
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 19, weight: .semibold))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .accessibilityLabel("Lyrics Options")
        .accessibilityIdentifier("nowPlaying.karaoke.options")
        .trackReadingPresentation(readings: playback.readings)
    }

    private func posterHint(_ value: TrackLyrics) -> Text {
        if !value.isSynced { return Text("Poster Pop needs timed lyrics.") }
        if reducedMotion { return Text("Highlights words or lines in bold without motion.") }
        if let sync = value.savedSync, sync.useSyncedTiming,
           sync.alignment.lines.contains(where: { $0?.words.isEmpty == false }) {
            return Text("Words pop into focus as they’re sung.")
        }
        return Text("Each line pops into focus as it starts.")
    }

    private func stylePicker(for value: TrackLyrics, item: UUID) -> some View {
        let choice = Binding<Bool>(get: { value.isSynced && poster }, set: { show in
            guard item == playback.itemID, content == .ready(value) else { return }
            poster = show && value.isSynced
        })
        return Section("Style") {
            Picker("Karaoke Style", selection: choice) {
                Text("Classic").tag(false)
                    .accessibilityHint("Shows the lyrics without the poster effect.")
                if value.isSynced {
                    Text("Poster Pop").tag(true)
                        .accessibilityHint(posterHint(value))
                }
            }
            .pickerStyle(.inline)
            .accessibilityLabel("Karaoke Style")
            .accessibilityValue(choice.wrappedValue ? Text("Poster Pop") : Text("Classic"))
            if !value.isSynced {
                // Inline menu pickers can ignore disabled on individual tags.
                // Keep Classic checked, and expose no alternate selection.
                Button("Poster Pop") {}.disabled(true)
                    .accessibilityHint(posterHint(value))
                Text("Poster Pop needs timed lyrics.")
            }
        }
    }
}

/// Style only. Tracking, accessibility adjustments, seek commits and transport
/// intent all remain with the same native controls as ordinary Now Playing.
@MainActor enum KaraokeControls {
    static func style(_ slider: UISlider) {
        let thumb = UIGraphicsImageRenderer(size: CGSize(width: 14, height: 14)).image { context in
            UIColor.white.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: 14, height: 14))
        }
        func track(alpha: CGFloat) -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 7, height: 5)).image { _ in
                UIColor.white.withAlphaComponent(alpha).setFill()
                UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: 7, height: 5), cornerRadius: 2.5).fill()
            }.resizableImage(withCapInsets: UIEdgeInsets(top: 0, left: 3, bottom: 0, right: 3))
        }
        slider.setThumbImage(thumb, for: .normal)
        slider.setMinimumTrackImage(track(alpha: 1), for: .normal)
        slider.setMaximumTrackImage(track(alpha: 0.25), for: .normal)
    }

    @ViewBuilder static func icon(_ symbol: String) -> some View {
        if symbol == "play.circle.fill" || symbol == "pause.circle.fill" {
            let play = symbol == "play.circle.fill"
            Image(systemName: play ? "play.fill" : "pause.fill")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(KaraokePalette.base)
                .offset(x: play ? 1.5 : 0)
                .frame(width: 65, height: 65)
                .background(.white, in: Circle())
        } else {
            Image(systemName: symbol).font(.system(size: 31, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
    }
}
