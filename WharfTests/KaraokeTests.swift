import AVFoundation
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
struct KaraokeTests {
    @Test @MainActor func firstPosterLayoutUsesTheCurrentBurstEvenBeforeCompilation() throws {
        typealias Key = KaraokeView.ScoreKey
        let rows = """
        [00:08]<00:08>Blue<00:08.10>
        [00:08.60]<00:08.60>Blue<00:08.70>
        [00:09]<00:09>Blue<00:09.10>
        [00:09.70]<00:09.70>Blue<00:09.80>
        """
        let item = UUID()
        let burst = Key(item: item, track: TrackLyrics(contents: rows, source: "Fixture"))
        // Identical displayed text and line starts, but different word timings.
        let revised = rows.replacingOccurrences(of: "<00:08.70>", with: "<00:09>")
        let before = Key(item: item, track: TrackLyrics(contents: revised, source: "Fixture"))
        let id = try #require(KaraokeCue(burst.track, at: 8.62, ended: false).current?.id)
        let old = PosterIntervals(before.track)
        #expect(old.isolatedDash(lineID: id, rate: 2) == nil)
        for previous: Key? in [nil, before, Key(item: UUID(), track: before.track), burst] {
            let cached = previous == nil ? PosterIntervals() : PosterIntervals(previous?.track)
            let map = Key.intervals(for: burst, cachedFor: previous, cached: cached)
            #expect(map.still(lineID: id, rate: 2))
            #expect(map.isolatedDash(lineID: id, rate: 2)?.index == 1)
            #expect(map.slot(at: 8.69) < map.slot(at: 8.70))
        }
        let fresh = PosterIntervals(burst.track)
        #expect(Key.intervals(for: nil, cachedFor: burst, cached: fresh).playerBoundaries.isEmpty)
        #expect(Key.intervals(for: before, cachedFor: burst, cached: fresh).isolatedDash(lineID: id, rate: 2) == nil)
    }

    @Test @MainActor func rapidFallbackKeepsOnlyTheLiveRuleThroughRestsAndSeeks() throws {
        let track = TrackLyrics(contents: """
        [00:01]<00:01>ים<00:01.10> <00:01.20>ים<00:01.30>
        [00:01.40]רוח
        [00:08]אור
        """, source: "Fixture")
        let live = KaraokeCue(track, at: 1.21, ended: false)
        let score = LyricMVScore(track: track)
        let direction = score.direction(at: 1.21).themed(9, beat: score.beat(at: 1.21))
        let inks = LyricMVInks(palette: .fallback, scene: direction.scene, beat: direction.beat, theme: 9)
        var frame = PosterFrame.projected(track: track, live: live, at: 1.21, direction: direction, picture: nil,
                                          inks: inks, exit: nil, quiet: nil, suggestions: [:], itemID: nil)
        frame.intervals = PosterIntervals(track)
        frame.rate = 2
        let active = try #require(live.current)
        let last = try #require(track.lines.last)
        typealias Panel = LoadedLyricsPanel
        #expect(Panel.steadyPosterReader(frame, lineID: active.id, classic: false, reduced: false))
        #expect(!Panel.steadyPosterReader(frame, lineID: last.id, classic: false, reduced: false))
        #expect(Panel.steadyPosterReader(frame, lineID: last.id, classic: false, reduced: true))
        #expect(!Panel.steadyPosterReader(frame, lineID: active.id, classic: true, reduced: true))
        #expect(!Panel.steadyPosterReader(nil, lineID: active.id, classic: false, reduced: true))
        #expect(!Panel.WordMarks(nil, at: 1.4, steady: true).wordOnly)
        let first = NSRange(location: 0, length: 2)
        let second = NSRange(location: 3, length: 2)
        let line = LyricWordText("ים ים", showsReadings: true)
        let timing = SyncedLyricsStore.LineTiming(start: 1, end: 1.4, words: [
            .init(location: 0, length: 2, start: 1, end: 1.1),
            .init(location: 3, length: 2, start: 1.2, end: 1.3)])
        let checks: [(Double, NSRange?)] = [(1, first), (1.1, nil), (1.2, second), (1.3, nil), (1.01, first)]
        for (time, expected) in checks {
            let marks = Panel.WordMarks(timing, at: time, steady: true)
            #expect(marks.wordOnly && marks.singing == expected && marks.sung.isEmpty)
            let row = LyricRubyText(line: line, range: marks.singing, ink: .white, weight: .medium,
                                    selectable: true, karaoke: true, sung: [first], ruleOnly: marks.wordOnly)
            #expect(row.inkRules.isEmpty)
            #expect(row.rules.map(\.source) == [expected].compactMap { $0 })
        }
        #expect(Panel.WordMarks(timing, at: 1.2).sung == [first])
    }

