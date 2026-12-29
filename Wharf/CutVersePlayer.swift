import AVFoundation
import SwiftUI
import WebKit

/// A single safe canvas. Keep words clear of the actual reserved region, including
/// a tabletop fold. A flat display gets a tap-to-hide overlay instead.
struct CutVersePanes {
    let film: CGRect
    let deck: CGRect?
    init(size: CGSize, division: CGRect?) {
        let bounds = CGRect(origin: .zero, size: size)
        guard let cut = division?.intersection(bounds), !cut.isNull, !cut.isEmpty else {
            film = bounds; deck = nil
            return
        }
        let book = cut.height > cut.width
        let a = CGRect(x: 0, y: 0, width: book ? cut.minX : size.width, height: book ? size.height : cut.minY)
        let b = CGRect(x: book ? cut.maxX : 0, y: book ? 0 : cut.maxY,
                       width: book ? size.width - cut.maxX : size.width, height: book ? size.height : size.height - cut.maxY)
        if a.width >= 235, a.height >= 148, b.width >= 255, b.height >= 205 {
            film = a; deck = b
        } else {
            film = a.width * a.height > b.width * b.height ? a : b
            deck = nil
        }
    }
}

/// Decode only an already available local player item. Bound peak memory to a
/// small PCM buffer plus three energy bytes per 10 ms. Never open a network URL.
nonisolated struct CutVerseBands: Equatable, Sendable {
    let levels: String
    let seconds: Double

    static func canMeasure(_ url: URL) -> Bool {
        url.isFileURL && (url.host ?? "").isEmpty && !["m3u", "m3u8", "pls"].contains(url.pathExtension.lowercased())
    }

    @concurrent static func read(_ url: URL) async throws -> Self? {
        guard canMeasure(url) else { return nil }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        defer { file.close() }
        let format = file.processingFormat
        let hz = format.sampleRate
        let total = file.length
        let seconds = Double(total) / hz
        guard (8000...192000).contains(hz), (1...2).contains(format.channelCount),
              (1...1200).contains(seconds) else { return nil }
        let hop = Int((hz / 100).rounded())
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(hop * 20)) else { return nil }
        let bass = Float(1 - exp(-2 * Double.pi * 160 / hz))
        let top = Float(1 - exp(-2 * Double.pi * 3000 / hz))
        var lo: Float = 0, mid: Float = 0
        var data = Data()
        data.reserveCapacity(Int(seconds * 301))
        var read = 0
        while read < total {
            try Task.checkCancellation()
            let count = min(Int(total) - read, Int(buffer.frameCapacity))
            try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
            guard let planes = buffer.floatChannelData, Int(buffer.frameLength) == count else { return nil }
            let left = planes[0], right = planes[format.channelCount == 2 ? 1 : 0]
            for start in stride(from: 0, to: count, by: hop) {
                var x: Float = 0, y: Float = 0, z: Float = 0
                for i in start..<min(count, start + hop) {
                    let v = (left[i] + right[i]) * 0.5
                    lo += bass * (v - lo)
                    mid += top * (v - mid)
                    x += lo * lo
                    y += (mid - lo) * (mid - lo)
                    z += (v - mid) * (v - mid)
                }
                for energy in [x, y, z] {
                    guard energy.isFinite else { return nil }
                    data.append(UInt8(min(255, (energy / Float(hop)).squareRoot().squareRoot() * 255)))
                }
            }
            read += count
        }
        return Self(levels: data.base64EncodedString(), seconds: seconds)
    }
}

extension KaraokeContent {
    func visualizerTrack(video: Bool, email: Bool) -> TrackLyrics? {
        guard !video, !email, case .ready(let track) = self, track.isSynced else { return nil }
        return track
    }
}

struct CutVerseSettings: Equatable {
    var look = "Auto"
    var typographyOnly = false
    var treatment = "Auto"
    var variant = -1
    var prop = -1
    var seed = 12
    var randomness = 0.58
    var variety = 0.83
    var motion = 0.84
    var ruby = true
    var useCover = true
    var previewEarly = false
}

