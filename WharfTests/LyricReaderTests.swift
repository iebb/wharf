import SwiftUI
import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct LyricReaderTests {
    @Test func marksFollowActualOccurrencesThroughGapsAndBackwardSeeks() {
        let source = "🌕 e\u{301}　e\u{301}"
        let first = (source as NSString).range(of: "e\u{301}")
        let second = (source as NSString).range(of: "e\u{301}", options: .backwards)
        let timing = SyncedLyricsStore.LineTiming(start: 1, end: 5, words: [
            .init(location: first.location, length: first.length, start: 1.1, end: 2),
            .init(location: second.location, length: second.length, start: 3, end: 4)
        ])
        typealias Marks = LoadedLyricsPanel.WordMarks
        func marks(_ time: Double) -> Marks { Marks(timing, at: time) }
        #expect(Marks(nil, at: 1.1) == Marks())
        #expect(marks(1) == Marks())
        #expect(marks(1.1).singing == first)
        #expect(marks(2).singing == nil && marks(2).sung == [first])
        #expect(marks(3).singing == second && marks(3).sung == [first])
        #expect(marks(4).singing == nil && marks(4).sung == [first, second])
        #expect(marks(5) == Marks())
        #expect(marks(1.5).singing == first && marks(1.5).sung.isEmpty)
    }

    @Test func readingWeightFollowsJustItsOwnWordWithoutResizing() throws {
        let line = LyricWordText("｜空《そら》 ｜空《そら》", showsReadings: true)
        let first = try #require(line.ruby.first).base
        let second = try #require(line.ruby.last).base
        func reader(in view: UIView) -> LyricRubyText.Reader? {
            if let reader = view as? LyricRubyText.Reader { return reader }
            for child in view.subviews {
                if let reader = reader(in: child) { return reader }
            }
            return nil
        }
        // The two identical words deliberately use the same foreground. Only
        // the weight in the reading band (above the kanji) should change.
        func render(_ active: NSRange) throws -> [NSTextAttachment] {
            let row = LyricRubyText(line: line, range: active, ink: LyricsInk.singing,
                                    weight: .regular, selectable: false, scaledFontSize: 32)
            let host = UIHostingController(rootView: row.environment(\.displayScale, 3))
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            let scene = try #require(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
            let window = UIWindow(windowScene: scene)
            let root = UIViewController()
            window.rootViewController = root
            root.addChild(host)
            root.view.addSubview(host.view)
            host.didMove(toParent: root)
            window.isHidden = false
            defer { window.isHidden = true }
            host.view.frame = CGRect(x: 0, y: 0, width: 300, height: 100)
            window.layoutIfNeeded()
            host.view.layoutIfNeeded()
            let text = try #require(reader(in: host.view)?.attributedText)
            return try [first, second].map { range in
                let location = try #require(line.displayRange(range)).location
                return try #require(text.attribute(.attachment, at: location, effectiveRange: nil) as? NSTextAttachment)
            }
        }
        func readingInk(_ attachment: NSTextAttachment) throws -> Int {
            let image = try #require(attachment.image?.cgImage)
            let band = try #require(image.cropping(to: CGRect(x: 0, y: 0, width: image.width, height: image.height / 3)))
            let cg = try #require(CGContext(data: nil, width: band.width, height: band.height, bitsPerComponent: 8,
                                            bytesPerRow: band.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            cg.draw(band, in: CGRect(x: 0, y: 0, width: band.width, height: band.height))
            let bytes = try #require(cg.data).assumingMemoryBound(to: UInt8.self)
            return stride(from: 3, to: band.width * band.height * 4, by: 4).reduce(0) { $0 + Int(bytes[$1]) }
        }
        let a = try render(first), b = try render(second)
        #expect(a.map(\.bounds) == b.map(\.bounds))
        let left = try a.map { try readingInk($0) }, right = try b.map { try readingInk($0) }
        #expect(left[1] > 0 && left[0] > left[1])
        #expect(right == [left[1], left[0]])
    }

    @Test func wholeRubyOnlyAndStableWrappingAsWordsChange() throws {
        let line = LyricWordText("red  ｜星図《せいず》　Blue Bay", showsReadings: true)
        let ruby = try #require(line.ruby.first).base
        let blue = (line.source as NSString).range(of: "Blue")
        let partial = NSRange(location: ruby.location, length: 1)
        let preview = LyricRubyText(line: line, range: blue, ink: .white, weight: .medium, selectable: false,
                                    karaoke: true, posterPreview: true, sung: [ruby])
        #expect(preview.rules.isEmpty)
        for karaoke in [false, true] {
            func row(_ active: NSRange?, _ sung: [NSRange]) -> LyricRubyText {
                LyricRubyText(line: line, range: active, ink: .primary, weight: karaoke ? .medium : .regular,
                              selectable: true, scaledFontSize: karaoke ? 31 : 20, karaoke: karaoke, sung: sung)
            }
            let invalid = row(partial, [partial, NSRange(location: NSNotFound, length: 1)])
            #expect(invalid.rules.isEmpty)
            let active = row(blue, [ruby])
            #expect(active.rules.map(\.source) == [ruby, blue])
            #expect(active.rules.map(\.active) == [false, true])
            #expect(active.rules.first?.display.length == 1)
            let heights = [row(nil, []), row(ruby, []), row(blue, [ruby]), row(nil, [ruby, blue])].map { view in
                let host = UIHostingController(rootView: view.fixedSize(horizontal: false, vertical: true))
                return host.sizeThatFits(in: CGSize(width: 160, height: 1000)).height
            }
            #expect(heights[0] > 0 && Set(heights).count == 1)
        }
    }
}