    @Test func wordBoundaryRequestsDoNotDuplicateSharedStartsOrFireInsideRests() {
        let track = TrackLyrics(contents: "[00:01]<00:01>Go <00:01.20>Go<00:01.35>\n[00:02]Blue", source: "Fixture")
        let clock = PosterIntervals(track)
        let wakes = clock.playerBoundaries.map { $0.timeValue.seconds }
        #expect(wakes == [1, 1.2, 1.35, 2])
        #expect(clock.slot(at: Double(1.2).nextDown) < clock.slot(at: 1.2))
        #expect(clock.slot(at: 1.35) == clock.slot(at: 1.99))
        #expect(PosterIntervals().playerBoundaries.isEmpty)
    }

    @Test func skippedItemNeverInheritsTheOutgoingLyricsOrAnUnrelatedOfflineDocument() {
        let first = TrackLyrics(contents: "[00:00]One", source: "Song file")
        let second = TrackLyrics(contents: "Two", source: "Song file")
        #expect(KaraokeContent(status: .opening, offline: false, cached: nil, lyrics: .loaded(first)) == .waiting)
        #expect(KaraokeContent(status: .ready, offline: false, cached: first, lyrics: .loading) == .waiting)
        #expect(KaraokeContent(status: .buffering, offline: false, cached: first, lyrics: .loaded(second)) == .ready(second))
        #expect(KaraokeContent(status: .ready, offline: true, cached: second, lyrics: .loaded(first)) == .ready(second))
        #expect(KaraokeContent(status: .ready, offline: true, cached: nil, lyrics: .loaded(first)) == .unavailable)
        #expect(KaraokeContent(status: .inactive, offline: false, cached: nil, lyrics: .loaded(first)) == .unavailable)
    }

    @Test func noEntryForInstrumentalUnavailableOrEmptyLyrics() {
        let empty = TrackLyrics(contents: "[00:02]\n[00:03]", source: "Song file")
        #expect(!empty.hasKaraokeLyrics)
        for state in [LyricsLoadState.instrumental, .failed, .unavailable, .loaded(empty)] {
            #expect(KaraokeContent(status: .ready, offline: false, cached: nil, lyrics: state) == .unavailable)
        }
    }

    @Test func untimedLyricsStayManualEvenWhilePlaybackMoves() {
        let track = TrackLyrics(contents: "First\n｜森《もり》 森\nLast", source: "Song file")
        #expect(track.hasKaraokeLyrics)
        for position in [0.0, 15, 120, 1] {
            let cue = KaraokeCue(track, at: position, ended: false)
            #expect(cue.current == nil && cue.next == nil && cue.anchor == nil && cue.highlight == nil)
        }
    }

    @Test func originalTimingFollowsRepeatedLinesBlankMarkersTiesAndBackwardSeeks() {
        let track = TrackLyrics(contents: """
        [offset:-500]
        [00:01.50][00:07.50]Again
        [00:03.50]Superseded
        [00:03.50]
        [00:04.50]
        [00:08.50]Last
        """, source: "Lyrics file")
        let cases: [(Double, Int?, Int?)] = [
            (0.999, nil, 0), (1, 0, 4), (3, nil, 4), (4.25, nil, 4),
            (7, 4, 5), (8, 5, nil), (42, 5, nil), (2.5, 0, 4)
        ]
        for (time, current, next) in cases {
            let cue = KaraokeCue(track, at: time, ended: false)
            #expect(cue.current?.id == current)
            #expect(cue.next?.id == next)
            #expect(cue.anchor?.id == (current ?? next))
            #expect(cue.highlight == nil)
        }
        let end = KaraokeCue(track, at: 42, ended: true)
        #expect(end.current == nil && end.next == nil && end.highlight == nil)
    }

