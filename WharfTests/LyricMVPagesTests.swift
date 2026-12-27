import SwiftUI
import Testing
@testable import Wharf

@Suite @MainActor struct LyricMVPagesTests {
    private let seam = CGRect(x: 390, y: 0, width: 34, height: 300)

    private func pages(_ lyric: LyricWordText, groups: [NSRange], scene: LyricMVScene) throws -> LyricMVPages {
        let panes = try #require(LyricMVPanes(width: 804, division: seam))
        return try #require(LyricMVPages(lyric: lyric, groups: groups, scene: scene, panes: panes))
    }

    @Test func oneTargetWithTwoDisjointHitRegions() throws {
        let panes = try #require(LyricMVPanes(width: 804, division: seam))
        #expect(panes.left == 378 && panes.right == 368 && panes.gutter == 58)
        let path = panes.path(in: CGRect(x: 5, y: 10, width: 804, height: 44))
        for x in [20, 370, 450, 790] { #expect(path.contains(CGPoint(x: x, y: 28))) }
        for x in [385, 400, 415, 435] { #expect(!path.contains(CGPoint(x: x, y: 28))) }
        let rtl = try #require(LyricMVPanes(width: 804, division: seam, mirrored: true))
        #expect(rtl.left == panes.right && rtl.right == panes.left)
        #expect(LyricMVPanes(width: 804, division: nil) == nil)
        #expect(LyricMVPanes(width: 804, division: CGRect(x: 0, y: 100, width: 804, height: 32)) == nil)
        #expect(LyricMVPanes(width: 550, division: seam) == nil)
    }

    @Test func aCueStartingInTheGapKeepsItsOwnPageAndUTF16Range() throws {
        let text = "🌙 Wait  wait!"
        let line = LyricWordText(text, showsReadings: true)
        let raw = text as NSString
        let groups = [raw.range(of: "🌙 Wait"), raw.range(of: "  wait")]
        let spread = try pages(line, groups: groups, scene: .quiet)
        let left = try #require(spread.left.first)
        #expect(left.lyric.source == "🌙 Wait")
        #expect(spread.right.lyric.source == "  wait!")
        #expect(left.localRange(groups[1]) == nil)
        #expect(spread.right.localRange(groups[1]) == NSRange(location: 0, length: 6))
        #expect(left.lyric.source + spread.right.lyric.source == text)
    }

    @Test func separatorsFollowTheSourceRatherThanTheTimingOrScript() {
        let examples = [
            (["red", " box", " 山"], ["", " ", " "]),
            (["red", "box", " 山"], ["", "", " "]),
            (["待", "つ", "　Blue", " Bay"], ["", "", "　", " "]),
            (["e\u{301}cho ", " e\u{301}cho", "不", "停"], ["", "  ", "", ""]),
            (["can", "'t", "  sil", "ver", "!"], ["", "", "  ", "", ""])
        ]
        for (parts, gaps) in examples {
            let source = parts.joined()
            let line = LyricWordText(source, showsReadings: true)
            var offset = 0
            let groups = parts.map { part in
                defer { offset += part.utf16.count }
                return NSRange(location: offset, length: part.utf16.count)
            }
            let units = LyricMVPages.words(line, groups: groups)
            #expect(units.map(\.separator) == gaps)
            #expect(units.map(\.end) == groups.map { NSMaxRange($0) })
            let printed = units.map { $0.separator + $0.text }.joined()
            #expect(printed.utf8.elementsEqual(source.utf8))
        }
    }

    @Test func untimedOpenersTravelWithTheFollowingWordWithoutJoiningCues() {
        let text = "Call,  (reply!)"
        let raw = text as NSString
        let line = LyricWordText(text, showsReadings: true)
        let hits = [raw.range(of: "Call"), raw.range(of: "reply")]
        for groups in [[], hits] {
            let units = LyricMVPages.words(line, groups: groups)
            #expect(units.map(\.text) == ["Call,", "(reply!)"])
            #expect(units.map(\.end) == [raw.range(of: "(").location, raw.length])
        }
        // An authored range can own the mark. Never move the cut inside it.
        let assigned = LyricMVPages.words(line, groups: [raw.range(of: "Call,  ("), hits[1]])
        #expect(assigned.map(\.text) == ["Call,  (", "reply!)"])
        #expect(assigned.first?.end == hits[1].location)
    }

    @Test func longCallsIncludePunctuationAndKeepEachOccurrence() throws {
        let line = LyricWordText("Flicker, flicker, shine!", showsReadings: true)
        let groups = [NSRange(location: 0, length: 8), NSRange(location: 9, length: 8), NSRange(location: 18, length: 6)]
        let spread = try pages(line, groups: groups, scene: .rush)
        #expect(spread.left.map(\.lyric.source) == ["Flicker, ", "flicker, "])
        #expect(spread.right.role == .answer && spread.right.lyric.source == "shine!")
        #expect(spread.right.localRange(groups[2]) == NSRange(location: 0, length: 6))
        // The single-page shaper can also deliver each comma as its own tile.
        let calls = try #require(LyricMVPages.Calls(["Flicker", ",", "flicker", ",", "shine!"]))
        #expect(calls.longPair && calls.split == 2 && calls.end == 4)
        #expect(LyricMVPages.Calls(["Flicker!!", "flicker!!", "shine!"]) == nil)
        #expect(LyricMVPages.Calls(["まだまだまだ！", "まだまだまだ！", "光れ！"]) == nil)
    }

    @Test func eachOfFourCopiesMapsToOnlyItsOwnCell() throws {
        let line = LyricWordText("まだまだまだまだ光れ！", showsReadings: true)
        let groups = (0..<5).map { NSRange(location: 2 * $0, length: 2) }
        let spread = try pages(line, groups: groups, scene: .rush)
        #expect(spread.left.map(\.lyric.source) == ["まだまだ", "まだまだ"])
        #expect(spread.right.role == .answer && spread.right.lyric.source == "光れ！")
        let fragments = spread.left + [spread.right]
        for (i, original) in groups.enumerated() {
            let active = fragments.compactMap { $0.localRange(original) }
            #expect(active == [NSRange(location: (i % 2) * 2, length: 2)])
            #expect(fragments[i / 2].localRange(original) == active.first)
        }
        #expect(fragments.allSatisfy { $0.localRange(nil) == nil })
        #expect(fragments.map(\.lyric.source).joined() == line.source)
    }

    @Test func quietColumnsStartOnRightAndKeepBothKindsOfRuby() throws {
        let text = "｜夜空《よぞら》の星明り"
        let raw = text as NSString
        let star = raw.range(of: "星")
        let line = LyricWordText(text, showsReadings: true, suggestions: [.init(source: star, base: star, reading: "ほし")])
        let groups = [raw.range(of: "夜空"), raw.range(of: "の"), star, raw.range(of: "明り")]
        let spread = try pages(line, groups: groups, scene: .quiet)
        let left = try #require(spread.left.first)
        #expect(spread.right.role == .column && left.role == .column)
        #expect(spread.right.lyric.source == "｜夜空《よぞら》の")
        #expect(left.lyric.source == "星明り")
        #expect(spread.right.lyric.spoken + left.lyric.spoken == line.spoken)
        #expect(left.localRange(star) == NSRange(location: 0, length: 1))
        #expect(left.lyric.ruby.first?.base == left.localRange(star))
        #expect(spread.right.localRange(star) == nil)
    }

    @Test func lineOnlyCueDoesNotBorrowTheNextLineOrInventWordTimes() throws {
        let track = TrackLyrics(contents: "[00:01]One paper moon\n[00:05]Brass bell", source: "Fixture")
        let cue = KaraokeCue(track, at: 2, ended: false)
        let mv = LyricMVCue(track: track, cue: cue, at: 2)
        let line = try #require(mv.current)
        let spread = try pages(line, groups: mv.groups, scene: .quiet)
        #expect(mv.pop != nil && mv.pop?.range == nil && mv.next?.source == "Brass bell")
        #expect(spread.left.first?.lyric.source == "One paper ")
        #expect(spread.right.lyric.source == "moon" && spread.right.role == .horizontal)
        #expect((spread.left + [spread.right]).allSatisfy { $0.groups.isEmpty })
    }

    @Test func indivisibleAndUnsafeCutsFallBack() throws {
        let panes = try #require(LyricMVPanes(width: 804, division: seam))
        let line = LyricWordText("🌒 One paper", showsReadings: true)
        for groups in [[NSRange(location: 0, length: line.source.utf16.count)],
                       [NSRange(location: 1, length: 3), NSRange(location: 7, length: 5)]] {
            #expect(LyricMVPages(lyric: line, groups: groups, scene: .rush, panes: panes) == nil)
        }
        let ruby = LyricWordText("｜星図《せいず》", showsReadings: true)
        #expect(LyricMVPages(lyric: ruby, groups: [], scene: .quiet, panes: panes) == nil)
    }
}
