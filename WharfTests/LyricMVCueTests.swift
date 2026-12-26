import Foundation
import Testing
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
struct LyricMVCueTests {
    private func movie(_ track: TrackLyrics, at position: Double, ended: Bool = false,
                       suggestions: [Int: [LyricWordText.Ruby]] = [:], itemID: UUID? = nil,
                       showsReadings: Bool = true) -> LyricMVCue {
        let cue = KaraokeCue(track, at: position, ended: ended)
        return LyricMVCue(track: track, cue: cue, at: position, suggestions: suggestions,
                          itemID: itemID, showsReadings: showsReadings)
    }

    @Test func untimedInvalidClockAndEOFDontSelectTheScrollAnchor() {
        let plain = TrackLyrics(contents: "Pocket observatory\nPaper rings", source: "Fixture")
        let timed = TrackLyrics(contents: "[00:01]Tin planet", source: "Fixture")
        for cue in [movie(plain, at: 3), movie(timed, at: .nan), movie(timed, at: .infinity),
                    movie(timed, at: 12, ended: true)] {
            #expect(cue.current == nil && cue.next == nil && cue.pop == nil && cue.groups.isEmpty)
        }
    }

    @Test func lineOnsetsRespectBlankBoundariesTiesSeeksAndItemChanges() throws {
        let track = TrackLyrics(contents: """
        [offset:-500]
        [00:01.50][00:08.50]Paper orbit
        [00:03.50]
        [00:05.50]Superseded
        [00:05.50]｜小舟《こぶね》
        """, source: "Lyrics file")
        let item = UUID()
        func sample(_ position: Double) -> LyricMVCue { movie(track, at: position, itemID: item) }
        let intro = sample(0.5)
        #expect(intro.current == nil && intro.pop == nil && intro.next?.source == "Paper orbit")
        let first = try #require(sample(1).pop)
        #expect(first.text.source == "Paper orbit" && first.range == nil && sample(1).groups.isEmpty)
        #expect(first.start == 1 && first.end == 3 && first.elapsed == 0)
        #expect(first.id.itemID == item && first.id.lineID == 0)
        #expect(first.elapsed(at: 0) == 0 && first.elapsed(at: 7) == 2)
        #expect(first.motionProgress(at: 1) == 0 && first.motionProgress(at: 2) == 1)
        let rest = sample(3)
        #expect(rest.current == nil && rest.pop == nil && rest.next?.spoken == "こぶね")
        #expect(sample(5).pop?.text.source == "｜小舟《こぶね》")
        let last = try #require(sample(31).pop)
        #expect(last.text.source == first.text.source && last.id != first.id)
        #expect(last.start == 8 && last.end == nil && last.elapsed == 23)
        #expect(last.motionProgress(at: 31) == 1)
        let back = try #require(sample(1.125).pop)
        #expect(back.id == first.id && back.elapsed == 0.125)
        #expect(back.motionProgress(at: 1.125) == first.motionProgress(at: 1.125))
        #expect(movie(track, at: 1.125, itemID: UUID()).pop?.id != back.id)
    }

