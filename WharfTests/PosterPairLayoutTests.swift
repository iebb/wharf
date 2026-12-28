import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct PosterPairLayoutTests {
    private func text(_ pieces: [String], route: Bool, latin: Bool = false) throws -> PosterPairText {
        let lyric = LyricWordText(pieces.joined(), showsReadings: true)
        var offset = 0
        let beats = pieces.enumerated().map { i, piece in
            let range = NSRange(location: offset, length: piece.utf16.count)
            offset += range.length
            return LyricMVCue.Interval(range: range, start: Double(i) / 5, end: Double(i + 1) / 5)
        }
        return try #require(PosterPairText(lyric, beats: beats, route: route, latin: latin))
    }

    @Test(arguments: [false, true]) func readingAnchorsAndVisualGroups(_ route: Bool) throws {
        let line = try text(["｜港で《みなとで》", "｜待つ《まつ》", "｜見《み》", "て"], route: route)
        let layout = try #require(PosterPairLayout(first: line, next: nil, phase: 0, route: route,
                                                   size: CGSize(width: 746, height: 234),
                                                   viewport: CGSize(width: 874, height: 402),
                                                   panes: nil, bleed: 64, scale: 1))
        let words = layout.rows.flatMap(\.words)
        try #require(words.count == 3)
        let left = try #require(words[0].notes.first)
        #expect(left.minX >= words[0].frame.minX && left.minX < words[0].frame.minX + left.height * 0.25)
        let stem = try #require(words[1].notes.first)
        #expect(stem.midX < words[1].frame.midX)
        #expect(words[2].group.parts.compactMap(\.beat).map(\.start) == [0.4, 0.6])
        for word in words {
            for note in word.notes {
                #expect(note.minX >= word.frame.minX - 0.01 && note.maxX <= word.frame.maxX + 0.01)
            }
        }
        for literal in [["阿弥陀", "籤(あみだ", "くじ)"], ["阿弥陀", "籤（あみだ", "くじ）"],
                        ["読", "んで"], ["待っ", "て"], ["見", "て"]] {
            let word = try text(literal, route: route)
            #expect(word.words.count == 1)
            #expect(word.words.flatMap(\.parts).compactMap(\.beat).count == literal.count)
        }
    }

    @Test(arguments: [2, 7, 8, 9, 12, 23])
    func bothReadingCutsFitOneAnchorOnCurrentAndPreviewRows(_ theme: Int) throws {
        let lyric = LyricWordText("｜名前《なまえ》 ｜港《みなと》", showsReadings: true)
        let line = try #require(PosterPairText(lyric, beats: [], theme: theme, latin: false))
        let size = CGSize(width: 354, height: 480)
        let layout = try #require(PosterPairLayout(first: line, next: line, phase: 0, theme: theme,
                                                   size: size, viewport: size, panes: nil, bleed: 0, scale: 1))
        try #require(layout.rows.flatMap(\.words).flatMap(\.ruby).count == 4)
        for row in layout.rows {
            let scale = row.ruby / PosterPairText.em
            for word in row.words {
                let part = try #require(word.group.parts.first { $0.note != nil })
                let note = try #require(word.ruby.first)
                for active in [false, true] {
                    let run = note.glyphs(active: active)
                    #expect(run.face == (active ? part.bold.face : part.plain.face))
                    let ink = CGRect(x: note.origin.x + run.bounds.minX * scale,
                                     y: note.origin.y - run.bounds.maxY * scale,
                                     width: run.bounds.width * scale, height: run.bounds.height * scale)
                    #expect(note.frame.insetBy(dx: -0.01, dy: -0.01).contains(ink))
                    #expect(run.advance * scale <= word.frame.width + 0.01)
                }
                #expect(word.frame.insetBy(dx: -0.01, dy: -0.01).contains(note.frame))
                if part.plain.face == part.bold.face {
                    #expect(note.cuts.plain.line === note.cuts.bold.line)
                }
            }
        }
    }

    @Test(arguments: [false, true]) func sourceOffsetsSurviveGapsAndRepeatedWords(_ route: Bool) throws {
        let line = try text(["e\u{301}cho  ", "Blue ", "Blue　", "｜山《やま》"], route: route, latin: true)
        #expect(line.words.map(\.separator) == ["", "  ", " ", "　"])
        #expect(line.words.map(\.gap) == [0, 0.6, 0.3, 1])
        #expect(line.words.flatMap(\.parts).compactMap(\.beat).map(\.range.location) == [0, 7, 12, 17])
        let contraction = try text(["can", "'t ", "sil", "ver"], route: route, latin: true)
        #expect(contraction.words.map { $0.parts.count } == [2, 2])
        let separate = try text(["見 ", "てのひら"], route: route)
        #expect(separate.words.count == 2)
    }

    @Test(arguments: [false, true]) func twoPointSizesAndBookExclusion(_ route: Bool) throws {
        let a = try text(["Blue ", "Blue ", "playing"], route: route, latin: true)
        let b = try text(["｜阿弥陀籤《あみだくじ》"], route: route)
        let seam = CGRect(x: 393, y: 0, width: 36, height: 436)
        let book = try #require(LyricMVPanes(width: 806, division: seam))
        for scale in [CGFloat(1), CGFloat(1.5)] {
            let pair = try #require(PosterPairLayout(first: a, next: b, phase: 2, route: route,
                                                     size: CGSize(width: 806, height: 436),
                                                     viewport: CGSize(width: 951, height: 669),
                                                     panes: book, bleed: 36, scale: scale))
            let first = try #require(pair.firstTarget), second = try #require(pair.nextTarget)
            #expect(first.maxX <= seam.minX - 10 && second.minX >= seam.maxX + 10)
            let size = try #require(pair.rows.first?.size)
            for row in pair.rows {
                #expect(row.next ? (0.679...0.751).contains(row.size / size) : row.size == size)
                for word in row.words { #expect((row.next ? second : first).contains(word.frame)) }
            }
            #expect(pair.rows.flatMap(\.words).flatMap(\.notes).count == 1)
        }
    }

    private typealias Pixel = SIMD4<UInt8>

    /// Keep the production bounds and transforms even when only a reserved
    /// part of the print needs backing memory. One tightly packed sRGB image.
    private func raster(_ drawing: PosterPairDrawing, at time: Double, crop: CGRect? = nil,
                        density: Int = 1) throws -> [Pixel] {
        let bounds = CGRect(origin: .zero, size: drawing.layout.size)
        let area = crop ?? bounds
        try #require(!area.isEmpty && area == area.integral && bounds.contains(area))
        let width = Int(area.width) * density, height = Int(area.height) * density
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        var pixels = [Pixel](repeating: .zero, count: width * height)
        try pixels.withUnsafeMutableBytes { buffer in
            let cg = try #require(CGContext(data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: format))
            cg.translateBy(x: 0, y: CGFloat(height))
            cg.scaleBy(x: CGFloat(density), y: -CGFloat(density))
            cg.translateBy(x: -area.minX, y: -area.minY)
            drawing.draw(cg, bounds: bounds, at: time)
        }
        return pixels
    }

    @Test(arguments: [7, 8, 9, 13])
    func onlyAnActiveWordAddsWeightInsideItsReading(_ theme: Int) throws {
        let track = TrackLyrics(contents: "[00:01]<00:01.25>｜名前《なまえ》<00:03.25>\n[00:06]｜朝《あさ》", source: "Fixture")
        let live = KaraokeCue(track, at: 1.25, ended: false)
        let inks = LyricMVInks(palette: .fallback, theme: theme)
        let direction = LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: theme)
        var frame = PosterFrame(cue: LyricMVCue(track: track, cue: live, at: 1.25), time: 1.25,
                                direction: direction, picture: nil, inks: inks)
        let size = CGSize(width: 354, height: 480)
        let page = try #require(PosterPairMeasure().compose(frame, live: live, track: track, size: size,
                                                           panes: nil, viewport: size, bleed: 0, scale: 1))
        let box: CGRect
        if theme == 13 {
            let sheet = try #require(page.layout.vertical)
            let part = try #require(sheet.columns.first?.words.first?.parts.first)
            box = part.notes.reduce(CGRect.null) { $0.union($1.frame) }
        } else {
            box = try #require(page.layout.rows.first?.words.first?.notes.first)
        }
        // Count contrasting glyph pixels, not a hue change or the perimeter
        // mark. Sample the attack before the moving wash reaches the type.
        func coverage(_ time: Double) throws -> Int {
            let draw = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
            let pixels = try raster(draw, at: time, crop: box.integral, density: 4)
            return pixels.filter { p in
                let ink = LyricMVPalette.Swatch(red: Double(p.x) / 255, green: Double(p.y) / 255, blue: Double(p.z) / 255)
                return ink.contrast(with: inks.ground) >= 3
            }.count
        }
        let waiting = try coverage(1.25.nextDown), active = try coverage(1.25), sung = try coverage(3.25)
        frame.dense = true
        let steady = try coverage(1.25)
        #expect(min(waiting, sung, steady) > 0)
        #expect(active > max(waiting, sung, steady))
    }

    @Test func pixelSignStaysStillThroughWordGapsAndRegroupedCues() throws {
        // The repeat has the same letters but one interval instead of two.
        let track = TrackLyrics(contents: """
        [00:01]<00:01>Go<00:01.25> <00:01.50>go<00:02.50>
        [00:03]<00:03>Go go<00:04.50>
        [00:05]Up
        """, source: "Fixture")
        let measure = PosterPairMeasure()
        let direction = LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: 12)
        let inks = LyricMVInks(palette: .fallback, theme: 12)
        // Integral tiles and enough vertical room for a completely text-free top strip.
        let unit = 10, width = 280, height = 600, strip = 12 * unit
        let size = CGSize(width: width, height: height)
        func render(_ time: Double, groups: Int, onset: Double?) throws -> [Pixel] {
            let live = KaraokeCue(track, at: time, ended: false)
            let cue = LyricMVCue(track: track, cue: live, at: time)
            #expect(cue.pop?.start == onset)
            let frame = PosterFrame(cue: cue, time: time, direction: direction, picture: nil, inks: inks)
            let page = try #require(measure.compose(frame, live: live, track: track, size: size,
                                                    panes: nil, viewport: size, bleed: 0, scale: 1))
            try #require(page.layout.firstTimed && page.layout.nextTarget != nil)
            try #require(page.layout.rows.allSatisfy { $0.top >= CGFloat(strip) })
            #expect(page.layout.rows.filter { !$0.next }.flatMap(\.words).count == groups)
            let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
            return try raster(drawing, at: time)
        }

        let first = try render(1.1, groups: 2, onset: 1)
        // Read the stepped silhouette and all five detached squares, not just
        // the existence of a nonblank patch. Sample colors from this same draw.
        func tile(_ x: Int, _ y: Int) -> Pixel {
            first[(y * unit + unit / 2) * width + x * unit + unit / 2]
        }
        let ground = tile(0, 0), detail = tile(21, 2), wash = tile(21, 8)
        let pattern = (2...10).map { y in
            String((16...26).map { x -> Character in
                let p = tile(x, y)
                if p == ground { return "." }
                if p == detail { return "#" }
                return p == wash ? "+" : "?"
            })
        }
        #expect(pattern == ["....###....", "+..#####...", "..#######.+", "..#######..", "..+++++++..",
                            ".+.+++++...", "....+++....", "...+.......", "........+.."])

        let samples: [(Double, Int, Double?)] = [(1.4, 2, nil), (1.8, 2, 1.5), (3.2, 1, 3)]
        for (time, groups, onset) in samples {
            let later = try render(time, groups: groups, onset: onset)
            let boundary = width * strip
            #expect(first.prefix(boundary).elementsEqual(later.prefix(boundary)), "Pixel art moved at \(time)")
            #expect(!first.dropFirst(boundary).elementsEqual(later.dropFirst(boundary)), "Lyrics didn't change at \(time)")
        }
    }

    @Test(arguments: [12, 13, 18, 23]) func ordinaryPlateKeepsTheFirstFrameAndRubyLegible(_ theme: Int) throws {
        let track = TrackLyrics(contents: "[00:01]<00:01>｜門《もん》<00:02.20> <00:02.40>Go<00:03>", source: "Fixture")
        let live = KaraokeCue(track, at: 1, ended: false)
        let cue = LyricMVCue(track: track, cue: live, at: 1)
        let direction = LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: theme)
        let size = CGSize(width: 354, height: 480)
        let measure = PosterPairMeasure()
        typealias Ink = LyricMVPalette.Swatch
        let ivory = Ink(red: 1, green: 0.94, blue: 0.8)
        let indigo = Ink(red: 0.06, green: 0.10, blue: 0.26)
        let coral = Ink(red: 1, green: 0.41, blue: 0.34)
        let palettes: [LyricMVPalette] = [.fallback, .init(base: ivory, swatches: [indigo, ivory, coral]),
                                          .init(base: indigo, swatches: [coral, ivory, indigo])]
        func pigment(_ pixel: Pixel) -> Ink {
            Ink(red: Double(pixel.x) / 255, green: Double(pixel.y) / 255, blue: Double(pixel.z) / 255)
        }
        for palette in palettes {
            for high in [false, true] {
                let inks = LyricMVInks(palette: palette, highContrast: high, theme: theme)
                let frame = PosterFrame(cue: cue, time: 1, direction: direction, picture: nil, inks: inks)
                let page = try #require(measure.compose(frame, live: live, track: track, size: size,
                                                        panes: nil, viewport: size, bleed: 0, scale: 1))
                let row = try #require(page.layout.rows.first)
                let word = try #require(row.words.first)
                let ruby = try #require(word.notes.first)
                if theme == 13 { #expect(abs(row.pad - 0.12 * row.size) < 0.001) }
                let ordinary = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
                let outline = PosterPairDrawing(frame: frame, page: page, reduced: true, reveal: nil)
                #expect(ordinary.lit(word, row: row, time: 1))
                #expect(!ordinary.lit(word, row: row, time: 2.20))
                #expect(ordinary.until == 2.20)
                let box = word.frame
                let crop = box.insetBy(dx: -row.size * 0.30, dy: -row.size * 0.30).integral
                    .intersection(CGRect(origin: .zero, size: size))
                let width = Int(crop.width) * 3
                func offset(_ x: CGFloat, _ y: CGFloat) -> Int {
                    Int((y - crop.minY) * 3) * width + Int((x - crop.minX) * 3)
                }
                let first = try raster(ordinary, at: 1, crop: crop, density: 3)
                let held = try raster(ordinary, at: 1.05, crop: crop, density: 3)
                let middle = try raster(ordinary, at: 1.60, crop: crop, density: 3)
                let last = try raster(ordinary, at: 2.199, crop: crop, density: 3)
                let bare = try raster(outline, at: 1, crop: crop, density: 3)
                let moved = first != held
                #expect(moved, "The first 50 ms must not be a quantized hold")

                // Sample the clear strip just below the reading. It crosses
                // every antialiased edge of the *actual* painted block.
                let gap = row.inkTop - 0.015 * row.size
                let left = offset(box.minX + box.width * 0.08, gap)
                let right = offset(box.maxX - box.width * 0.08, gap)
                let fill = last[left]
                #expect(first[left] == bare[left] && fill != bare[left] && last[right] == fill)
                #expect(middle[left] == fill && middle[right] == bare[right])
                let pad: CGFloat = theme == 12 || theme == 13 ? 0.06 : (theme == 18 ? 0.14 : 0.08)
                let rim = offset(box.midX, box.minY - row.size * pad)
                let contour = first[rim]
                let ink = pigment(contour)
                if theme != 23 && row.size >= 54 {
                    // A full-contrast change beyond the thin keyline, not
                    // just a change of hue in the interior of the block.
                    let y = box.minY - row.size * pad - 1.45
                    let behind = offset(box.midX - box.width * 0.14, y)
                    let ahead = offset(box.midX + box.width * 0.14, y)
                    #expect(pigment(first[behind]).contrast(with: pigment(middle[behind])) >= 3)
                    #expect(first[ahead] == middle[ahead])
                }
                #expect(pigment(bare[rim]).contrast(with: inks.ground) >= 3)
                #expect(ink.contrast(with: inks.ground) >= 3)
                #expect(abs(pigment(fill).luminance - inks.ground.luminance) < (inks.ground.isPale ? 0.11 : 0.07))
                for pixels in [first, middle, last] {
                    let readable = pixels[left...right].allSatisfy { ink.contrast(with: pigment($0)) >= (high ? 7 : 4.5) }
                    #expect(readable)
                    // Find actual solid cores in both text runs that match the rim.
                    func printed(_ region: CGRect) -> Bool {
                        let x = Int((region.minX - crop.minX) * 3)..<Int((region.maxX - crop.minX) * 3)
                        let y = Int((region.minY - crop.minY) * 3)..<Int((region.maxY - crop.minY) * 3)
                        return y.contains { j in x.contains { i in pixels[j * width + i] == contour } }
                    }
                    #expect(printed(ruby))
                    #expect(printed(CGRect(x: box.minX, y: row.inkTop, width: box.width, height: row.bottom - row.inkTop)))
                }
            }
        }
    }

    @Test func frontPageFramesOnlyTheMovingVerticalStem() throws {
        let track = TrackLyrics(contents: "[00:01]<00:01.25>｜名前《なまえ》を<00:03.25><00:03.50>坂<00:03.70>\n[00:06]｜朝《あさ》", source: "Fixture")
        let live = KaraokeCue(track, at: 1.25, ended: false)
        let frame = PosterFrame(cue: LyricMVCue(track: track, cue: live, at: 1.25), time: 1.25,
                                direction: LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: 13),
                                picture: nil, inks: LyricMVInks(palette: .fallback, theme: 13))
        let size = CGSize(width: 354, height: 480)
        let page = try #require(PosterPairMeasure().compose(frame, live: live, track: track, size: size,
                                                           panes: nil, viewport: size, bleed: 0, scale: 1))
        let sheet = try #require(page.layout.vertical)
        let draw = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        let still = PosterPairDrawing(frame: frame, page: page, reduced: true, reveal: nil)
        let mark = try #require(sheet.stroke(at: 2.25, drawing: draw))
        try #require(mark.segments.count == 1)
        let body = mark.segments[0].frame, s = body.width
        let notes = sheet.columns.flatMap(\.words).flatMap(\.parts).filter { $0.beat == mark.beat }.flatMap(\.notes)
        let ruby = notes.reduce(CGRect.null) { $0.union($1.frame) }
        try #require(!ruby.isEmpty && ruby.minX > body.maxX + 0.10 * s)
        let crop = body.union(ruby).insetBy(dx: -0.2 * s, dy: -0.04 * s).integral
            .intersection(CGRect(origin: .zero, size: size))
        let width = Int(crop.width) * 3
        func index(_ x: CGFloat, _ y: CGFloat) -> Int {
            Int((y - crop.minY) * 3) * width + Int((x - crop.minX) * 3)
        }
        let first = try raster(draw, at: 1.25, crop: crop, density: 3)
        let half = try raster(draw, at: 2.25, crop: crop, density: 3)
        let full = try raster(draw, at: 3.25.nextDown, crop: crop, density: 3)
        let quiet = try raster(still, at: 2.25, crop: crop, density: 3)
        let cap = index(body.midX, body.minY), foot = index(body.midX, body.maxY)
        let ink = first[cap]
        let wash = sheet.manuscriptPaper(frame.inks).tint
        #expect(abs(wash.luminance - frame.inks.ground.luminance) <= 0.065)
        #expect(ink == first[foot] && half[cap] == ink && full[foot] == ink)
        let tick = index(body.minX - 0.11 * s, body.minY + 0.22 * s)
        #expect(quiet[tick] != first[tick] && quiet[cap] != ink && quiet[foot] != ink)
        for sign: CGFloat in [-1, 1] {
            let side = body.midX + sign * s / 2
            let rim = side + sign * (0.10 * s - 0.5)
            let rail = side + sign * (0.10 * s - 0.65 * min(5, 0.08 * s))
            for (y, elapsed) in [(body.midY - 2, true), (body.midY + 2, false)] {
                let outline = index(rim, y), heavy = index(rail, y), inside = index(side + sign * 0.01 * s, y)
                #expect(first[outline] == ink && half[outline] == ink && full[outline] == ink)
                #expect(first[heavy] != ink && full[heavy] == ink && (half[heavy] == ink) == elapsed)
                #expect(quiet[outline] == quiet[inside] && first[inside] == quiet[inside])
                let tint = full[inside]
                #expect(tint != first[inside] && tint != ink)
                #expect(abs(Double(tint.x) - 255 * wash.red) <= 1 && abs(Double(tint.y) - 255 * wash.green) <= 1
                        && abs(Double(tint.z) - 255 * wash.blue) <= 1)
                #expect(half[inside] == (elapsed ? tint : first[inside]))
            }
        }
        // Every reading pixel, including paper between the kana, stays dry.
        for y in Int(floor((ruby.minY - crop.minY) * 3))..<Int(ceil((ruby.maxY - crop.minY) * 3)) {
            let l = y * width + Int(floor((ruby.minX - crop.minX) * 3))
            let r = y * width + Int(ceil((ruby.maxX - crop.minX) * 3))
            let fixed = first[l..<r].elementsEqual(half[l..<r]) && first[l..<r].elementsEqual(full[l..<r])
            try #require(fixed, "Front Page rail or wash touched a reading")
        }
    }

    @Test(arguments: [12, 13, 18, 19, 23]) func shortDenseAndInterruptedWordsUseTheStillContour(_ theme: Int) throws {
        let track = TrackLyrics(contents: "[00:01]<00:01>Blue<00:01.45>\n[00:04]Next", source: "Fixture")
        let live = KaraokeCue(track, at: 1, ended: false)
        let cue = LyricMVCue(track: track, cue: live, at: 1)
        let direction = LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: theme)
        let inks = LyricMVInks(palette: .fallback, theme: theme)
        let size = CGSize(width: 354, height: 480)
        let frame = PosterFrame(cue: cue, time: 1, direction: direction, picture: nil, inks: inks)
        let page = try #require(PosterPairMeasure().compose(frame, live: live, track: track, size: size,
                                                           panes: nil, viewport: size, bleed: 0, scale: 1))
        let reduced = PosterPairDrawing(frame: frame, page: page, reduced: true, reveal: nil)
        let reference = try raster(reduced, at: 1)
        #expect(reduced.outline && reduced.until == nil)
        func verify(_ drawing: PosterPairDrawing, still: Bool) throws {
            let start = try raster(drawing, at: 1), end = try raster(drawing, at: 1.399)
            let same = start == reference && end == reference
            #expect(same == still)
            #expect((drawing.until != nil) == !still)
        }
        for rate in [0.5, 0.75, 1.0, 1.25, 1.5, 2.0] {
            var sample = frame
            sample.rate = rate
            let drawing = PosterPairDrawing(frame: sample, page: page, reduced: false, reveal: nil)
            // 450 ms is exactly 300 ms at 1.5x; at 2x it is too short.
            try verify(drawing, still: rate == 2)
        }
        var dense = frame
        dense.dense = true
        // Dense pages keep their original type instead of the bolder
        // reduced-motion single-word reference. Compare like for like,
        // and insist the mark is distinct from an unlit word at release.
        let burst = PosterPairDrawing(frame: dense, page: page, reduced: false, reveal: nil)
        let calmBurst = PosterPairDrawing(frame: dense, page: page, reduced: true, reveal: nil)
        let first = try raster(burst, at: 1), held = try raster(burst, at: 1.399)
        let steady = try raster(calmBurst, at: 1), clear = try raster(burst, at: 1.45)
        let steadyMark = first == steady && held == steady && first != clear
        #expect(burst.outline && burst.until == nil && steadyMark)
        // Model a withheld row interrupting the saved time. Even the first
        // frame before that interruption must not start a fill.
        let next = LyricLine(sequence: 1, time: 1.40, text: "Next")
        let collision = PosterPairPage(current: page.current, next: next, layout: page.layout, arrival: nil)
        try verify(PosterPairDrawing(frame: frame, page: collision, reduced: false, reveal: nil), still: true)
    }

    @Test func leafUsesOpposedCornersAndAStableLeftInset() {
        let frame = CGRect(x: 18, y: 14, width: 184, height: 72)
        let shape = PosterPairDrawing.leaf(around: frame, size: 100)
        let leaf = shape.path
        #expect(abs(shape.box.width - 220) < 0.001)
        #expect(leaf.contains(CGPoint(x: 46, y: 0.01)))
        #expect(!leaf.contains(CGPoint(x: 42, y: 0.01)))
        #expect(!leaf.contains(CGPoint(x: 6, y: 6)))
        #expect(leaf.contains(CGPoint(x: 214, y: 6)))
        #expect(leaf.contains(CGPoint(x: 6, y: 94)))
        #expect(!leaf.contains(CGPoint(x: 214, y: 94)))
        let style = PosterPairLayout.Style(theme: 18)
        #expect(style.alignment(0, of: 2) == 0 && style.alignment(1, of: 2) == 0)
        #expect(style.pad >= 0.14)
    }

    @Test(arguments: [CGFloat(22), 30, 44, 60, 96, 144])
    func leafKeepsItsWholePerimeterBeyondReadingAndInk(_ size: CGFloat) {
        let rail = PosterPairDrawing.Rail(theme: 18, size: size)
        for width: CGFloat in [0.35, 1, 3, 6] {
            let frame = CGRect(x: 12, y: 24, width: width * size, height: 1.5 * size)
            let shape = PosterPairDrawing.leaf(around: frame, size: size)
            #expect(abs(shape.box.width - frame.width - size * 0.36) < 0.001)
            // The path is convex. Containing all four expanded corners proves
            // clearance along every edge, even where the long curve starts.
            let clearance = max(rail.resting, rail.travelled) / 2 + 0.12
            let envelope = frame.insetBy(dx: -clearance, dy: -clearance)
            for x in [envelope.minX, envelope.maxX] {
                for y in [envelope.minY, envelope.maxY] {
                    #expect(shape.path.contains(CGPoint(x: x, y: y)))
                }
            }
            let bounds = shape.path.boundingBoxOfPath
            #expect(abs(bounds.minX - shape.box.minX) < 0.001 && abs(bounds.minY - shape.box.minY) < 0.001)
            #expect(abs(bounds.width - shape.box.width) < 0.001 && abs(bounds.height - shape.box.height) < 0.001)
        }
    }

    @Test(arguments: [5, 12, 13, 18])
    func travelHasWeightWithoutEnteringTheType(_ theme: Int) {
        for size: CGFloat in [22, 30, 44, 54, 60, 96, 144] {
            let rail = PosterPairDrawing.Rail(theme: theme, size: size)
            #expect((1...1.5).contains(rail.outline))
            #expect(rail.travelled > rail.outline)
            if size >= 54 { #expect((4...5).contains(rail.travelled)) }
            if theme != 18 {
                let air = max(0.06 * size, rail.resting / 2 + 0.5)
                #expect(air > max(rail.resting, rail.travelled) / 2)
            }
        }
    }

    @Test func mixedSlipOnTheGridTravelsHorizontally() throws {
        let track = TrackLyrics(contents: "[00:01]<00:01>Blue <00:02>灯して<00:03.5>\n[00:05]｜雨《あめ》の夜", source: "Fixture")
        let live = KaraokeCue(track, at: 1, ended: false)
        let frame = PosterFrame(cue: LyricMVCue(track: track, cue: live, at: 1), time: 1,
                                direction: LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: 5),
                                picture: nil, inks: LyricMVInks(palette: .fallback, theme: 5))
        let size = CGSize(width: 354, height: 480)
        let page = try #require(PosterPairMeasure().compose(frame, live: live, track: track, size: size,
                                                           panes: nil, viewport: size, bleed: 0, scale: 1))
        let row = try #require(page.layout.rows.first)
        try #require(!row.next && page.layout.vertical != nil)
        let word = try #require(row.words.first)
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        #expect(drawing.until == 2 && drawing.mark(word, row: row, time: 1.5)?.progress == 0.5)
        let first = try raster(drawing, at: 1), half = try raster(drawing, at: 1.5)
        let pixels = first.indices.filter { first[$0] != half[$0] }
        #expect(!pixels.isEmpty)
        let right = Int(ceil(word.frame.midX))
        #expect(pixels.allSatisfy { $0 % Int(size.width) <= right })
    }

    @Test(arguments: Array(1...24))
    func eachHorizontalStyleTravelsOnlyOnItsActualWord(_ theme: Int) throws {
        let track = TrackLyrics(contents: "[00:01]<00:01>Blue<00:02.8> <00:02.9>Blue<00:04.7>", source: "Fixture")
        let live = KaraokeCue(track, at: 1, ended: false)
        let cue = LyricMVCue(track: track, cue: live, at: 1)
        let direction = LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: theme)
        let frame = PosterFrame(cue: cue, time: 1, direction: direction, picture: nil,
                                inks: LyricMVInks(palette: .fallback, theme: theme), rate: 2)
        let size = CGSize(width: 320, height: 304)
        let page = try #require(PosterPairMeasure().compose(frame, live: live, track: track, size: size,
                                                           panes: nil, viewport: size, bleed: 0, scale: 1))
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        let quiet = PosterPairDrawing(frame: frame, page: page, reduced: true, reveal: nil)
        let first = try #require(page.layout.rows.first)
        let word = try #require(first.words.first)
        let beat = try #require(word.group.parts.first?.beat)
        #expect(drawing.until == 2.8 && quiet.until == nil)
        #expect(drawing.progress(beat, at: 1) == 0 && quiet.progress(beat, at: 1.9) == nil)
        #expect(drawing.progress(beat, at: 2.8) == nil)
        #expect(!drawing.lit(word, row: first, time: 0.999))
        let start = try raster(drawing, at: 1)
        let before = try raster(drawing, at: 0.999)
        let visible = before != start
        #expect(visible, "Missing first frame on theme \(theme)")
        let still = try raster(quiet, at: 1) == raster(quiet, at: 2.799)
        #expect(still)
        var previous = start
        for t in [1.45, 1.49, 1.53, 1.9, 2.35] {
            let fraction = try #require(drawing.progress(beat, at: t))
            #expect(abs(Double(fraction) - (t - 1) / 1.8) < 1e-10)
            let pixels = try raster(drawing, at: t)
            let moved = pixels != previous
            #expect(moved, "Stationary ordinary word on theme \(theme) at \(t)")
            previous = pixels
        }
        let held = try raster(drawing, at: 1.9) == raster(drawing, at: 1.9)
        #expect(held)
        for time in [2.8, 2.85, 2.9] {
            let selected = page.layout.rows.flatMap { row in
                row.words.filter { drawing.lit($0, row: row, time: time) }.map(\.group.index)
            }
            #expect(selected == (time == 2.9 ? [1] : []))
        }
    }

    @Test(arguments: [7, 12, 13, 14, 18, 19, 23])
    func joinedSyllablesDoNotBorrowATimedNeighbour(_ theme: Int) throws {
        let track = TrackLyrics(contents: "[00:01]<00:01>sil<00:01.25>ver<00:03.05>", source: "Fixture")
        let live = KaraokeCue(track, at: 1, ended: false)
        let direction = LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: theme)
        let frame = PosterFrame(cue: LyricMVCue(track: track, cue: live, at: 1), time: 1,
                                direction: direction, picture: nil, inks: LyricMVInks(palette: .fallback, theme: theme))
        let size = CGSize(width: 320, height: 304)
        let page = try #require(PosterPairMeasure().compose(frame, live: live, track: track, size: size,
                                                           panes: nil, viewport: size, bleed: 0, scale: 1))
        let row = try #require(page.layout.rows.first)
        let word = try #require(row.words.first)
        try #require(row.words.count == 1 && word.group.parts.count == 2)
        let drawing = PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: nil)
        let a = try #require(drawing.mark(word, row: row, time: 1.1))
        let b = try #require(drawing.mark(word, row: row, time: 1.25))
        #expect(a.progress == nil && drawing.until == nil)
        #expect(b.progress == 0 && abs(a.right - b.left) < 0.001)
        let short = try raster(drawing, at: 1) == raster(drawing, at: 1.249)
        #expect(short)
        let different = try raster(drawing, at: 1.249) != raster(drawing, at: 1.25)
        #expect(different)
        let middle = try #require(drawing.mark(word, row: row, time: 2.15)?.progress)
        #expect(abs(middle - 0.5) < 1e-10)
        #expect(drawing.mark(word, row: row, time: 3.05) == nil)
    }

    @Test(.timeLimit(.minutes(1)), arguments: 1...24)
    func reservedArtworkStaysDarkThroughCuesAndCoverChanges(_ theme: Int) throws {
        let track = TrackLyrics(contents: """
        [00:01]<00:01>Up<00:02.40>
        [00:03.50]<00:03.50>Go<00:04> <00:04.02>go<00:04.09> <00:04.10>go<00:04.18>
        """, source: "Fixture")
        let score = LyricMVScore(track: track), intervals = PosterIntervals(track)
        let measure = PosterPairMeasure()
        let size = CGSize(width: 416, height: 176)
        let seam = CGRect(x: 200, y: 0, width: 16, height: size.height)
        let panes = try #require(LyricMVPanes(width: size.width, division: seam))
        func cover(_ base: UIColor, _ spot: UIColor) -> UIImage {
            UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { context in
                base.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
                spot.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 3, height: 8))
            }
        }
        let light = cover(.white, .red), dark = cover(.black, .cyan)
        let warm = LyricMVPalette.sample(light.cgImage), cool = LyricMVPalette.sample(dark.cgImage)
        try #require(warm != .fallback && cool != .fallback && warm != cool)

        func drawing(_ time: Double, picture: UIImage?, palette: LyricMVPalette, high: Bool = false) throws -> PosterPairDrawing {
            let live = KaraokeCue(track, at: time, ended: false)
            let projection = intervals.projection(at: time, theme: theme, reduced: false)
            let t = projection.quiet?.current.time ?? time
            let direction = score.direction(at: t).themed(theme, beat: score.beat(at: t))
            let inks = LyricMVInks(palette: palette, highContrast: high, scene: direction.scene, beat: direction.beat, theme: theme)
            let exit = projection.change.map { change in
                let old = change.previous.current.time ?? change.previousTime
                return PosterExit(change: change, direction: score.direction(at: old).themed(theme, beat: score.beat(at: old)),
                                  inks: LyricMVInks(palette: .fallback, theme: theme))
            }
            let frame = PosterFrame.projected(track: track, live: live, at: time, direction: direction, picture: picture,
                                              inks: inks, exit: exit, quiet: projection.quiet, suggestions: [:], itemID: nil)
            let page = try #require(measure.compose(frame, live: live, track: track, size: size,
                                                    panes: panes, viewport: size, bleed: 0, scale: 1))
            func sample(_ at: Double) -> PreviewPassage {
                PreviewPassage(track: track, seek: 0, running: true, theme: theme, time: at)
            }
            let reveal = page.reveal(for: sample(time), after: sample(time - 0.1), continuing: nil)
            return PosterPairDrawing(frame: frame, page: page, reduced: false, reveal: reveal)
        }

        // A preview is arriving while the first line is lit. Isolate the
        // picture itself by holding inks fixed; compare the *entire* pair.
        let overlap = try drawing(1.08, picture: nil, palette: warm)
        let alpha = try #require(overlap.reveal?.opacity(0, at: 1.08))
        try #require(alpha > 0 && alpha < 1 && overlap.layout.nextTarget != nil)
        let current = try #require(overlap.layout.rows.first)
        let word = try #require(current.words.first)
        try #require(overlap.lit(word, row: current, time: 1.08))
        let loaded = try drawing(1.08, picture: light, palette: warm)
        let before = try raster(overlap, at: 1.08)
        let visible = before.contains { $0.x < 128 }
        try #require(visible, "No visible lettering on the light ground")
        let illustrated = try raster(loaded, at: 1.08)
        let usesCover = theme == 13 || theme == 19
        if usesCover {
            let plate = try #require(loaded.layout.pictureRect).integral
            #expect(overlap.layout.pictureRect == loaded.layout.pictureRect)
            let width = Int(size.width)
            let spill = before.indices.first { i in
                let point = CGPoint(x: CGFloat(i % width) + 0.5, y: CGFloat(i / width) + 0.5)
                return before[i] != illustrated[i] && !plate.contains(point)
            }
            #expect(spill == nil, "Cover escaped its reserved area")
            let crop = try raster(loaded, at: 1.08, crop: plate)
            // Asymmetric test print: require both the stripe and the paper,
            // not just a change from the no-artwork disc.
            let stripe = crop.contains { $0.x > 250 && $0.y < 5 && $0.z < 5 }
            let paper = crop.contains { min($0.x, $0.y, $0.z) > 250 }
            #expect(stripe && paper)
        } else {
            let unchanged = before == illustrated
            #expect(unchanged, "Unexpected picture on theme \(theme)")
        }

        // On the last cue there is no preview. The entire facing leaf is
        // outside the actual row clips, even for curved and rotated lettering.
        // Front Page also has a separate plate above its own type box.
        func reserved(_ drawing: PosterPairDrawing, at time: Double) throws -> [Pixel] {
            let layout = drawing.layout
            try #require(layout.firstTimed && layout.nextTarget == nil && !layout.rows.isEmpty)
            let split = CGRect(origin: .zero, size: size).divided(atDistance: seam.midX, from: .minXEdge)
            let leaf = theme == 19 ? split.slice : split.remainder
            try #require(layout.rows.allSatisfy { $0.zone.intersection(leaf).isEmpty })
            var pixels = try raster(drawing, at: time, crop: leaf)
            if theme == 13 {
                let plate = try #require(layout.pictureRect).integral
                try #require(layout.rows.allSatisfy { $0.box.minY > plate.maxY })
                pixels += try raster(drawing, at: time, crop: plate)
            }
            return pixels
        }
        // The cover chooses the stock once. Compare complete reserved areas
        // within that choice, not unrelated songs against a universal navy.
        let songs: [(UIImage?, LyricMVPalette)] = [(nil, .fallback), (light, warm), (dark, cool)]
        let states: [(Double, Bool, Int?)] = [
            (2.60, false, nil), // quiet handover
            (3.20, false, nil), // settled before the vocal
            (3.70, false, 0), (4.04, true, 1), (4.13, false, 2),
            (4.40, true, nil)   // released, held page
        ]
        for (picture, palette) in songs {
            let normal = try drawing(3.70, picture: picture, palette: palette)
            let reference = try reserved(normal, at: 3.70)
            #expect(normal.inks.ground.isPale == (palette == warm))
            if picture == nil {
                // The fallback disc and all other art stay on the quiet navy
                // stock; allow one rounding level at antialiased edges.
                let outside = reference.first { p in
                    p.w != 255 || !(15...31).contains(p.x) || !(23...43).contains(p.y) || !(41...65).contains(p.z)
                }
                #expect(outside == nil)
                let hasGround = reference.contains(Pixel(16, 24, 42, 255))
                #expect(hasGround)
            }
            let opening = try drawing(1.08, picture: picture, palette: palette)
            let plate = opening.layout.pictureRect?.integral
            let crop = try plate.map { try raster(opening, at: 1.08, crop: $0) }
            for (time, high, active) in states {
                let sample = try drawing(time, picture: picture, palette: palette, high: high)
                #expect(sample.quiet == (active == nil))
                #expect((sample.exit != nil) == (time == 2.60 && theme != 23))
                #expect(sample.inks.ground == opening.inks.ground)
                let lit = sample.layout.rows.flatMap { row in
                    row.words.filter { sample.lit($0, row: row, time: time) }.map { $0.group.index }
                }
                #expect(lit == (active.map { [$0] } ?? []))
                if let plate, let crop {
                    #expect(sample.layout.pictureRect == opening.layout.pictureRect)
                    let fixed = try raster(sample, at: time, crop: plate) == crop
                    #expect(fixed, "Changed picture crop on theme \(theme) at \(time)")
                }
                if sample.exit == nil {
                    let same = try reserved(sample, at: time) == reference
                    #expect(same, "Reserved artwork changed on theme \(theme) at \(time), high contrast: \(high)")
                }
            }
        }
    }

    @Test(.timeLimit(.minutes(1))) func sleeveBracketsClearRubyAndDescendersAndFinishInSungInk() throws {
        let track = TrackLyrics(contents: "[00:01]<00:01>｜play《プレイ》<00:01.5>\n[00:03]Up", source: "Fixture")
        let size = CGSize(width: 240, height: 500)
        let measure = PosterPairMeasure(), intervals = PosterIntervals(track)
        let direction = LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: 19)
        let inks = LyricMVInks(palette: .fallback, theme: 19)
        func pixel(_ color: LyricMVPalette.Swatch) -> Pixel {
            func byte(_ value: Double) -> UInt8 { UInt8((255 * value).rounded()) }
            return Pixel(byte(color.red), byte(color.green), byte(color.blue), 255)
        }
        var previousSize: CGFloat = 0
        for scale: CGFloat in [1, 1.5] {
            func drawing(_ time: Double, reduced: Bool = false) throws -> PosterPairDrawing {
                let live = KaraokeCue(track, at: time, ended: false)
                let projection = intervals.projection(at: time, theme: 19, reduced: reduced)
                let cue = LyricMVCue(track: track, cue: live, at: time, quietPage: projection.quiet)
                let frame = PosterFrame(cue: cue, time: time, direction: direction, picture: nil, inks: inks)
                let page = try #require(measure.compose(frame, live: live, track: track, size: size,
                                                        panes: nil, viewport: size, bleed: 0, scale: scale))
                return PosterPairDrawing(frame: frame, page: page, reduced: reduced, reveal: nil)
            }
            let active = try drawing(1.1), finished = try drawing(1.7)
            let row = try #require(active.layout.rows.first)
            let word = try #require(row.words.first)
            let part = try #require(word.group.parts.first)
            let reading = try #require(word.notes.first)
            try #require(row.size > previousSize && !row.next && active.lit(word, row: row, time: 1.1))
            try #require(part.bold.bounds.minY < 0 && finished.quiet)
            previousSize = row.size
            let area = try #require(active.layout.firstTarget).integral
            let width = Int(area.width) * 2
            let x = word.baseX + part.x * row.size - area.minX
            let end = x + part.width * row.size
            let left = Int(ceil(2 * x)), right = Int(floor(2 * end))
            let before = Int(floor(2 * x)) - 1, after = Int(ceil(2 * end))
            try #require(left >= 0 && left < right && right <= width)

            // At 2x even a one-point finished rule has a fully covered row.
            // Require every interior device pixel across the measured advance,
            // not a center sample or a prediction of where either stroke sits.
            func bands(_ pixels: [Pixel], ink: Pixel) -> [Range<Int>] {
                var result = [Range<Int>]()
                for y in 0..<(pixels.count / width) {
                    let start = y * width
                    guard pixels[(start + left)..<(start + right)].allSatisfy({ $0 == ink }) else { continue }
                    let confined = (before < 0 || pixels[start + before] != ink) && (after >= width || pixels[start + after] != ink)
                    #expect(confined, "Stroke extends beyond the lyric advance")
                    if let last = result.last, last.upperBound == y {
                        result[result.count - 1] = last.lowerBound..<(y + 1)
                    } else { result.append(y..<(y + 1)) }
                }
                return result
            }
            let lead = active.sleeveLead(ink: inks.sig)
            let stock = [inks.ground, inks.t1, inks.t2]
            let expected = (8...20).map { inks.ground.mixed(with: inks.sig, amount: Double($0) / 20) }
                .first { trial in stock.allSatisfy { trial.contrast(with: $0) >= 3.10 } }
            let expectedLead = try #require(expected)
            #expect(pixel(lead) == pixel(expectedLead))
            #expect(stock.allSatisfy { lead.contrast(with: $0) >= 3.10 })
            #expect(inks.sig.contrast(with: inks.ground) > lead.contrast(with: inks.ground))
            let first = try raster(active, at: 1, crop: area, density: 2)
            let last = try raster(active, at: 1.5.nextDown, crop: area, density: 2)
            let still = try raster(drawing(1.1, reduced: true), at: 1.1, crop: area, density: 2)
            let light = bands(first, ink: pixel(lead)), heavy = bands(last, ink: pixel(inks.sig))
            let solid = bands(still, ink: pixel(inks.sig))
            #expect(solid == heavy)
            let top = (reading.minY - area.minY) * 2, bottom = (row.bottom - area.minY) * 2
            for marks in [light, heavy, solid] {
                try #require(marks.count == 2)
                #expect(CGFloat(marks[0].upperBound + 1) < top)
                #expect(CGFloat(marks[1].lowerBound - 1) > bottom)
            }
            // Each edge can have one fractional pixel. Count only rows
            // whose full interior width printed in the exact solid ink.
            let thin = 2 * min(1.75, max(1.25, row.size * 0.035))
            let thick = 2 * min(4.5, max(2.5, row.size * 0.09))
            for i in 0..<2 {
                #expect((Int(floor(thin)) - 1...Int(ceil(thin))).contains(light[i].count))
                #expect((Int(floor(thick)) - 1...Int(ceil(thick))).contains(heavy[i].count))
                #expect(heavy[i].count > light[i].count)
            }
            // Across both rules, everything behind the cut is the stronger
            // endpoint and everything ahead remains the lighter onset. The
            // entire reading and type (including AA edges) never participate.
            let type = (Int(floor(top)) * width)..<(Int(ceil(bottom)) * width)
            let pinned = first[type].elementsEqual(last[type])
            #expect(pinned)
            for t in [1.1, 1.25] {
                let pixels = try raster(active, at: t, crop: area, density: 2)
                let cut = 2 * (x + CGFloat((t - 1) / 0.5) * (end - x))
                let wrong = pixels.indices.first { i in
                    if type.contains(i) { return pixels[i] != first[i] }
                    let column = CGFloat(i % width) + 0.5
                    if abs(column - cut) <= 0.5 { return false }
                    return pixels[i] != (column < cut ? last[i] : first[i])
                }
                #expect(wrong == nil, "Sleeve progress escaped its prefix at \(t)")
            }
            let done = bands(try raster(finished, at: 1.7, crop: area, density: 2), ink: pixel(inks.sung))
            try #require(done.count == 1)
            #expect(CGFloat(done[0].lowerBound - 1) > bottom)
        }
    }

    @Test(arguments: [14, 23]) func enlargementDropsAnUnprintablePreviewOnly(_ theme: Int) throws {
        let track = TrackLyrics(contents: "[00:01]One\n[00:02]" + String(repeating: "m", count: 100), source: "Fixture")
        let live = KaraokeCue(track, at: 1.1, ended: false)
        let frame = PosterFrame(cue: LyricMVCue(track: track, cue: live, at: 1.1), time: 1.1,
                                direction: LyricMVDirection(scene: .quiet, mirrored: false, entryMotion: false, theme: theme),
                                picture: nil, inks: LyricMVInks(palette: .fallback, theme: theme))
        let measure = PosterPairMeasure()
        func layout(_ scale: CGFloat) throws -> PosterPairLayout {
            try #require(measure.compose(frame, live: live, track: track, size: CGSize(width: 354, height: 480),
                                         panes: nil, viewport: CGSize(width: 402, height: 874), bleed: 24, scale: scale)).layout
        }
        let a = try layout(1), b = try layout(1.5)
        #expect(a.firstTarget != nil && b.firstTarget != nil && b.nextTarget == nil)
        #expect(a.rows[0].size < b.rows[0].size)
        #expect(a.firstTimed == false && b.firstTimed == false)
    }
}