    @Test func savedRangesUseTheActualOccurrenceAndClearDuringRests() async throws {
        typealias Store = SyncedLyricsStore
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(applicationSupport: root)
        let version = Store.Version.complete(size: 8, sha256: Data(repeating: 3, count: 32))
        let recording = Store.Recording(scope: "fixture", id: "forest", version: version, currentVersion: { version })
        let text = "🌙 ｜森《もり》 森"
        let original = Store.Original(source: .embedded, text: "\(text)\nPlain\nOriginal\nEcho", lines: [
            .init(sequence: 81, text: text, time: 1),
            .init(sequence: 27, text: "Plain", time: nil),
            .init(sequence: 3, text: "Original", time: 7),
            .init(sequence: 72, text: "Echo", time: 9)
        ])
        let ruby = (text as NSString).range(of: "森")
        let bare = (text as NSString).range(of: "森", options: .backwards)
        let first = Store.Word(location: ruby.location, length: ruby.length, start: 2, end: 2.75)
        let second = Store.Word(location: bare.location, length: bare.length, start: 3.25, end: 4)
        let saved = try await store.synchronize(recording, original: original,
            producer: .init(modelVersion: "fixture", algorithmVersion: 1), currentOriginal: { original }) {
            Store.Alignment(duration: 12, lines: [
                .init(start: 2, end: 4, words: [first, second]), nil, nil,
                .init(start: 5, end: 6, words: [.init(location: 0, length: 4, start: 5, end: 6)])
            ])
        }
        let track = TrackLyrics(saved: saved)
        func cue(_ time: Double) -> KaraokeCue { KaraokeCue(track, at: time, ended: false) }
        #expect(cue(1.5).current == nil)
        #expect(cue(2).current?.id == 81 && cue(2).next?.id == 72)
        #expect(cue(2).highlight?.word == first)
        #expect(cue(2.75).highlight == nil && cue(2.75).current?.id == 81)
        #expect(cue(3.25).highlight?.word == second)
        #expect(cue(4).current == nil && cue(4).highlight == nil && cue(4).anchor?.id == 72)
        #expect(cue(6).next?.id == 3 && cue(6).highlight == nil)
        #expect(cue(7).current?.id == 3 && cue(7).highlight == nil)
        #expect(cue(2).highlight?.word == first)
        let rendered = LyricWordText(try #require(cue(2).current?.text), showsReadings: true)
        #expect(rendered.spoken == "🌙 もり 森")
        #expect(rendered.displayRange(ruby) == NSRange(location: 3, length: 1))
        #expect(rendered.displayRange(bare) == NSRange(location: 5, length: 1))
        #expect(KaraokeCue(track, at: 2, ended: true).highlight == nil)

        let originalTiming = try await store.setUseSyncedTiming(false, for: recording, matching: original)
        let restored = KaraokeCue(TrackLyrics(saved: originalTiming), at: 2, ended: false)
        #expect(restored.current?.id == 81 && restored.next?.id == 3 && restored.highlight == nil)
        #expect(restored.current?.text == text)

        let item = UUID()
        let originalTrack = TrackLyrics(saved: originalTiming)
        let retry = try #require(KaraokeTimingRetry(item: item, content: .ready(track), offline: false, issue: .change))
        #expect(!retry.enabled && track.savedSync?.useSyncedTiming == true)
        #expect(retry.matches(item: item, state: .loaded(track)))
        #expect(!retry.matches(item: UUID(), state: .loaded(track)))
        #expect(!retry.matches(item: item, state: .loaded(originalTrack)))
        #expect(KaraokeTimingRetry(item: item, content: .ready(originalTrack), offline: false, issue: .change)?.enabled == true)
        #expect(KaraokeTimingRetry(item: item, content: .ready(track), offline: true, issue: .change) == nil)
        #expect(KaraokeTimingRetry(item: item, content: .ready(track), offline: false, issue: .remove) == nil)
    }

    @Test @MainActor func headerSymbolsKeepTheirTargetsAtEveryTextSize() {
        let icons: [KaraokeHeaderIcon] = [.style, .options, .close]
        #expect(icons.map(\.rawValue) == ["paintpalette", "ellipsis", "xmark"])
        for size in [DynamicTypeSize.large, .accessibility1, .accessibility3, .accessibility5] {
            for icon in icons {
                let host = UIHostingController(rootView: icon.dynamicTypeSize(size))
                let measured = host.sizeThatFits(in: CGSize(width: 300, height: 150))
                #expect(measured == CGSize(width: 44, height: 44))
            }
        }
    }

    @Test @MainActor func posterLargeTitleKeepsTwoLinesWithoutSpendingTheLyricReservation() {
        let cover = UIImage(systemName: "circle.fill")
        func height(_ artwork: UIImage?, poster: Bool) -> CGFloat {
            let title = KaraokeHeaderTitle(title: "Harbor Line", artist: "June Ferry", artwork: artwork,
                                           compact: false, muted: .gray, accessibilityPoster: poster)
            let host = UIHostingController(rootView: title.dynamicTypeSize(.accessibility5))
            return host.sizeThatFits(in: CGSize(width: 192, height: 400)).height
        }
        let compact = height(cover, poster: true)
        #expect(compact >= 44 && compact < 67)
        #expect(compact == height(nil, poster: true))
        #expect(compact < height(cover, poster: false))
    }

    @Test @MainActor func unverifiedArtworkCannotRepaintAPresentedPoster() {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let playback = PlaybackController(model: model)
        let foreign = UIImage(systemName: "circle.fill")
        let warm = LyricMVPalette(base: .paper, swatches: [.dark, .dark, .paper])
        playback.holdPosterPalette(.fallback, for: playback.itemID, picture: foreign)
        playback.holdPosterPalette(warm, for: playback.itemID, picture: foreign)
        #expect(playback.posterPalette == .fallback && playback.posterPicture == nil)
        #expect(warm.retainingGround(of: .fallback).colors.ground == LyricMVPalette.fallback.colors.ground)
        #expect(LyricMVPalette.fallback.retainingGround(of: warm).colors.ground == warm.colors.ground)
    }

    @Test @MainActor func clearedTelegramPosterRejectsLatePicturesAcrossStyleChangesButKeepsSongArtwork() throws {
        let suite = "KaraokeTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var deck = LyricMVThemeDeck(defaults: defaults)
        let item = UUID(), generation = UUID()
        let listen = deck.load(itemID: item)
        deck.draw(.presentation, listen: listen, activeListen: listen)
        let thumbnail = UIImage(), embedded = UIImage()
        func cover(_ image: UIImage) -> PosterCover {
            PosterCover(key: PosterCoverKey(item: item, artwork: image), palette: .fallback, picture: image)
        }
        let cached = PlaybackController.PosterPicture(cover: cover(thumbnail), source: .telegramThumbnail(generation))
        let song = PlaybackController.PosterPicture(cover: cover(embedded), source: .artwork)
        var held = cached.eligible(for: item, telegramGeneration: generation)
        #expect(held?.cover.picture === thumbnail)
        #expect(held?.eligible(for: UUID(), telegramGeneration: generation) == nil)

        // Clearing revokes the held thumbnail even if the song's artwork is now live.
        held = held?.eligible(for: item, telegramGeneration: nil)
        #expect(held == nil)
        #expect(cached.eligible(for: item, telegramGeneration: nil) == nil)
        #expect(song.eligible(for: item, telegramGeneration: nil)?.cover.picture === embedded)

        let previous = deck.theme
        deck.draw(.change, listen: listen, activeListen: listen)
        #expect(deck.theme != previous)
        // A late preparation from before the clear cannot enter either style,
        // even if a new generation has since been granted for this item.
        #expect(cached.eligible(for: item, telegramGeneration: nil) == nil)
        let next = UUID()
        #expect(cached.eligible(for: item, telegramGeneration: next) == nil)
        #expect(song.eligible(for: item, telegramGeneration: next)?.cover.picture === embedded)
    }

    @Test @MainActor func longHeaderDropsCoverThenShortensWithoutAddingRows() {
        let cover = UIImage(systemName: "circle.fill")
        for size in [DynamicTypeSize.large, .accessibility1, .accessibility3, .accessibility5] {
            let title = KaraokeHeaderTitle(title: String(repeating: "夜の信号 Night Signals ", count: 8),
                                           artist: nil, artwork: cover, compact: false, muted: .gray)
            let host = UIHostingController(rootView: title.dynamicTypeSize(size))
            // 235 pt on a book pane, less three 44 pt icons and three 10 pt gaps.
            let narrow = host.sizeThatFits(in: CGSize(width: 73, height: 300))
            let wide = host.sizeThatFits(in: CGSize(width: 400, height: 300))
            #expect(narrow.width <= 73)
            #expect(narrow.height == wide.height)
            if size == .large { #expect(narrow.height == 44) }
        }
    }

    @Test @MainActor func readingAndMenusIndependentlySuspendRest() {
        let activity = KaraokeActivity()
        let item = UUID()
        #expect(activity.allowsRest(for: item))
        var reading = KaraokeReaderActive.defaultValue
        KaraokeReaderActive.reduce(value: &reading) { true }
        KaraokeReaderActive.reduce(value: &reading) { false }
        activity.reading = reading
        #expect(!activity.allowsRest(for: item))
        activity.menuOpen = true
        activity.reading = false
        #expect(!activity.allowsRest(for: item))
        activity.menuOpen = false
        #expect(activity.allowsRest(for: item))
    }

    @Test @MainActor func nativeHoldPreviewsUntilOneReleaseAndDiscardsCancelledOrReplacedTouches() {
        let activity = KaraokeActivity()
        let item = UUID()
        let slider = UISlider()
        slider.maximumValue = 100
        slider.value = 0
        var preview: Double?
        var commits = [Double]()
        func position(_ id: UUID) -> PlaybackPositionSlider {
            PlaybackPositionSlider(item: id, elapsed: 0, total: 100, karaoke: true, ink: nil, activity: activity) { _, value in
                preview = value
            } commit: { _, value in
                commits.append(value)
            }
        }
        let coordinator = position(item).makeCoordinator()
        coordinator.install(on: slider)
        defer { PlaybackPositionSlider.dismantleUIView(slider, coordinator: coordinator) }
        slider.sendActions(for: .touchDown)
        #expect(!activity.allowsRest(for: item) && preview == 0)
        slider.value = 42
        slider.sendActions(for: .valueChanged)
        #expect(!activity.allowsRest(for: item) && preview == 42 && commits.isEmpty)
        slider.sendActions(for: .touchUpOutside)
        slider.sendActions(for: .touchUpInside)
        slider.sendActions(for: .valueChanged)
        #expect(activity.allowsRest(for: item) && commits == [42])

        slider.sendActions(for: .touchDown)
        slider.sendActions(for: .touchCancel)
        slider.sendActions(for: .valueChanged)
        slider.sendActions(for: .touchUpInside)
        #expect(activity.allowsRest(for: item) && preview == nil && commits == [42])

        slider.sendActions(for: .touchDown)
        let next = UUID()
        coordinator.owner = position(next)
        #expect(activity.allowsRest(for: next))
        slider.sendActions(for: .touchUpInside)
        #expect(commits == [42])
        slider.sendActions(for: .touchDown)
        slider.value = 21
        slider.sendActions(for: .touchUpInside)
        #expect(activity.allowsRest(for: next) && commits == [42, 21])
    }

    @Test @MainActor func backToNowSpeaksTheOccurrenceWithoutAnnouncingRestsAsCurrent() {
        let track = TrackLyrics(contents: "[00:01]｜森《もり》\n[00:02]\n[00:04]Again", source: "Song file")
        func message(at position: Double, ended: Bool = false) -> String {
            let cue = KaraokeCue(track, at: position, ended: ended)
            return LoadedLyricsPanel.returnAnnouncement(for: cue, suggestions: [:])
        }
        #expect(message(at: 0) == "Next line: もり")
        #expect(message(at: 1) == "Now: もり")
        #expect(message(at: 3) == "Next line: Again")
        #expect(message(at: 5, ended: true) == "End of lyrics.")
    }

    @Test @MainActor func classicSliderSeparatesTheTracksAndThumbOnTheIncreasedContrastBase() throws {
        typealias Swatch = LyricMVPalette.Swatch
        let slider = UISlider()
        KaraokeControls.style(slider)
        // Draw the actual image over the flat backdrop before measuring sRGB.
        func sample(_ image: UIImage? = nil, rim: Bool = false) throws -> Swatch {
            var bytes = [UInt8](repeating: 0, count: 4)
            let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
            let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            try bytes.withUnsafeMutableBytes { data in
                let context = try #require(CGContext(data: data.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                    bytesPerRow: 4, space: space, bitmapInfo: format))
                context.setFillColor(UIColor(KaraokePalette.base).cgColor)
                context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
                if let image {
                    let cg = try #require(image.cgImage)
                    let x = rim ? image.scale : CGFloat(cg.width / 2)
                    context.draw(cg, in: CGRect(x: -x, y: -CGFloat(cg.height / 2), width: CGFloat(cg.width), height: CGFloat(cg.height)))
                }
            }
            return Swatch(red: Double(bytes[0]) / 255, green: Double(bytes[1]) / 255, blue: Double(bytes[2]) / 255)
        }
        let base = try sample()
        let elapsed = try sample(slider.minimumTrackImage(for: .normal))
        let remaining = try sample(slider.maximumTrackImage(for: .normal))
        let image = try #require(slider.thumbImage(for: .normal))
        let thumb = try sample(image), rim = try sample(image, rim: true)
        #expect(remaining.contrast(with: base) >= 3)
        #expect(elapsed.contrast(with: remaining) >= 3)
        #expect(elapsed.contrast(with: rim) >= 3)
        #expect(thumb.contrast(with: rim) >= 3)
        #expect(thumb.contrast(with: remaining) >= 3)
    }

    @Test(arguments: [false, true]) @MainActor
    func rotationDefersTheSheetColumnHandoffUntilKaraokeCloses(inColumn: Bool) {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(isolatedRoot: root)
        let viewer = ViewerCenter(model: model, playback: PlaybackController(model: model))
        viewer.regularWidth = inColumn
        viewer.present(.nowPlaying)
        viewer.playerSection = .lyrics
        let presenter = viewer.frontHost
        viewer.karaokeInColumn = inColumn
        viewer.posterKaraoke = true

        viewer.regularWidth = !inColumn
        #expect(viewer.columnMode == inColumn)
        #expect(viewer.frontHost == presenter)
        viewer.karaokeInColumn = nil
        #expect(viewer.columnMode != inColumn)
        #expect(viewer.surface == .nowPlaying && viewer.playerSection == .lyrics)
        #expect(viewer.posterKaraoke)

        viewer.karaokeInColumn = viewer.columnMode
        viewer.closeSurface()
        #expect(viewer.karaokeInColumn == nil && !viewer.posterKaraoke)
        // Minimizing is not a new playback session; preserve an explicit tab.
        #expect(viewer.playerSection == .lyrics)
    }

    @Test @MainActor func returningFromKaraokeReleasesAnOldManualScrollAnchor() {
        let reading = LyricReadingPosition()
        let item = UUID()
        reading.remember(8, for: item)
        #expect(reading.anchor(for: item) == .line(8))
        reading.returnFromKaraoke()
        #expect(reading.anchor(for: item) == nil)
        #expect(reading.karaokeReturns == 1)
        reading.returnFromKaraoke()
        #expect(reading.karaokeReturns == 2)
    }
}
