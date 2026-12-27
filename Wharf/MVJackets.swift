import UIKit

// Small, fixed-resolution separations. Don't hold on to the original album
// images, and don't use an address as a key after an image has gone away.
private struct MVJacketPlate {
    weak var source: UIImage?
    let inks: [UIColor]
    let image: CGImage
    let focus: CGPoint
    let tiles: [Int]
}

extension MVPrint {
    private static var jacketPlates: [MVJacketPlate] = []

    private func jacketSwatch(_ color: UIColor) -> LyricMVPalette.Swatch {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: nil)
        return .init(red: Double(r), green: Double(g), blue: Double(b))
    }

    private func jacketMix(_ a: UIColor, _ b: UIColor, _ fraction: Double) -> UIColor {
        jacketSwatch(a).mixed(with: jacketSwatch(b), amount: fraction).uiColor
    }

    private func jacketPlate(_ inks: [UIColor], mosaic: Bool = false) -> MVJacketPlate? {
        guard let picture else { return nil }
        let side = mosaic ? 32 : 512
        if let plate = Self.jacketPlates.first(where: {
            $0.source === picture && $0.image.width == side && $0.inks == inks
        }) { return plate }

        let format = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let bitmap = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                     bytesPerRow: side * 4, space: space, bitmapInfo: format),
              let pixels = bitmap.data?.assumingMemoryBound(to: UInt32.self) else { return nil }
        bitmap.translateBy(x: 0, y: CGFloat(side))
        bitmap.scaleBy(x: 1, y: -1)
        bitmap.interpolationQuality = .high
        UIGraphicsPushContext(bitmap)
        picture.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        UIGraphicsPopContext()

        // Stretch the 3rd–97th percentiles, so even a very dark cover prints
        // with the whole palette. Find the busiest patch for the cover crop.
        let count = side * side
        var histogram = [Int](repeating: 0, count: 256)
        var tones = [UInt8](repeating: 0, count: count)
        var detail = [Int](repeating: 0, count: 64)
        for i in 0..<count {
            let p = pixels[i]
            let red = Int((p >> 16) & 255), green = Int((p >> 8) & 255), blue = Int(p & 255)
            let y = (8 * red + 9 * green + 3 * blue) / 20
            tones[i] = UInt8(y)
            histogram[y] += 1
            if i >= side, i % side != 0 {
                let bin = (i / side * 8 / side) * 8 + (i % side * 8 / side)
                detail[bin] += abs(y - Int(tones[i - 1])) + abs(y - Int(tones[i - side]))
            }
        }
        let peak = detail.indices.max { detail[$0] < detail[$1] } ?? 27
        let focus = CGPoint(x: (CGFloat(peak % 8) + 0.5) / 8, y: (CGFloat(peak / 8) + 0.5) / 8)
        var lo = 0, hi = 255, tail = count * 3 / 100
        while lo < 255, histogram[lo] <= tail { tail -= histogram[lo]; lo += 1 }
        tail = count * 3 / 100
        while hi > lo, histogram[hi] <= tail { tail -= histogram[hi]; hi -= 1 }
        let palette: [UInt32] = inks.map { color in
            let c = jacketSwatch(color)
            func byte(_ v: Double) -> UInt32 { UInt32((min(1, max(0, v)) * 255).rounded()) }
            return 0xff000000 | (byte(c.red) << 16) | (byte(c.green) << 8) | byte(c.blue)
        }
        let lut: [Int] = (0..<256).map { value in
            min(inks.count - 1, max(0, (value - lo) * inks.count / (hi - lo + 1)))
        }
        var tiles: [Int] = []
        for i in 0..<count {
            let k = lut[Int(tones[i])]
            if mosaic { tiles.append(k) }
            pixels[i] = palette[k]
        }
        guard let image = bitmap.makeImage() else { return nil }
        let plate = MVJacketPlate(source: picture, inks: inks, image: image, focus: focus, tiles: tiles)
        Self.jacketPlates.removeAll { $0.source == nil }
        if Self.jacketPlates.count >= 6 { Self.jacketPlates.removeFirst() }
        Self.jacketPlates.append(plate)
        return plate
    }

    private func jacketPhoto(_ rect: CGRect, inks: [UIColor], letters: Bool = false) {
        scoped {
            cg.clip(to: rect)
            guard let plate = jacketPlate(inks) else {
                fill(rect, inks[0])
                if letters {
                    fill(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height / 2), inks[2])
                } else {
                    let r = min(rect.width, rect.height) * 0.42
                    oval(CGRect(x: rect.midX - r, y: rect.minY + rect.height * 0.62 - r,
                                width: r * 2, height: r * 2), inks[inks.count - 1])
                }
                return
            }
            let side = max(rect.width, rect.height) * (letters ? 1.12 : 1.02)
            let x = min(side - rect.width, max(0, plate.focus.x * side - rect.width / 2))
            let y = min(side - rect.height, max(0, plate.focus.y * side - rect.height / 2))
            cg.translateBy(x: rect.minX - x, y: rect.minY - y + side)
            cg.scaleBy(x: 1, y: -1)
            cg.interpolationQuality = .none
            cg.draw(plate.image, in: CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    // Fit once with room for the finished mark. Spread the spare height
    // between rows without stretching the type or the reading rail.
    private func jacketRows(_ groups: [[Int]], in box: CGRect, gap: CGFloat, space: CGFloat,
                            cap: CGFloat, spread: CGFloat = 0, alternate: Bool = false,
                            indent: CGFloat = 0) -> [CGRect] {
        var frames = fit(groups, in: box, gap: gap, space: space, fill: spread > 0, align: 0)
        var scale: CGFloat = 1
        for row in groups {
            guard let i = row.last else { continue }
            let em = frames[i].width * 100 / max(1, words[i].width)
            scale = min(scale, cap / max(1, em))
            if indent > 0 {
                let width = frames[i].maxX - box.minX + indent * em + frames[i].width * 0.12
                scale = min(scale, box.width / width)
            }
        }
        let top = frames.map(\.minY).min() ?? box.minY
        let bottom = frames.map(\.maxY).max() ?? box.maxY
        let free = max(0, box.height - (bottom - top) * scale)
        for (j, row) in groups.enumerated() {
            let right = row.map { frames[$0].maxX }.max() ?? box.maxX
            let slack = box.width - (right - box.minX) * scale
            let x = box.minX + (alternate && !j.isMultiple(of: 2) ? slack : 0)
            let y = groups.count == 1 ? 0.5 : 0.5 + spread * (CGFloat(j) / CGFloat(groups.count - 1) - 0.5)
            for i in row {
                let f = frames[i]
                frames[i] = CGRect(x: x + (f.minX - box.minX) * scale,
                                   y: box.minY + free * y + (f.minY - top) * scale,
                                   width: f.width * scale, height: f.height * scale)
            }
        }
        return frames
    }

    private func jacketHighlight(_ i: Int, in rect: CGRect, vertical: Bool = false) {
        draw(i, in: rect, color: color(i), vertical: vertical)
        guard active == i else { return }
        let em = vertical ? rect.height / CGFloat(max(1, words[i].glyphs)) : rect.width * 100 / max(1, words[i].width)
        scoped {
            if theme == 12 {
                let k = min(1, (floor(elapsed / 0.03) + 1) / 4)
                var block = rect.insetBy(dx: -em * 0.11, dy: -em * 0.11)
                block.size.width *= k
                cg.clip(to: block)
            } else {
                let k = 1 - pow(max(0, 1 - (elapsed + 0.03) / 0.16), 3)
                let box = rect.insetBy(dx: -em * 0.06, dy: -em * 0.06)
                let corners = [CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.minY),
                               CGPoint(x: box.maxX, y: box.maxY), CGPoint(x: box.minX, y: box.maxY)]
                cg.beginPath()
                for (j, point) in corners.enumerated() {
                    var x = point.x + (seed(i * 5 + 2 * j + 1) - 0.5) * em * 0.05
                    var y = point.y + (seed(i * 5 + 2 * j + 2) - 0.5) * em * 0.05
                    if vertical { y = box.minY + (y - box.minY) * k }
                    else { x = box.minX + (x - box.minX) * k }
                    let corner = CGPoint(x: x, y: y)
                    if j == 0 { cg.move(to: corner) } else { cg.addLine(to: corner) }
                }
                cg.closePath()
                cg.clip()
            }
            fill(bounds, sig)
            draw(i, in: rect, color: onSig, vertical: vertical)
        }
    }

    static func tilePitch(width: CGFloat, height: CGFloat) -> CGFloat {
        let rows: CGFloat = width > 1.2 * height ? 17 : 15
        return max(1, (min(width, height) / rows).rounded(), max(width, height) / 64)
    }

    func pixel() {
        let wide = w > 1.2 * h
        let box = CGRect(x: 0, y: wide ? h * 0.02 : 0, width: wide ? w * 0.74 : w,
                         height: h * (wide ? 0.93 : 0.68)).insetBy(dx: short * 0.035, dy: short * 0.035)
        let space: CGFloat = verticalScript ? 0.14 : 0.5
        let groups = rows(in: box, gap: 0.24, space: space)
        var frames = jacketRows(groups, in: box, gap: 0.24, space: space, cap: short * 0.32 * amp)
        if !wide, let y = frames.map(\.minY).min() {
            frames = frames.map { $0.offsetBy(dx: 0, dy: (box.minY - y) * 0.6) }
        }
        // Only skipped squares show the ground. Keep all five jacket tones
        // within the quiet artwork range, including the darkest fallback tile.
        let inks = [t1, jacketMix(t1, t2, 0.25), jacketMix(t1, t2, 0.5), jacketMix(t1, t2, 0.75), t2]
        let plate = jacketPlate(inks, mosaic: true)
        let unit = bookTile?.pitch ?? Self.tilePitch(width: w, height: h)
        let origin = wide ? floor(w * 0.5 / unit) * unit : artBounds.minX
        let nx = Int(ceil((artBounds.maxX - origin) / unit))
        // Count back from the facing page's origin, so a full square ends
        // where the next one begins. Both pages count up from the baseline.
        let start = bookTile?.leading == true ? artBounds.maxX - CGFloat(nx) * unit : origin
        let ny = Int(ceil(h * (wide ? 1 : 0.44) / unit))
        // The left page prints the extra columns in either orientation.
        // Count only whole cells inside the fold, never either page's own art.
        let taper = bookTile?.leading == true && bookTile?.facingWide != wide
        let added = taper ? min(3, Int((artBounds.maxX - w) / unit), nx) : 0
        let firstExtra = nx - added
        let tallRows = added > 0 ? Int(ceil(h / unit)) : ny
        let shoulder: Int = {
            guard added > 0 else { return 0 }
            // The short page already scatters its first few rows. Meet the
            // first actual edge tile, not the top of its empty grid.
            let shortRows = Int(ceil(h * 0.44 / unit))
            let facingColumn = wide ? 0 : max(0, firstExtra - 1)
            let first = (0..<shortRows).first { row in
                seed(facingColumn * 31 + row * 17 + 5) <= CGFloat(row) / CGFloat(shortRows) * 2.6 - 0.25
            } ?? shortRows
            return ny - shortRows + first
        }()
        let focus = plate?.focus ?? CGPoint(x: 0.47, y: 0.41)
        let ox = max(0, min(32 - nx, Int((focus.x * 32 - CGFloat(nx) * 0.55).rounded())))
        let oy = max(0, min(32 - ny, Int((focus.y * 32 - CGFloat(ny) * 0.5).rounded())))
        let clear = frames.map { $0.insetBy(dx: -unit / 2, dy: -unit / 2) }
        scoped {
            cg.setShouldAntialias(false)
            for j in (ny - tallRows)..<ny {
                // When the tall field is on the right, extend just the fold
                // above the short field. Both sides keep their original grid.
                for k in (j < 0 ? firstExtra : 0)..<nx {
                    let chance = seed(k * 31 + j * 17 + 5)
                    if k >= firstExtra && j < shoulder {
                        let distance = wide ? nx - 1 - k : k - firstExtra
                        guard chance < CGFloat(distance) / 3 else { continue }
                    } else {
                        let far = wide ? CGFloat(k) / CGFloat(nx) : CGFloat(j) / CGFloat(ny)
                        guard chance <= far * 2.6 - 0.25 else { continue }
                    }
                    let tile = CGRect(x: start + CGFloat(k) * unit, y: h - CGFloat(ny - j) * unit,
                                      width: unit, height: unit)
                    if clear.contains(where: { $0.intersects(tile) }) { continue }
                    let x = min(31, ox + k), y = max(0, min(31, oy + j))
                    let disc = (x - 15) * (x - 15) + (y - 13) * (y - 13) < 60
                    let index = plate?.tiles[y * 32 + x] ?? (disc ? 3 : (y > 20 ? 1 : 0))
                    fill(tile, inks[index])
                }
            }
        }
        scoped {
            if bookTile?.leading == true { cg.clip(to: bounds) }
            for i in words.indices { jacketHighlight(i, in: frames[i]) }
        }
    }

    // Upright runs, right to left. Balance by printed graphemes, not token
    // count; never break a word or detach its reading to balance two runs.
    private func jacketColumns(in box: CGRect, news: Bool) -> (frames: [CGRect], rules: [CGFloat], score: CGFloat) {
        let total = words.reduce(0) { $0 + max(1, $1.glyphs) }
        let ideal = sqrt(CGFloat(total) * box.width / box.height) * (news ? 0.9 : 1)
        let edges = words.breakEdges
        let count = min(edges.count - 1, max(1, Int(ideal.rounded())))
        var columns: [[Int]] = [], lengths: [CGFloat] = [], rails: [CGFloat] = []
        var next = 0, left = total
        for j in 0..<count {
            let target = CGFloat(left) / CGFloat(count - j)
            let start = next
            var length = 0, reading = false
            while next < edges[edges.count - (count - j)] {
                let n = max(1, words[next].glyphs)
                if j + 1 < count, length > 0, !words.joinsLeft(at: next), CGFloat(length) + CGFloat(n) / 2 >= target { break }
                reading = reading || words[next].reading != nil
                length += n
                next += 1
            }
            columns.append(Array(start..<next))
            lengths.append(CGFloat(length) * 1.03 + CGFloat(next - start - 1) * 0.10)
            rails.append(reading ? 1.36 : 1)
            left -= length
        }
        let gap = news ? min(16, box.width * 0.15 / CGFloat(count)) : 0
        let maxWidth = box.width - gap * CGFloat(count - 1)
        func size(_ j: Int, _ em: CGFloat) -> CGFloat {
            min(em * (news && j > 0 ? 0.74 : 1), box.height / lengths[j])
        }
        var low: CGFloat = 0, high = max(box.width, box.height) * 2
        for _ in 0..<16 {
            let mid = (low + high) / 2
            var width: CGFloat = 0
            for j in columns.indices { width += size(j, mid) * (rails[j] + (news ? 0.12 : 0.05)) }
            if width > maxWidth { high = mid } else { low = mid }
        }
        let sizes = columns.indices.map { size($0, low) * (news ? 1 : amp) }
        let widths = sizes.indices.map { sizes[$0] * (rails[$0] + (news ? 0.12 : 0.05)) }
        let slack = max(0, box.width - widths.reduce(0, +))
        let gutter = count > 1 ? min(slack / CGFloat(count - 1), news ? 42 : 70) : 0
        var x = box.maxX - (news ? 0 : (slack - gutter * CGFloat(count - 1)) / 2)
        var frames = [CGRect](repeating: .zero, count: words.count)
        var rules: [CGFloat] = [], score: CGFloat = 0
        for (j, column) in columns.enumerated() {
            let s = sizes[j]
            x -= widths[j]
            var y = j.isMultiple(of: 2) ? box.minY : box.maxY - s * lengths[j]
            for i in column {
                let n = CGFloat(max(1, words[i].glyphs))
                let width = words[i].reading == nil ? s : s * 1.36
                frames[i] = CGRect(x: x + s * (news ? 0.06 : 0.025), y: y, width: width, height: s * n * 1.03)
                y += frames[i].height + s * 0.10
                score += s * s * n
            }
            if j + 1 < count { rules.append(x - gutter / 2) }
            x -= gutter
        }
        return (frames, rules, score)
    }

    func frontPage() {
        let wide = w > h * 1.2
        let u = min(1, short / 300)
        let thin = u * 1.5
        let rule = jacketMix(ground, ink, 0.5), light = jacketMix(ground, ink, 0.06)
        let inks = [ink, jacketMix(ink, rule, 0.5), rule, jacketMix(rule, light, 0.5), light]
        fill(CGRect(x: 0, y: 0, width: w, height: 6 * u), ink)
        fill(CGRect(x: 0, y: 10 * u, width: w, height: thin), ink)
        fill(CGRect(x: 0, y: h - thin, width: w, height: thin), ink)
        var box = CGRect(x: 0, y: 26 * u, width: w, height: h - 44 * u)
        if !wide {
            jacketPhoto(CGRect(x: 0, y: box.maxY - 0.26 * h, width: w, height: 0.26 * h), inks: inks)
            box.size.height -= 0.26 * h + 16 * u
        } else if !verticalScript {
            jacketPhoto(CGRect(x: 0.7 * w, y: box.minY, width: 0.3 * w, height: box.height), inks: inks)
            box.size.width -= 0.3 * w + 20 * u
        }
        let frames: [CGRect]
        if verticalScript {
            let columns = jacketColumns(in: box, news: true)
            frames = columns.frames
            for x in columns.rules {
                fill(CGRect(x: x - thin / 2, y: box.minY, width: thin, height: box.height), rule)
            }
            let left = (frames.map(\.minX).min() ?? 0) - 24 * u
            if wide && left > w * 0.16 {
                jacketPhoto(CGRect(x: 0, y: box.minY, width: left, height: box.height), inks: inks)
            }
        } else {
            box = box.insetBy(dx: short * 0.02, dy: short * 0.015)
            let groups = rows(in: box, gap: 0.24, space: 0.24, fill: true)
            frames = jacketRows(groups, in: box, gap: 0.24, space: 0.24, cap: h, spread: 1)
            for j in groups.indices.dropFirst() {
                let upper = groups[j - 1].map { frames[$0].maxY }.max() ?? 0
                let lower = groups[j].map { frames[$0].minY }.min() ?? 0
                fill(CGRect(x: box.minX, y: (upper + lower - thin) / 2, width: box.width, height: thin), rule)
            }
        }
        for i in words.indices { jacketHighlight(i, in: frames[i], vertical: verticalScript) }
    }

    func sleeve() {
        let wide = w > h * 1.2
        let left = lineIndex.isMultiple(of: 2)
        let gutter = short * 0.07
        let cover: CGRect, box: CGRect
        if wide {
            cover = CGRect(x: left ? 0 : w * 0.6, y: 0, width: w * 0.4, height: h)
            box = CGRect(x: left ? cover.maxX + gutter : 0, y: 0,
                         width: w * 0.6 - gutter, height: h).insetBy(dx: 0, dy: short * 0.04)
        } else {
            cover = CGRect(x: 0, y: 0, width: w, height: h * 0.4)
            box = CGRect(x: 0, y: cover.maxY + gutter, width: w, height: h * 0.6 - gutter - short * 0.02)
        }
        sleeve(cover: cover, box: box)
    }

    func sleeve(cover: CGRect, box: CGRect) {
        let shadow = jacketSwatch(ground).isPale ? dark : jacketMix(ground, .black, 0.35)
        let accent = sig.isEqual(dark) ? onSig : sig
        // A stacked print reaches both edges. With side-by-side pages the
        // inside edge must stop at the gutter, including on a bent Duo.
        let x = cover.minX == 0 ? artBounds.minX : cover.minX
        let end = cover.maxX >= w ? artBounds.maxX : cover.maxX
        let printArea = CGRect(x: x, y: cover.minY, width: end - x, height: cover.height)
        jacketPhoto(printArea, inks: [shadow, jacketMix(shadow, accent, 2.0 / 3), jacketMix(accent, paper, 1.0 / 3), paper])
        let space: CGFloat = verticalScript ? 0.13 : 0.24
        let groups = rows(in: box, gap: 0.16, space: space)
        let frames = jacketRows(groups, in: box, gap: 0.16, space: space, cap: short * 0.30 * amp, indent: 0.42)
        let row = active.flatMap { i in groups.firstIndex { $0.contains(i) } }
        let entering = row.map { groups[$0].first == active } ?? false
        let step = entering ? phase(0.18) : 1
        let bright = jacketSwatch(now).readable(on: jacketSwatch(ground)).uiColor
        for (j, group) in groups.enumerated() {
            let move: CGFloat = j == row ? step : (j + 1 == row ? 1 - step : 0)
            for (k, i) in group.enumerated() {
                let em = frames[i].width * 100 / max(1, words[i].width)
                var f = frames[i].offsetBy(dx: move * 0.42 * em, dy: 0)
                if active == i {
                    let last = k + 1 == group.count
                    let room = last ? f.width * 0.12 : frames[group[k + 1]].minX - frames[i].maxX
                    let grow = min(last ? 0.12 : 0.06, max(0, room / max(1, f.width))) * phase(0.14)
                    f.origin.y = max(box.minY - short * 0.04, f.minY - f.height * 0.8 * grow)
                    f.size = CGSize(width: f.width * (1 + grow), height: f.height * (1 + grow))
                    f.origin.y = min(f.minY, h - f.height)
                }
                draw(i, in: f, color: active == i ? bright : (whole ? ink : quiet))
            }
        }
    }

    func window() {
        let box = bounds.insetBy(dx: w * 0.018, dy: h * 0.018)
        let space: CGFloat = verticalScript ? 0.10 : 0.27
        let groups = rows(in: box, gap: 0.08, space: space, fill: true)
        var frames = jacketRows(groups, in: box, gap: 0.08, space: space,
                                cap: h * 0.72 * amp, spread: 0.5, alternate: true)
        var upright = false
        if verticalScript {
            let columns = jacketColumns(in: box, news: false)
            let area = words.indices.reduce(CGFloat.zero) { sum, i in
                let em = frames[i].width * 100 / max(1, words[i].width)
                return sum + em * frames[i].width
            }
            if columns.score * 0.98 > area {
                upright = true
                frames = columns.frames
            }
        }
        for i in words.indices where i != active {
            draw(i, in: frames[i], color: color(i), vertical: upright)
        }
        guard let i = active else { return }
        let f = frames[i]
        var grow = 0.0175 * phase(0.2)
        for j in words.indices where j != i {
            let other = frames[j]
            let x = max(other.minX - f.maxX, f.minX - other.maxX) / max(1, f.width)
            let y = max(other.minY - f.maxY, f.minY - other.maxY) / max(1, f.height)
            grow = min(grow, max(0, x, y))
        }
        let rect = f.insetBy(dx: -f.width * grow, dy: -f.height * grow)
        draw(i, in: rect, color: ink, vertical: upright)
        guard !highContrast else { return }
        let lightGround = ink.isEqual(dark)
        let secondary = legible(lightGround ? deep : mid, on: ground, minimum: 3)
        let accent = legible(hot, on: ground, minimum: 3)
        let inks = lightGround ? [dark, secondary, accent] : [secondary, accent, paper]
        var base = rect
        if words[i].reading != nil {
            if upright { base.size.width *= 0.74 }
            else {
                base.size.height *= 0.74
                base.origin.y = rect.maxY - base.height
            }
        }
        mask(i, in: rect, vertical: upright) { jacketPhoto(base, inks: inks, letters: true) }
    }
}