    @Test func motionFollowsThePlayheadAndRespectsBothDensityThresholds() throws {
        func onset(_ end: String) throws -> LyricMVCue.Pop {
            let track = TrackLyrics(contents: "[00:00]Pin\n[00:\(end)]Bolt", source: "Fixture")
            return try #require(movie(track, at: 0).pop)
        }
        let regular = try onset("00.320")
        #expect(!regular.isDense && regular.motionDuration == 0.190)
        #expect(regular.scale(at: -0.01, reduceMotion: false) == 1)
        #expect(regular.scale(at: 0, reduceMotion: false) == 0.84)
        #expect(abs(regular.scale(at: 0.040, reduceMotion: false) - 1.02) < 0.000_001)
        #expect(regular.scale(at: 0.080, reduceMotion: false) == 1.08)
        #expect(abs(regular.scale(at: 0.135, reduceMotion: false) - 1.02) < 0.000_001)
        #expect(regular.scale(at: 0.190, reduceMotion: false) == 1)
        #expect(regular.scale(at: 0.300, reduceMotion: false) == 1)
        #expect(regular.scale(at: 0.080, reduceMotion: true) == 1)
        #expect(regular.scale(at: 0, reduceMotion: false, rate: 1.5) == 0.97)
        #expect(regular.scale(at: 0.045, reduceMotion: false, rate: 1.5) == 1.03)
        #expect(regular.scale(at: 0.120, reduceMotion: false, rate: 1.5) == 1)
        #expect(regular.scale(at: 0.045, reduceMotion: false, rate: 2) == 1)
        let long = try onset("00.640")
        #expect(long.scale(at: 0.080, reduceMotion: false, rate: 2) == 1.08)
        for end in ["00.180", "00.319"] {
            let dense = try onset(end)
            #expect(dense.isDense && dense.motionDuration == 0.120)
            #expect(dense.scale(at: 0, reduceMotion: false) == 0.97)
            #expect(abs(dense.scale(at: 0.0225, reduceMotion: false) - 1.015) < 0.000_001)
            #expect(dense.scale(at: 0.045, reduceMotion: false) == 1.03)
            #expect(abs(dense.scale(at: 0.0825, reduceMotion: false) - 1.0075) < 0.000_001)
            #expect(dense.scale(at: 0.120, reduceMotion: false) == 1)
            #expect(dense.scale(at: 0.045, reduceMotion: true) == 1)
            #expect(dense.scale(at: 0.045, reduceMotion: false, rate: 0.5) == 1.03)
        }
        let brief = try onset("00.179")
        #expect(brief.duration == 0.179 && brief.motionDuration == 0)
        #expect(brief.scale(at: 0.045, reduceMotion: false) == 1)
        #expect(brief.scale(at: 0, reduceMotion: false, rate: 0.5) == 1)
    }

    @Test func savedOccurrencesCarryReadingsAndLeaveRealGapsEmpty() async throws {
        typealias Store = SyncedLyricsStore
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(applicationSupport: root)
        let version = Store.Version.complete(size: 4, sha256: Data(repeating: 5, count: 32))
        let recording = Store.Recording(scope: "fixture", id: "droplet", version: version, currentVersion: { version })
        let text = "🧊 ｜水滴《すいてき》 水滴 水滴"
        let raw = text as NSString
        let first = raw.range(of: "水滴")
        let middle = NSRange(location: NSMaxRange(raw.range(of: "｜水滴《すいてき》 ")), length: 2)
        let last = raw.range(of: "水滴", options: .backwards)
        let original = Store.Original(source: .embedded, text: "\(text)\nBrass bead\n星図", lines: [
            .init(sequence: 91, text: text, time: 1),
            .init(sequence: 4, text: "Brass bead", time: 6.75),
            .init(sequence: 38, text: "星図", time: 10)
        ])
        let alignment = Store.Alignment(duration: 15, lines: [
            .init(start: 2, end: 5, words: [
                .init(location: first.location, length: first.length, start: 2.25, end: 2.75),
                .init(location: middle.location, length: middle.length, start: 3.25, end: 4),
                .init(location: last.location, length: last.length, start: 4, end: 4.125)
            ]), nil,
            .init(start: 6, end: 7, words: [
                .init(location: 0, length: 1, start: 6, end: 6.5),
                .init(location: 1, length: 1, start: 6.5, end: 7)
            ])
        ])
        let saved = try await store.synchronize(recording, original: original,
            producer: .init(modelVersion: "fixture", algorithmVersion: 1), currentOriginal: { original }) { alignment }
        let track = TrackLyrics(saved: saved)
        let both = NSRange(location: 0, length: 2)
        let suggestions = [91: [LyricWordText.Ruby(source: last, base: last, reading: "すいてき")],
                           38: [LyricWordText.Ruby(source: both, base: both, reading: "せいず")]]
        func sample(_ position: Double) -> LyricMVCue { movie(track, at: position, suggestions: suggestions) }
        let onset = sample(2.25)
        #expect(onset.current?.source == text && onset.current?.spoken == "🧊 すいてき 水滴 すいてき")
        #expect(onset.next?.source == "星図" && onset.next?.spoken == "せいず")
        #expect(onset.groups == [first, middle, last])
        let marked = try #require(onset.pop)
        #expect(marked.id.lineID == 91 && marked.range == first && marked.start == 2.25 && marked.end == 2.75)
        #expect(marked.text.source == "｜水滴《すいてき》" && marked.text.spoken == "すいてき")
        #expect(marked.text.ruby.first?.base == NSRange(location: 1, length: 2))
        #expect(marked.scale(at: 2.25, reduceMotion: false) == 0.84)
        #expect(abs(marked.scale(at: 2.330, reduceMotion: false) - 1.08) < 0.000_001)
        #expect(marked.scale(at: 2.440, reduceMotion: false) == 1)
        for position in [2.0, 2.75, 3, 4.125, 4.99] {
            let gap = sample(position)
            #expect(gap.current?.source == text && gap.pop == nil && gap.groups == onset.groups)
        }
        let bare = try #require(sample(3.875).pop)
        let suggested = try #require(sample(4).pop)
        #expect(bare.text.source == suggested.text.source && bare.id != suggested.id)
        #expect(bare.range == middle && bare.text.ruby.isEmpty && bare.elapsed == 0.625)
        #expect(suggested.range == last && suggested.text.ruby.first?.base == both)
        #expect(suggested.text.spoken == "すいてき" && suggested.isDense && suggested.elapsed == 0)
        #expect(suggested.scale(at: 4.045, reduceMotion: false) == 1)
        #expect(sample(4).groups == onset.groups && sample(5).groups.isEmpty)
        #expect(sample(5).current == nil && sample(5).pop == nil && sample(5).next?.spoken == "せいず")
        // The suggested base crosses both saved words. Never pop half of it.
        #expect(sample(6).current?.spoken == "せいず" && sample(6).pop == nil && sample(6.5).pop == nil)
        #expect(sample(6).groups.isEmpty && sample(6.5).groups.isEmpty)
        let split = movie(track, at: 6)
        #expect(split.pop?.text.source == "星")
        #expect(split.groups == [NSRange(location: 0, length: 1), NSRange(location: 1, length: 1)])
        let interrupted = try #require(movie(track, at: 6.5).pop)
        #expect(interrupted.duration == 0.5 && interrupted.isDense && interrupted.motionDuration == 0.120)
        #expect(abs(interrupted.scale(at: 6.545, reduceMotion: false) - 1.03) < 0.000_001)
        #expect(interrupted.scale(at: 6.545, reduceMotion: false, rate: 1.5) == 1)
        let withheld = try #require(sample(6.75).pop)
        #expect(withheld.id.lineID == 4 && withheld.start == 6.75 && withheld.range == nil)
        let hidden = movie(track, at: 2.375, suggestions: suggestions, showsReadings: false)
        #expect(hidden.current?.spoken == text && hidden.next?.spoken == "星図")
        #expect(hidden.pop?.id == marked.id && hidden.pop?.text.source == "水滴" && hidden.pop?.elapsed == 0.125)
        #expect(movie(track, at: 2.375, ended: true).pop == nil)
        let disabled = try await store.setUseSyncedTiming(false, for: recording, matching: original)
        let restored = movie(TrackLyrics(saved: disabled), at: 2.375)
        #expect(restored.groups.isEmpty)
        let line = try #require(restored.pop)
        #expect(line.range == nil && line.text.source == text && line.start == 1 && line.end == 6.75)
    }

