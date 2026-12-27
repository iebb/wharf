import CoreText
import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct SingableLineTests {
    private let font = UIFont.systemFont(ofSize: 100)
    private let area = CGRect(x: 36, y: 28, width: 568, height: 144)

    private func fold() throws -> LyricMVPanes {
        try #require(LyricMVPanes(width: 640, division: CGRect(x: 304, y: 0, width: 32, height: 200)))
    }

    private func set(_ text: String, size: CGFloat = 32, panes: LyricMVPanes? = nil) throws -> SingableLine {
        try #require(SingableLine(lyric: LyricWordText(text, showsReadings: true), font: font,
                                  maximumSize: size, minimumSize: size, area: area, panes: panes))
    }

    private func width(_ text: String) -> CGFloat {
        let run = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font]) as CFAttributedString)
        return CGFloat(CTLineGetTypographicBounds(run, nil, nil, nil))
    }

    @Test func literalGapsAndOccurrencesUseOriginalUTF16() throws {
        let text = "🌙 e\u{301}  red  red　「｜山《やま》」"
        let raw = text as NSString
        let line = try set(text)
        let accent = try #require(line.rects(for: raw.range(of: "e\u{301}")).first)
        let first = try #require(line.rects(for: raw.range(of: "red")).first)
        let last = try #require(line.rects(for: raw.range(of: "red", options: .backwards)).first)
        let quote = try #require(line.rects(for: raw.range(of: "「")).first)
        let mountain = try #require(line.rects(for: raw.range(of: "山")).first)
        #expect(line.rows.count == 1)
        #expect(accent.maxX < first.minX && first.maxX < last.minX)
        #expect(abs(last.minX - first.maxX - width("  ") * 0.32) < 0.5)
        #expect(abs(quote.minX - last.maxX - width("　") * 0.32) < 0.5)
        #expect(quote.midX < mountain.midX)
        #expect(line.rects(for: raw.range(of: "やま")).isEmpty)
        #expect(line.rects(for: NSRange(location: NSNotFound, length: 3)).isEmpty)
        for sample in ["red box 山", "redbox 山"] {
            let layout = try set(sample)
            let red = try #require(layout.rects(for: (sample as NSString).range(of: "red")).first)
            let box = try #require(layout.rects(for: (sample as NSString).range(of: "box")).first)
            let gap = sample.hasPrefix("red ") ? width(" ") * 0.32 : 0
            #expect(abs(box.minX - red.maxX - gap) < 0.5)
        }
    }

    @Test func rubyFollowsTheStemNotTheEntireTimedWord() throws {
        let text = "Blue ｜待つ《まつ》｜食べる《たべる》｜烏鵲《うじゃく》"
        let raw = text as NSString
        let line = try set(text)
        for (stem, suffix) in [("待", "つ"), ("食", "べる")] {
            let marked = try #require(line.rects(for: raw.range(of: stem)).first)
            let plain = try #require(line.rects(for: raw.range(of: suffix)).first)
            let word = try #require(line.rects(for: raw.range(of: stem + suffix)).first)
            #expect(marked.minY < plain.minY - 6)
            #expect(abs(marked.maxX - plain.minX) < 0.5)
            #expect(word.insetBy(dx: -0.1, dy: -0.1).contains(marked) && word.insetBy(dx: -0.1, dy: -0.1).contains(plain))
        }
        let group = line.rects(for: raw.range(of: "烏鵲"))
        #expect(group.count == 1)
        #expect(line.rects(for: raw.range(of: "｜烏鵲《うじゃく》")) == group)
        #expect(line.rects(for: raw.range(of: "烏")).isEmpty)
    }

    @Test func intactLatinUsesActualOverhangsAndCentersAtTheSuppliedOrigin() throws {
        let text = "L’e\u{301}te\u{301}!"
        let face = UIFont.italicSystemFont(ofSize: 100)
        let lyric = LyricWordText(text, showsReadings: true)
        let line = try #require(SingableLine(lyric: lyric, font: face, maximumSize: 46, minimumSize: 21, area: area))
        let run = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: face]) as CFAttributedString)
        let advance = CGFloat(CTLineGetTypographicBounds(run, nil, nil, nil))
        let ink = CTLineGetBoundsWithOptions(run, .useGlyphPathBounds)
        let row = try #require(line.rows.first)
        #expect(line.pointSize == 46 && line.rows.count == 1)
        #expect(abs(row.width - (max(advance, ink.maxX) - min(0, ink.minX)) * 0.46) < 0.5)
        #expect(abs(row.midX - area.midX) < 0.01 && abs(row.midY - area.midY) < 0.01)
        #expect(area.contains(row) && row.height >= ink.height * 0.46 - 0.01)
        let tiny = CGRect(x: 0, y: 0, width: row.width * 0.7, height: 300)
        #expect(SingableLine(lyric: lyric, font: face, maximumSize: 60, minimumSize: 46, area: tiny) == nil)
    }

    @Test func balanceAtTwoRowsAndUseAThirdOnlyWhenNeeded() throws {
        let box = CGRect(x: 42, y: 19, width: 10 + width("echo echo") * 0.32, height: 200)
        for count in [4, 6, 7] {
            let text = Array(repeating: "echo", count: count).joined(separator: " ")
            let fit = SingableLine(lyric: LyricWordText(text, showsReadings: true), font: font,
                                   maximumSize: 32, minimumSize: 32, area: box)
            if count == 7 { #expect(fit == nil); continue }
            let line = try #require(fit)
            #expect(line.rows.count == count / 2)
            #expect(line.rects(for: NSRange(location: 0, length: text.utf16.count)).count == count / 2)
            for row in line.rows {
                #expect(box.contains(row))
                #expect(abs(row.midX - box.midX) < 0.01)
                #expect(abs(row.width - width("echo echo") * 0.32) < 1)
            }
        }
    }

    @Test func foldBalancesOriginalWhitespaceOrContinuousJapanese() throws {
        let panes = try fold()
        for text in ["Bay ｜夜空《よぞら》　Bay ｜夜空《よぞら》", "青空青空"] {
            let line = try set(text, panes: panes)
            let clips = line.rects(for: NSRange(location: 0, length: text.utf16.count))
            try #require(clips.count == 2)
            #expect(clips[0].maxX < panes.left && clips[1].minX > panes.left + panes.gutter)
            #expect(abs(clips[0].width - clips[1].width) < 0.5)
            #expect(abs(clips[0].midX - (area.minX + panes.left) / 2) < 0.5)
            #expect(abs(clips[0].midY - clips[1].midY) < 0.5)
        }
        for text in ["｜烏鵲《うじゃく》", "can’t"] {
            let line = try set(text, panes: panes)
            #expect(line.rows.count == 1)
            #expect(line.rows.allSatisfy { $0.maxX < panes.left || $0.minX > panes.left + panes.gutter })
        }
    }

    @Test(arguments: ["待って", "食べて", "見て", "信じて", "読んで", "｜待《ま》って", "｜見《み》て"])
    func noOrphanedVerbEndingEvenWithAnIndependentCue(_ text: String) throws {
        let line = try set(text, panes: fold())
        let last = text.utf16.count - 1
        let body = try #require(line.rects(for: NSRange(location: 0, length: last)).first)
        let cue = try #require(line.rects(for: NSRange(location: last, length: 1)).first)
        #expect(line.rows.count == 1)
        #expect(body.midX < cue.midX && abs(body.maxX - cue.minX) < 0.5)
        let narrow = CGRect(x: 0, y: 0, width: body.width + 12, height: 180)
        #expect(SingableLine(lyric: LyricWordText(text, showsReadings: true), font: font,
                             maximumSize: 32, minimumSize: 32, area: narrow) == nil)
    }

    @Test func wordInitialTeCanStartTheSecondPane() throws {
        let panes = try fold()
        let line = try set("そのてのひら", panes: panes)
        let before = try #require(line.rects(for: NSRange(location: 0, length: 2)).first)
        let host = line.rects(for: NSRange(location: 2, length: 4))
        try #require(host.count == 1)
        #expect(before.maxX < panes.left && host[0].minX > panes.left + panes.gutter)
    }

    @Test(arguments: ["阿弥陀籤(あみだくじ)", "阿弥陀籤（あみだくじ）"])
    func literalParenthesisAndBaseFitAsOneOrDeferToReader(_ text: String) throws {
        let panes = try fold()
        let lyric = LyricWordText(text, showsReadings: false)
        let line = try #require(SingableLine(lyric: lyric, font: font, maximumSize: 46, minimumSize: 17,
                                             area: area, panes: panes))
        #expect(line.rows.count == 1 && line.pointSize < 32)
        #expect(line.rects(for: (text as NSString).range(of: "あみだくじ")).count == 1)
        #expect(abs(line.rows[0].width - width(text) * line.pointSize / 100) < 1)
        #expect(SingableLine(lyric: lyric, font: font, maximumSize: 46, minimumSize: 32,
                             area: area, panes: panes) == nil)
    }

    @Test func clippedRedrawTintsTheReadingAndKeepsInkOutsideTheFold() throws {
        let panes = try fold()
        let text = "｜待つ《まつ》 待つ"
        let line = try set(text, size: 72, panes: panes)
        let clip = try #require(line.rects(for: (text as NSString).range(of: "待")).first)
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let cg = try #require(CGContext(data: nil, width: 640, height: 200, bitsPerComponent: 8, bytesPerRow: 2560,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info))
        cg.translateBy(x: 0, y: 200)
        cg.scaleBy(x: 1, y: -1)
        line.draw(in: cg, color: .blue)
        cg.clip(to: clip)
        line.draw(in: cg, color: .red, stroke: 1.5)
        let pixels = try #require(cg.data).assumingMemoryBound(to: UInt8.self)
        var red = CGRect.null, blue = CGRect.null, inFold = false
        for y in 0..<200 {
            for x in 0..<640 {
                let i = 4 * (640 * y + x)
                if pixels[i + 3] == 0 { continue }
                let dot = CGRect(x: CGFloat(x), y: CGFloat(y), width: 1, height: 1)
                if pixels[i] > 128 { red = red.union(dot) }
                if pixels[i + 2] > 128 { blue = blue.union(dot) }
                if dot.minX >= panes.left && dot.maxX <= panes.left + panes.gutter { inFold = true }
            }
        }
        #expect(!inFold && !red.isEmpty && !blue.isEmpty)
        #expect(red.minX >= clip.minX - 1 && red.maxX <= clip.maxX + 1)
        #expect(red.height > clip.height * 0.85)
        #expect(blue.maxX > panes.left + panes.gutter)
    }
}