/// Shuffle the concrete looks, keeping the genre, motion seed and playhead.
struct CutVerseStyleDeck {
    // Generated with the renderer so the picker and the canvas use the same indices.
    private static func catalog(_ name: String) -> [String: [String]] {
        guard let file = Bundle.main.url(forResource: name, withExtension: "json"),
              let data = try? Data(contentsOf: file),
              let catalog = try? JSONDecoder().decode([String: [String]].self, from: data) else { return [:] }
        return catalog
    }
    static let backgrounds = catalog("CutVerseCatalog")
    static let objects = catalog("CutVerseObjects")
    static let looks = backgrounds.keys.sorted() + ["Poster", "Atlas", "Nebula", "Prism", "Ink", "Signal"]
    static let treatments = ["Slam", "Outline", "Echo", "Wave", "Neon", "Chromatic",
                             "Typewriter", "Pixel", "Cascade", "Drift", "Columns", "Bounce"]
    private var remaining = [String]()
    private var remainingTreatments = [String]()

    mutating func next(avoiding current: String, typographyOnly: Bool = false) -> String {
        if typographyOnly {
            return Self.draw(Self.treatments, avoiding: current, remaining: &remainingTreatments)
        }
        return Self.draw(Self.looks, avoiding: current, remaining: &remaining)
    }

    private static func draw(_ choices: [String], avoiding current: String, remaining: inout [String]) -> String {
        if remaining.isEmpty || remaining == [current] { remaining = choices.shuffled() }
        if remaining.last == current { remaining.swapAt(0, remaining.count - 1) }
        return remaining.removeLast()
    }
}