    @Test func slicesKeepWholeGraphemesAndRebaseEachReading() throws {
        let source = "👩🏽‍🚀e\u{301} ｜火山《かざん》の小島（こじま）!"
        let raw = source as NSString
        let island = LyricWordText.Ruby(source: raw.range(of: "小島（こじま）"), base: raw.range(of: "小島"), reading: "こじま")
        let line = LyricWordText(source, showsReadings: true, suggestions: [island])
        let slice = try #require(line.popSlice(for: raw.range(of: "火山《かざん》の小島")))
        #expect(slice.source == "｜火山《かざん》の小島（こじま）" && slice.spoken == "かざんのこじま")
        #expect(slice.ruby.last?.base == (slice.source as NSString).range(of: "小島"))
        let accent = raw.range(of: "e\u{301}")
        #expect(line.popSlice(for: accent)?.source.utf8.elementsEqual("e\u{301}".utf8) == true)
        #expect(line.popSlice(for: raw.range(of: "👩🏽‍🚀"))?.source == "👩🏽‍🚀")
        for invalid in [NSRange(location: NSNotFound, length: 1), NSRange(location: 1, length: Int.max),
                        NSRange(location: 0, length: 0), NSRange(location: 0, length: 1), NSRange(location: 0, length: 2),
                        NSRange(location: accent.location, length: 1), raw.range(of: "山"), raw.range(of: "かざん"),
                        raw.range(of: "こじま"), raw.range(of: "小")] {
            #expect(line.popSlice(for: invalid) == nil)
        }
    }
}
