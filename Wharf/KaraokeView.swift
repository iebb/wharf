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
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ScaledMetric(relativeTo: .subheadline) private var artistSize: CGFloat = 14

    @Binding var poster: Bool
    @Environment(\.accessibilityReduceMotion) private var reducedMotion

    private var content: KaraokeContent {
        guard !playback.hasVideo, !playback.isPlayingEmail else { return .unavailable }
        return KaraokeContent(status: playback.nowPlayingStatus, offline: playback.isOfflinePlayback,
                              cached: playback.offlineLyrics, lyrics: lyrics.state)
    }

    @State private var cover: PosterCover?
    @State private var pending: PosterCover?
    @State private var resting = false
    @State private var lastContact = 0
    @GestureState private var touching = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase

    private var coverKey: PosterCoverKey {
        PosterCoverKey(item: playback.itemID, artwork: playback.artwork)
    }

    private var palette: LyricMVPalette {
        guard let cover, cover.key.item == playback.itemID, playback.artwork != nil else { return .fallback }
        return cover.palette
    }

    private struct ScoreKey: Equatable {
        let item: UUID
        let lines: [LyricLine]
        let alignment: SyncedLyricsStore.Alignment?
    }
    @State private var compiled: ScoreKey?
    @State private var score: LyricMVScore?
    @State private var intervals = PosterIntervals()
    @State private var marker = 0

    private func sample(at _: Int) -> Double { playback.posterTime }

    @ViewBuilder private var boundaries: some View {
        if poster && score != nil && scenePhase == .active && playback.posterRunning {
            TimelineView(.animation(minimumInterval: 1.0 / 60)) { _ in
                let slot = intervals.marker(at: playback.posterTime, theme: playback.posterTheme, reduced: reducedMotion)
                Color.clear.onChange(of: slot, initial: true) { _, value in
                    if marker != value { marker = value }
                }
            }
            .allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    private func reveal() {
        resting = false
        lastContact &+= 1
    }

    private var synced: TrackLyrics? {
        guard case .ready(let track) = content, poster else { return nil }
        return track.isSynced ? track : nil
    }

    private func sampleCover(key: PosterCoverKey) async {
        pending = nil
        guard let art = playback.artwork, let cg = art.cgImage else { cover = nil; return }
        guard cover?.key != key else { return }
        let swatch = await PosterCover.resolve(cg, orientation: art.imageOrientation)
        guard !Task.isCancelled, key == coverKey else { return }
        let updated = PosterCover(key: key, palette: swatch)
        // Prewarm in Classic. A late cover may join the song only at a cut.
        if let track = synced, playback.posterRunning {
            let time = playback.posterTime
            let page = intervals.projection(at: time, theme: playback.posterTheme, reduced: reducedMotion)
            if page.quiet != nil || track.activeLine(at: time) != nil { pending = updated; return }
        }
        cover = updated
    }

    var body: some View {
        let state = content
        let key = coverKey
        let track = synced
        let time = poster ? sample(at: marker) : playback.lyricPosition
        let theme = playback.posterTheme
        // The first render of a replacement document precedes onChange. Never
        // project a held page from the previous item or timing into that render.
        let source = track.map { value in
            ScoreKey(item: playback.itemID, lines: value.lines,
                     alignment: value.savedSync.flatMap { $0.useSyncedTiming ? $0.alignment : nil })
        }
        let score = source == compiled ? self.score : nil
        let projection = score != nil
            ? intervals.projection(at: time, theme: theme, reduced: reducedMotion, ended: playback.lyricsAtEnd)
            : PosterIntervals.Projection()
        // Look up the page's art direction, never a future playhead.
        let pageStart = projection.quiet?.current.time ?? time
        let direction = (score?.direction(at: pageStart) ?? LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false))
            .themed(theme, beat: score?.beat(at: pageStart))
        let page = LyricMVInks(palette: palette, highContrast: contrast == .increased, scene: direction.scene,
                               beat: direction.beat, distinguish: differentiate, theme: direction.theme)
        let outgoing: PosterExit? = {
            guard let score, let change = projection.change else { return nil }
            let t = change.previousTime
            let old = score.direction(at: t).themed(direction.theme, beat: score.beat(at: t))
            let inks = LyricMVInks(palette: palette, highContrast: contrast == .increased, scene: old.scene,
                                   beat: old.beat, distinguish: differentiate, theme: old.theme)
            return PosterExit(change: change, direction: old, inks: inks)
        }()
        let held = outgoing.flatMap { $0.change.holdsBand(at: time) ? $0 : nil }
        let inks = held?.inks ?? page
        let phrase = held?.change.previous.current.id ?? projection.quiet?.current.id ?? track?.activeLine(at: time)?.id
        return GeometryReader { bounds in
            let compact = bounds.size.height < 480
            let split = bounds.lyricDivision
            let vertical = split.map { $0.height > $0.width } == true
            let tabletop = split != nil && !vertical
            let wide = poster && bounds.size.width > bounds.size.height * 1.2
            let inline = (compact || wide) && bounds.size.width >= 520 && !vertical && !tabletop
            let showArt = !compact && (!typeSize.isAccessibilitySize || bounds.size.width >= 520)
            let mayRest = poster && compact && inline && split == nil && playback.posterRunning &&
                !voiceOver && !UIAccessibility.isSwitchControlRunning && scenePhase == .active && !touching
            let hidden = mayRest && resting
            let controls = inline ? AnyLayout(HStackLayout(spacing: 24)) : AnyLayout(VStackLayout(spacing: 12))
            let margin: CGFloat = bounds.size.width < 350 ? 16 : 24
            let sides = margin + max(bounds.safeAreaInsets.leading, bounds.safeAreaInsets.trailing)
            LyricMVPlacement(split: split, resting: hidden, inset: margin,
                             short: compact || tabletop, poster: poster) {
                if hidden {
                    Color.clear.frame(height: 0).accessibilityHidden(true).allowsHitTesting(false)
                } else {
                    VStack(spacing: 0) {
                        header(state, showArt: showArt, compact: compact, inks: inks)
                        if case .ready = state, !compact, !tabletop, !typeSize.isAccessibilitySize {
                            TrackReadingStatus(readings: playback.readings)
                        }
                    }
                    .foregroundStyle(poster ? inks.ink.color : .white)
                    .tint(poster ? inks.ink.color : .white)
                }
                ZStack {
                    switch state {
                    case .ready(let value):
                        KaraokeWords(track: value, poster: poster, inks: page, time: time, direction: direction,
                                     picture: contrast != .increased && cover?.key == key && palette.field.saturationSpan >= 0.11 ? playback.artwork : nil,
                                     exit: outgoing, quiet: projection.quiet)
                            .environment(\.posterSideBleed, poster && (!vertical || (split.map {
                                min($0.minX, bounds.size.width - $0.maxX) - margin * 1.5 >= 235
                            } ?? false)) ? sides : 0)
                            .id(playback.itemID)
                    case .waiting:
                        if playback.nowPlayingStatus.wait == nil { ProgressView("Finding lyrics…") }
                        else { Color.clear.accessibilityHidden(true) }
                    case .unavailable:
                        Color.clear.accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(!hidden)
                if hidden {
                    Color.clear.frame(height: 0).accessibilityHidden(true).allowsHitTesting(false)
                } else {
                    controls {
                        PlaybackScrubber(karaoke: true)
                        PlaybackTransport(tracksOnly: true)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, poster ? 12 : 0)
                    .padding(.vertical, poster ? 4 : 0)
                    .environment(\.posterTransportInk, poster ? inks.ink.color : nil)
                }
            }
            .background {
                if poster {
                    LyricMVBackdrop(inks: inks, center: palette.accentCenter, mirrored: direction.mirrored,
                                    deck: tabletop ? split?.midY : nil, scene: direction.scene)
                }
            }
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded { if poster { reveal() } })
            .simultaneousGesture(DragGesture(minimumDistance: 6).updating($touching) { _, active, _ in
                active = true
            }.onEnded { _ in if poster { reveal() } })
            .overlay(alignment: .topTrailing) {
                if hidden {
                    Button(action: reveal) {
                        Color.clear
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel("Show Playback Controls")
                }
            }
            .task(id: mayRest ? lastContact : nil) {
                resting = false
                guard mayRest else { return }
                do { try await Task.sleep(for: .seconds(3.5)) } catch { return }
                if !Task.isCancelled { resting = true }
            }
        }
        .background {
            if poster { inks.ground.color.ignoresSafeArea() }
            else { backdrop.ignoresSafeArea() }
        }
        .background { boundaries }
        .onChange(of: scenePhase != .active || track == nil || playback.phase != .ready ? nil : playback.posterListenID, initial: true) { _, listen in
            if let listen { playback.presentPoster(listen: listen) }
        }
        .onChange(of: source, initial: true) { _, value in
            compiled = value
            self.score = track.map { LyricMVScore(track: $0) }
            intervals = PosterIntervals(track)
            marker = intervals.marker(at: playback.posterTime, theme: playback.posterTheme, reduced: reducedMotion)
        }
        .task(id: key) { await sampleCover(key: key) }
        .onChange(of: phrase) { _, _ in
            if let pending, pending.key == coverKey { cover = pending; self.pending = nil }
        }
        .onChange(of: playback.itemID) { reveal() }
        .onChange(of: state, initial: true) { _, newState in
            if case .ready(let track) = newState, !track.isSynced { poster = false }
        }
        .preferredColorScheme(poster && !inks.ink.isPale ? .light : .dark)
        .foregroundStyle(poster ? inks.ink.color : .white)
        .tint(poster ? inks.ink.color : .white)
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

    private func header(_ state: KaraokeContent, showArt: Bool, compact: Bool, inks: LyricMVInks) -> some View {
        HStack(spacing: 10) {
            if showArt { MusicSleeve(image: playback.artwork, side: 46, radius: 8) }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: playback.title).font(.callout.weight(.semibold))
                if !compact, let artist = playback.artist, !artist.isEmpty {
                    Text(verbatim: artist).font(.system(size: artistSize)).foregroundStyle(poster ? inks.muted.color : KaraokePalette.next)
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
                    .background(poster ? Color.clear : (reduceTransparency || contrast == .increased ? Color(WharfColor.hex(0x31394D)) : .white.opacity(0.12)), in: Circle())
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
        if reducedMotion { return Text("Highlights the current word or line without animation.") }
        if let sync = value.savedSync, sync.useSyncedTiming,
           sync.alignment.lines.contains(where: { $0?.words.isEmpty == false }) {
            return Text("Varies the lettering and highlights the current word or line.")
        }
        return Text("Varies the lettering and highlights the current line.")
    }

    private func stylePicker(for value: TrackLyrics, item: UUID) -> some View {
        let listen = playback.posterListenID
        let choice = Binding<Bool>(get: { value.isSynced && poster }, set: { show in
            guard item == playback.itemID, listen == playback.posterListenID, content == .ready(value) else { return }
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
            if value.isSynced && poster {
                Button("Try Another Theme", systemImage: "paintpalette") {
                    guard item == playback.itemID, poster, content == .ready(value) else { return }
                    playback.changePosterTheme(listen: listen)
                }
                .accessibilityHint("Gives the lyrics a new look without changing playback.")
                .accessibilityIdentifier("nowPlaying.karaoke.anotherTheme")
            }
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