struct CutVersePlayer: View {
    @ObservedObject var lyrics: LyricsCoordinator
    var fromNowPlaying = false
    @Environment(\.layoutDirection) private var direction
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.posterReducedMotion) private var reduced
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var phase
    @State private var style = "Auto"
    @State private var styles = CutVerseStyleDeck()
    @State private var visibleLook: String?
    @State private var bands: CutVerseBands?
    @State private var measuredItem: UUID?
    @State private var receivingEnergy = false
    @State private var visuals = CutVerseSettings()
    @AppStorage("cutVerse.showNextLineEarly") private var showNextLineEarly = false

    private var animationSettings: CutVerseSettings {
        var settings = visuals
        settings.previewEarly = showNextLineEarly
        return settings
    }
    @State private var tuning = false
    @State private var hidden = false
    @State private var failed = false
    @State private var measuredDeck: CGSize = .zero
    @State private var transportHeight: CGFloat = 0

    private var controlFade: Animation? {
        reduced ? nil : .easeInOut(duration: 0.2)
    }

    private var failureDetail: Text {
        fromNowPlaying ? Text("Close the visualizer to return to Now Playing.")
                       : Text("Close the visualizer to return to Karaoke.")
    }

    private var palette: LyricMVPalette? {
        playback.preparedPosterCover?.palette ?? playback.posterPalette
    }

    private var activeLook: String {
        if visuals.typographyOnly {
            return visuals.treatment == "Auto" ? visibleLook ?? "Auto" : visuals.treatment
        }
        return CutVerseStyleDeck.looks.contains(visuals.look) ? visuals.look : visibleLook ?? visuals.look
    }

    private func shuffle() {
        if visuals.typographyOnly {
            visuals.treatment = styles.next(avoiding: activeLook, typographyOnly: true)
        } else {
            visuals.look = styles.next(avoiding: activeLook)
            visuals.variant = -1
            visuals.prop = -1
        }
    }

    private var closeButton: some View {
        Button { dismiss() } label: {
            Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel("Close Visualizer")
        .accessibilityHint(fromNowPlaying ? Text("Returns to Now Playing without changing playback.")
                                         : Text("Returns to Karaoke without changing playback."))
        .accessibilityIdentifier("nowPlaying.cutVerse.close")
    }

    var body: some View {
        let content = KaraokeContent(status: playback.nowPlayingStatus, offline: playback.isOfflinePlayback,
                                      cached: playback.offlineLyrics, lyrics: lyrics.state)
        Group {
            if let track = content.visualizerTrack(video: playback.hasVideo || playback.isRoutedVideo, email: playback.isPlayingEmail) {
                stage(track)
            } else if content == .waiting, playback.reconnection != nil || (playback.phase == .loading && playback.canTogglePlayback) {
                // A skip can interrupt the stream before the first lyric arrives.
                // Keep the existing transport available without a second wait cue.
                GeometryReader { bounds in
                    let panes = CutVersePanes(size: bounds.size, division: bounds.lyricDivision)
                    let deck = panes.deck ?? panes.film
                    VStack(spacing: 0) {
                        HStack {
                            closeButton
                            Text(verbatim: playback.title).font(.headline).lineLimit(1)
                                .accessibilityValue(Text(verbatim: playback.trackStateLabel ?? ""))
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal)
                        Spacer(minLength: 0)
                        transport(wide: deck.width > 610 && deck.height < 420, size: deck.size)
                    }
                    .frame(width: deck.width, height: deck.height)
                    .position(x: deck.midX, y: deck.midY)
                }
            } else if content == .waiting {
                ProgressView("Finding lyrics…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlay(alignment: .topLeading) { closeButton }
            } else {
                Color.clear.onAppear { dismiss() }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white).tint(.white).preferredColorScheme(.dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .accessibilityAction(.escape) { dismiss() }
        .onChange(of: playback.itemID) {
            failed = false
            receivingEnergy = false
            visibleLook = nil
            if !CutVerseStyleDeck.looks.contains(visuals.look) {
                visuals.variant = -1
                visuals.prop = -1
            }
            tuning = false
        }
    }

    private func transport(wide: Bool, size: CGSize) -> some View {
        let layout = wide ? AnyLayout(HStackLayout(spacing: 22)) : AnyLayout(VStackLayout(spacing: 0))
        return layout {
            PlaybackScrubber(karaoke: true, compactTimes: true)
            PlaybackTransport(tracksOnly: true, landscapeSpacing: wide ? 20 : nil)
        }
        .padding(.horizontal, wide ? 0 : 24).padding(.vertical, 4)
        .frame(maxWidth: 760)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            transportHeight = height
            measuredDeck = size
        }
    }

    private func stage(_ track: TrackLyrics) -> some View {
        GeometryReader { bounds in
            let panes = CutVersePanes(size: bounds.size, division: bounds.lyricDivision)
            let film = panes.film
            let deck = panes.deck ?? film
            let inset = bounds.safeAreaInsets
            // Expand only the painting surface. Keep controls and words off the
            // camera, home indicator and any physical display division.
            let art = bounds.lyricDivision == nil && !failed
                ? CGRect(x: -(direction == .leftToRight ? inset.leading : inset.trailing), y: -inset.top,
                         width: film.width + inset.leading + inset.trailing,
                         height: film.height + inset.top + inset.bottom)
                : film
            let separate = panes.deck != nil
            let meter = playback.cutVerseEnergy
            let interrupted = playback.reconnection != nil
            let show = separate || !hidden || interrupted || voiceOver || failed || UIAccessibility.isSwitchControlRunning
            let wide = deck.width > 610 && deck.height < 420
            let topPad: CGFloat = !separate && film.width > film.height ? max(0, 8 - inset.top) : 0
            let head = 44 + topPad
            let reserved = !separate && !failed
            // Measure the real transport on resize, not on a hide/show toggle.
            // The hidden branch contains no buttons for assistive technology to visit.
            let bottom = reserved ? min(transportHeight > 0 ? transportHeight : (wide ? 73 : 137), film.height * 0.55) : 0
            let words = CGRect(x: film.minX - art.minX, y: film.minY - art.minY + (reserved ? head : 0),
                               width: film.width, height: max(1, film.height - (reserved ? head : 0) - bottom))
            let suggestions = playback.readings.suggestions(itemID: playback.itemID, lyrics: track)
            let cue = KaraokeCue(track, at: playback.posterTime, ended: playback.lyricsAtEnd)
            let current = cue.current
            let line = current.map {
                LyricWordText($0.text, showsReadings: true, suggestions: suggestions[$0.id] ?? [])
            }
            ZStack(alignment: .topLeading) {
                Group {
                    if failed {
                        ContentUnavailableView("Visualizer unavailable", systemImage: "film", description: failureDetail)
                    } else {
                        TimelineView(.periodic(from: .now, by: meter == nil ? 0.25 : 0.1)) { _ in
                            let time = playback.lyricsAtEnd ? (playback.duration ?? 14_401) : playback.posterTime
                            let energy = meter?.window(at: time)
                            // A stream's cover can finish preparing even while paused.
                            let document = CutVerseDocument(track: track, duration: playback.duration, style: style,
                                                            suggestions: suggestions, visuals: animationSettings,
                                                            bands: measuredItem == playback.itemID ? bands : nil, palette: palette)
                            CutVerseSurface(document: document, time: time,
                                            rate: playback.posterRunning && phase == .active ? Double(playback.player.rate) : 0,
                                            calm: reduced, failed: $failed, visibleLook: $visibleLook, energy: energy,
                                            lyricFrame: words, speed: Double(playback.rate), seekEpoch: playback.lyricSeekEpoch)
                                .onChange(of: energy != nil, initial: true) { _, live in receivingEnergy = live }
                        }
                        // The song and film stay mounted across a stream replacement,
                        // but its new AVPlayerItem has a different analysis tap.
                        .onChange(of: phase == .active && !reduced ? meter.map(ObjectIdentifier.init) : nil, initial: true) { _, active in
                            meter?.setActive(active != nil)
                        }
                        .onDisappear { meter?.setActive(false) }
                        .id(playback.itemID)
                    }
                }
                .frame(width: art.width, height: art.height)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .position(x: art.midX, y: art.midY)
                if failed {
                    closeButton.padding(.horizontal, 8)
                        .position(x: deck.minX + 30, y: deck.minY + 22)
                } else if show {
                    if !separate {
                        let fade: CGFloat = wide ? (showNextLineEarly ? 12 : 40) : 80
                        let lowerFade: CGFloat = showNextLineEarly ? (wide ? 12 : 24) : fade
                        let above = max(0, film.minY - art.minY) + head
                        let below = max(0, art.maxY - film.maxY) + bottom
                        ZStack {
                            LinearGradient(stops: [.init(color: .black.opacity(0.64), location: 0),
                                                   .init(color: .black.opacity(0.64), location: above / (above + fade)),
                                                   .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom)
                                .frame(height: above + fade).frame(maxHeight: .infinity, alignment: .top)
                            LinearGradient(stops: [.init(color: .black.opacity(0.64), location: 0),
                                                   .init(color: .black.opacity(0.64), location: below / (below + lowerFade)),
                                                   .init(color: .clear, location: 1)], startPoint: .bottom, endPoint: .top)
                                .frame(height: below + lowerFade).frame(maxHeight: .infinity, alignment: .bottom)
                        }
                        .frame(width: art.width, height: art.height).clipped()
                        .position(x: art.midX, y: art.midY)
                        .allowsHitTesting(false).accessibilityHidden(true)
                        .transition(.opacity)
                    }
                    VStack(spacing: 0) {
                        HStack(spacing: 8) {
                            closeButton
                            Spacer(minLength: 0)
                            Button(action: shuffle) {
                                Label {
                                    Text(verbatim: activeLook).lineLimit(1)
                                } icon: { Image(systemName: "shuffle") }
                                    .labelStyle(.titleAndIcon).padding(.horizontal, 16).frame(minWidth: 44, minHeight: 44)
                            }
                            .glassEffect(.regular.interactive(), in: .capsule)
                            .disabled(visibleLook == nil)
                            .accessibilityLabel("Shuffle styles")
                            .accessibilityValue(Text(verbatim: activeLook))
                            .accessibilityIdentifier("nowPlaying.cutVerse.shuffle")
                            Button { tuning = true } label: {
                                Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .glassEffect(.regular.interactive(), in: .circle)
                            .accessibilityLabel("Animation controls")
                            .accessibilityIdentifier("nowPlaying.cutVerse.settings")
                        }
                        .font(.body.weight(.medium))
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .padding(.horizontal, wide ? 0 : 16)
                        .padding(.top, topPad)
                        Spacer(minLength: 0)
                        if separate, deck.height >= 320, let line {
                            LyricRubyText(line: visuals.ruby ? line : Self.withoutReadings(line),
                                          range: visuals.ruby ? cue.highlight.map {
                                              NSRange(location: $0.word.location, length: $0.word.length)
                                          } : nil, ink: .white, weight: .bold, selectable: false,
                                          scaledFontSize: 22, karaoke: true, centered: true)
                                .padding().clipped().accessibilityHidden(true)
                            Spacer(minLength: 0)
                        }
                        transport(wide: wide, size: deck.size)
                    }
                    .frame(width: deck.width, height: deck.height)
                    .position(x: deck.midX, y: deck.midY)
                    .transition(.opacity)
                } else if measuredDeck != deck.size {
                    // Rotate while hidden: update our inset once, then remove this
                    // measurement view. Nothing interactive remains over the art.
                    transport(wide: wide, size: deck.size)
                        .frame(width: deck.width).hidden().allowsHitTesting(false)
                        .accessibilityElement(children: .ignore).accessibilityHidden(true)
                }
                // A bounded target above the stack keeps its full-screen spacer
                // from intercepting a center tap, without covering a button.
                let top = show && !separate ? head : 0
                let height = max(1, film.height - top - (show ? bottom : 0))
                // Read the same media clock as the film, not the 0.5 s progress
                // counter. These are static elements, not live announcements.
                TimelineView(.periodic(from: .now, by: voiceOver ? 0.05 : 0.25)) { _ in
                    let captions = CutVerseCaptions(track: track, time: playback.posterTime,
                        ended: playback.lyricsAtEnd, speed: Double(playback.rate), duration: playback.duration,
                        preview: showNextLineEarly && !failed)
                    let label = captions.current.isEmpty ? Text(verbatim: playback.title) :
                        CutVerseCaptions.label(captions.current, suggestions: suggestions)
                    ZStack {
                        Color.clear
                            .frame(width: film.width, height: height)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                guard !separate, !interrupted, !failed, !voiceOver, !UIAccessibility.isSwitchControlRunning else { return }
                                withAnimation(controlFade) { hidden.toggle() }
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(failed ? Text("Visualizer unavailable. \(failureDetail)") : label)
                            .accessibilityValue(Text(verbatim: interrupted && !failed ? (playback.trackStateLabel ?? "") : ""))
                            .accessibilityIdentifier("nowPlaying.cutVerse.lyric")
                            .position(x: film.midX, y: film.minY + top + height / 2)
                        if !captions.next.isEmpty {
                            let words = CutVerseCaptions.label(captions.next, suggestions: suggestions)
                            Color.clear.frame(width: film.width, height: min(44, height))
                                .allowsHitTesting(false)
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel(Text("Next line: \(words)"))
                                .accessibilityAddTraits(.isStaticText)
                                .accessibilityIdentifier("nowPlaying.cutVerse.nextLine")
                                .position(x: film.midX, y: film.minY + top + height - min(22, height / 2))
                        }
                    }
                }

            }
            // Only animate a forced reveal/return, never each retry or time tick.
            // The film and lyrics remain mounted and keep their reserved space.
            .animation(controlFade, value: hidden && interrupted)
        }
        .task(id: playback.itemID) {
            let id = playback.itemID
            bands = nil
            measuredItem = nil
            // Only local files get a separate full-track pass. Streams use the playback tap.
            guard let asset = playback.player.currentItem?.asset as? AVURLAsset, CutVerseBands.canMeasure(asset.url),
                  (try? await asset.load(.hasProtectedContent)) == false,
                  let result = try? await CutVerseBands.read(asset.url),
                  !Task.isCancelled, id == playback.itemID, playback.player.currentItem?.asset === asset else { return }
            measuredItem = id
            bands = result
        }
        .sheet(isPresented: $tuning) {
            NavigationStack {
                Form {
                    Button("Shuffle styles", systemImage: "shuffle", action: shuffle)
                        .disabled(visibleLook == nil)
                    Toggle("Typography only", isOn: $visuals.typographyOnly)
                        .accessibilityIdentifier("nowPlaying.cutVerse.typographyOnly")
                    if visuals.typographyOnly {
                        Picker("Treatment", selection: $visuals.treatment) {
                            ForEach(["Auto"] + CutVerseStyleDeck.treatments, id: \.self) {
                                Text(verbatim: $0)
                            }
                        }
                        .accessibilityIdentifier("nowPlaying.cutVerse.treatment")
                    } else {
                        scenicControls
                    }
                    Text(receivingEnergy ? "Using live audio and lyric timing" :
                         bands == nil ? "Using lyric timing" : "Using audio features and lyric timing")
                        .font(.footnote).foregroundStyle(.secondary)
                    Picker("Genre", selection: $style) {
                        ForEach(["Auto", "Rap", "Pop", "Rock", "Dance", "Trance", "Ballad"], id: \.self) {
                            Text(verbatim: $0)
                        }
                    }
                    Stepper("Seed \(visuals.seed)", value: $visuals.seed, in: 0...99999)
                    Button("Remix") { visuals.seed = .random(in: 0...99999) }
                    VStack(alignment: .leading) {
                        Text("Randomness")
                        Slider(value: $visuals.randomness, in: 0...1, step: 0.05).accessibilityLabel("Randomness")
                        Text("Scene variety")
                        Slider(value: $visuals.variety, in: 0...1, step: 0.05).accessibilityLabel("Scene variety")
                        Text("Motion")
                        Slider(value: $visuals.motion, in: 0...1.5, step: 0.05).accessibilityLabel("Motion").disabled(reduced)
                    }
                    Toggle("Use cover colors", isOn: $visuals.useCover).disabled(palette == nil)
                    Toggle("Show ruby", isOn: $visuals.ruby)
                    Toggle("Show next line early", isOn: $showNextLineEarly)
                        .accessibilityHint("Shows the next line up to two seconds early without highlighting it.")
                        .accessibilityIdentifier("nowPlaying.cutVerse.early")
                    if JapaneseReaderModel.shared.isAvailable {
                        Menu("Japanese readings") { TrackReadingMenuItems(readings: playback.readings) }
                            .trackReadingPresentation(readings: playback.readings)
                        TrackReadingStatus(readings: playback.readings)
                    }
                    if !playback.isOfflinePlayback, lyrics.state == .loaded(track),
                       lyrics.canSync || track.savedSync != nil {
                        LyricSyncRow(lyrics: lyrics, value: track, allowsRepair: false)
                    }
                    Button("Reset") {
                        visuals = CutVerseSettings()
                        showNextLineEarly = false
                        style = "Auto"
                        styles = CutVerseStyleDeck()
                    }
                }
                .navigationTitle("Animation")
                .toolbar { Button("Done") { tuning = false } }
            }
            .presentationDetents([.medium, .large])
        }
    }

    @ViewBuilder private var scenicControls: some View {
        Picker("Visual style", selection: Binding(get: { visuals.look }, set: {
            visuals.look = $0
            visuals.variant = -1
            visuals.prop = -1
        })) {
            ForEach(["Auto", "Mix", "Celestial"] + CutVerseStyleDeck.looks, id: \.self) {
                Text(verbatim: $0)
            }
        }
        .accessibilityIdentifier("nowPlaying.cutVerse.look")
        if let names = CutVerseStyleDeck.backgrounds[activeLook] {
            Picker("Background", selection: $visuals.variant) {
                Text("Song default").tag(-1)
                ForEach(names.indices, id: \.self) { i in
                    Text(verbatim: names[i]).tag(i)
                }
            }
            .accessibilityIdentifier("nowPlaying.cutVerse.background")
        }
        if let objects = CutVerseStyleDeck.objects[activeLook] {
            Picker("Object", selection: $visuals.prop) {
                Text("Song default").tag(-1)
                ForEach(objects.indices, id: \.self) { i in
                    Text(verbatim: objects[i]).tag(i)
                }
            }
            .accessibilityIdentifier("nowPlaying.cutVerse.object")
        }
    }

    private static func withoutReadings(_ line: LyricWordText) -> LyricWordText {
        let text = NSMutableString(string: line.source)
        for group in line.ruby.reversed() {
            text.replaceCharacters(in: group.source, with: (line.source as NSString).substring(with: group.base))
        }
        return LyricWordText(text as String, showsReadings: false)
    }
}

struct CutVerseCaptions {
    let current: [LyricLine]
    let next: [LyricLine]

    init(track: TrackLyrics, time: Double, ended: Bool, speed: Double, duration: Double?, preview: Bool) {
        let limit = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? .infinity
        let cue = KaraokeCue(track, at: time, ended: ended || time >= limit)
        func group(_ line: LyricLine?) -> [LyricLine] {
            guard let start = line?.time else { return [] }
            return track.lines.filter { $0.time == start && !$0.text.isEmpty }
        }
        current = group(cue.current)
        if preview, let candidate = cue.next, let t = candidate.time, t < limit, t > time, t - time <= 2 * speed {
            next = [candidate]
        } else { next = [] }
    }

    @MainActor static func label(_ lines: [LyricLine], suggestions: [Int: [LyricWordText.Ruby]]) -> Text {
        let labels = lines.map {
            LyricWordText($0.text, showsReadings: true, suggestions: suggestions[$0.id] ?? []).spoken
        }
        return Text(verbatim: labels.joined(separator: "\n"))
    }
}

struct CutVerseDocument: Equatable {
    let track: TrackLyrics
    let duration: Double?
    let style: String

    var suggestions: [Int: [LyricWordText.Ruby]] = [:]
    var visuals = CutVerseSettings()
    var bands: CutVerseBands? = nil
    var palette: LyricMVPalette? = nil

    private var appearance: [String: Any] {
        let colors = visuals.useCover ? (palette?.swatches ?? []).prefix(3).map { color in
            String(format: "#%02x%02x%02x", Int((color.red * 255).rounded()),
                   Int((color.green * 255).rounded()), Int((color.blue * 255).rounded()))
        } : []
        // Keep the user's scene intact while Auto typography follows the song.
        let scenic = !visuals.typographyOnly
        return ["typography": scenic ? "Scenic" : visuals.treatment, "look": scenic ? visuals.look : "Auto",
                "variant": scenic ? visuals.variant : -1, "prop": scenic ? visuals.prop : -1,
                "colors": colors, "variety": visuals.variety, "motion": visuals.motion,
                "ruby": visuals.ruby, "useCover": visuals.useCover, "previewEarly": visuals.previewEarly]
    }

    // Appearance changes can reuse the existing XL predictions and cue timeline.
    func payload(after previous: Self? = nil) -> [String: Any]? {
        if let previous, previous.track == track, previous.duration == duration,
           previous.suggestions == suggestions, previous.bands == bands, previous.style == style,
           previous.visuals.seed == visuals.seed, previous.visuals.randomness == visuals.randomness {
            var update = appearance
            update["appearanceOnly"] = true
            return update
        }

        guard track.lines.count <= 3000 else { return nil }
        var rows = [[String: Any]]()
        var last = 0.0
        for (i, line) in track.lines.enumerated() {
            guard let start = line.time, start.isFinite, start >= 0 else { continue }
            guard line.text.utf16.count <= 512 else { return nil }
            var row: [String: Any] = ["t": start, "text": line.text]
            let phrase = LyricWordText(line.text, showsReadings: true, suggestions: suggestions[line.id] ?? [])
            row["groups"] = phrase.ruby.map { group -> [Any] in
                let place = group.placement
                return [group.source.location, NSMaxRange(group.source), group.base.location, NSMaxRange(group.base),
                        place.base.location, NSMaxRange(place.base), place.reading]
            }
            if let timing = track.timing(at: i) {
                row["words"] = timing.words.compactMap { word -> [Double]? in
                    let source = NSRange(location: word.location, length: word.length)
                    guard phrase.validatedRange(source) != nil else { return nil }
                    return [Double(word.location), word.start, Double(word.length), word.end]
                }
                row["end"] = timing.end
                last = max(last, timing.end)
            }
            rows.append(row)
            last = max(last, start)
        }
        guard !rows.isEmpty else { return nil }
        // Unknown stream durations can be indefinite. Extend the score from the
        // last known cue until a finite duration or a later lyric revision arrives.
        let length = duration.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        var info = appearance
        info["rows"] = rows
        info["duration"] = length ?? bands?.seconds ?? (last + 10)
        info["indefinite"] = length == nil && bands == nil
        info["style"] = style
        info["seed"] = visuals.seed
        info["randomness"] = visuals.randomness
        if let bands, abs(bands.seconds - (length ?? bands.seconds)) < 2 {
            info["levels"] = bands.levels
            info["seconds"] = bands.seconds
        }
        return info
    }
}

/// Only native code sends data. A document travels once per revision, and time
/// samples follow the existing player. No AVPlayer, network or message handler.
struct CutVerseSurface: UIViewRepresentable {
    let document: CutVerseDocument
    let time, rate: Double
    let calm: Bool
    @Binding var failed: Bool
    var visibleLook: Binding<String?> = .constant(nil)
    var energy: CutVerseEnergy.Window? = nil
    var lyricFrame: CGRect? = nil
    var speed: Double = 1
    var seekEpoch: UInt64 = 0

    var clock: [String: Any] {
        // posterRunning stops the clock during pauses, buffering and pending seeks.
        // The epoch also catches a seek that finished between two running samples.
        var payload: [String: Any] = ["time": time, "rate": rate, "calm": calm, "seekEpoch": seekEpoch,
                                      "speed": rate > 0 ? rate : speed]
        payload["energy"] = energy?.payload
        if let f = lyricFrame { payload["ink"] = [f.minX, f.minY, f.width, f.height] }
        return payload
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let settings = WKWebViewConfiguration()
        settings.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: settings)
        web.isOpaque = false
        web.isUserInteractionEnabled = false
        web.scrollView.isScrollEnabled = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        // This is a fixed canvas, not scrolling content. Only our control
        // gradients should dim it; system edge blur can cover the held lyric.
        web.scrollView.topEdgeEffect.isHidden = true
        web.scrollView.bottomEdgeEffect.isHidden = true
        web.scrollView.leftEdgeEffect.isHidden = true
        web.scrollView.rightEdgeEffect.isHidden = true
        web.navigationDelegate = context.coordinator
        context.coordinator.latest = self
        guard let file = Bundle.main.url(forResource: "CutVerse", withExtension: "html") else {
            DispatchQueue.main.async { failed = true }
            return web
        }
        web.loadFileURL(file, allowingReadAccessTo: file)
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.latest = self
        context.coordinator.push(web)
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.latest = nil
        web.navigationDelegate = nil
        web.stopLoading()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        var latest: CutVerseSurface?
        private var sent: CutVerseDocument?
        private var ready = false
        private var sending = false
        private var pending = false
        private var paused: (time: Double, calm: Bool, frame: CGRect?, speed: Double, seekEpoch: UInt64)?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            push(webView)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { latest?.failed = true }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { latest?.failed = true }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { latest?.failed = true }

        func push(_ web: WKWebView) {
            guard ready, let input = latest, input.time.isFinite else { return }
            guard !sending else { pending = true; return }
            // Avoid painting the same paused frame on every heartbeat. A fresh
            // document, late palette, seek or Reduce Motion change still wins.
            let still = (input.time, input.calm, input.lyricFrame, input.speed, input.seekEpoch)
            if input.rate == 0, let paused, paused == still,
               input.visibleLook.wrappedValue != nil, input.document == sent { return }
            paused = input.rate == 0 ? still : nil
            var args: [String: Any] = ["clock": input.clock, "doc": NSNull()]
            if input.document != sent {
                guard let payload = input.document.payload(after: sent) else {
                    DispatchQueue.main.async { input.failed = true }
                    return
                }
                args["doc"] = payload
                sent = input.document
            }
            sending = true
            let script = "present(clock,doc);return paint.typography==='Scenic' ? paint.look : paint.typography"
            web.callAsyncJavaScript(script, arguments: args, in: nil, in: .page) { [weak self, weak web] result in
                guard let self, let web else { return }
                self.sending = false
                if case .failure = result { self.latest?.failed = true; return }
                if case .success(let value) = result, let look = value as? String,
                   let visible = self.latest?.visibleLook, visible.wrappedValue != look {
                    visible.wrappedValue = look
                }
                if self.pending { self.pending = false; self.push(web) }
            }
        }
    }
}