@Suite struct PartialTimingTests {
    private typealias Store = SyncedLyricsStore

    // Give only the first occurrence of “Go” a word clock. Check both the
    // validated save and the same record reopened with that clock disabled.
    private func saves(_ original: Store.Original) async throws -> [Store.Saved] {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = Store(applicationSupport: root)
        let version = Store.Version.complete(size: 1, sha256: Data(repeating: 0, count: 32))
        let recording = Store.Recording(scope: "fixture", id: "partial", version: version, currentVersion: { version })
        let go = Store.LineTiming(start: 1, end: 2, words: [.init(location: 0, length: 2, start: 1, end: 2)])
        let slots: [Store.LineTiming?] = original.lines.indices.map { $0 == 0 ? go : nil }
        let saved = try await store.synchronize(recording, original: original,
            producer: .init(modelVersion: "fixture", algorithmVersion: 1), currentOriginal: { original }) {
            .init(duration: 30, lines: slots)
        }
        try await store.setUseSyncedTiming(false, for: recording, matching: original)
        let loaded = try await Store(applicationSupport: root).load(recording, matching: original)
        let reopened = try #require(loaded)
        #expect(saved.useSyncedTiming && !reopened.useSyncedTiming)
        return [saved, reopened]
    }

    @Test func blanksLabelsAndReaderOnlyTranslationsDoNotMakeASavePartial() async throws {
        let words = TrackLyrics(contents: """
        [00:01]Go
        Plain translation
        [00:03]
        [00:04]  [Chorus]
        [00:05]【Verse 2】
        [00:06]［Bridge］
        [00:07](Pre-Chorus)
        [00:08]Instrumental
        [00:09]間奏
        [00:10]Singer:
        [00:11]… — ♪
        [00:12]Lyrics by Example
        [00:13]作曲：例
        """, source: "Lyrics file")
        for saved in try await saves(words.original) {
            #expect(saved.partialTiming == nil)
        }
    }

    @Test func savedSlotWinsEvenIfTheOriginalHasInlineWordsForTheRepeat() async throws {
        let words = TrackLyrics(contents: "[00:01]Go\nPlain translation\n[00:03]Go<00:04>", source: "Lyrics file")
        for saved in try await saves(words.original) {
            let playback = TrackLyrics(saved: saved)
            #expect((playback.timing(at: 1) == nil) == saved.useSyncedTiming)
            #expect(saved.partialTiming == .lineStarts)
        }
    }

    @Test(arguments: ["(Go)", "あ", "42", "空（ルビ: そら）"])
    func missingPlainWordsHaveNoTiming(_ line: String) async throws {
        let words = TrackLyrics(contents: "Go\n[Chorus]\n\(line)", source: "Song file")
        for saved in try await saves(words.original) {
            #expect(saved.partialTiming == .untimed)
        }
    }

    @Test func mixedSavedOccurrencesUseSlotOrderNotTextOrSequenceIDs() async throws {
        let original = Store.Original(source: .sidecar, text: "[00:01]Go\nGo\n[00:03]Go", lines: [
            .init(sequence: 30, text: "Go", time: 1), .init(sequence: 17, text: "Go", time: nil),
            .init(sequence: 8, text: "Go", time: 3)
        ])
        for saved in try await saves(original) {
            #expect(saved.partialTiming == .mixed)
        }
    }
}
