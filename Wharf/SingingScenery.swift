import UIKit

/// One continuous print, including the space between facing pages. The caller
/// owns all lettering, marks and timing. Never keep a previous word or position.
@MainActor enum SingingScenery {
    static func draw(in cg: CGContext, bounds: CGRect, lines: [CGRect], live: [CGRect],
                     inks: LyricMVInks, next: Bool, panes: LyricMVPanes?, picture: UIImage?, pulse: CGFloat) {
        guard bounds.width > 1, bounds.height > 1, !bounds.isInfinite else { return }
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.clip(to: bounds)
        cg.translateBy(x: bounds.minX, y: bounds.minY)
        cg.setBlendMode(.normal)
        cg.setAlpha(1)
        func local(_ box: CGRect) -> CGRect { box.offsetBy(dx: -bounds.minX, dy: -bounds.minY) }
        let live = next ? [] : live.filter { !$0.isEmpty }.map(local)
        let art = SingingPrint(cg, bounds.size, inks, lines.filter { !$0.isEmpty }.map(local), live,
                               next, panes, live.isEmpty ? 0 : min(1, max(0, pulse)))
        art.printRow(inks.theme, picture: inks.highContrast ? nil : picture)
    }
}

@MainActor private struct SingingPrint {
    let cg: CGContext
    let w, h, s: CGFloat
    let next: Bool
    let pulse: CGFloat
    let reserve, live: [CGRect]
    let fold: CGRect?
    let ground, ink, sig, hot, dark, deep, mid, paper, tint, tone: CGColor

    init(_ context: CGContext, _ size: CGSize, _ inks: LyricMVInks, _ lines: [CGRect],
         _ live: [CGRect], _ next: Bool, _ panes: LyricMVPanes?, _ pulse: CGFloat) {
        cg = context
        w = size.width
        h = size.height
        let short = min(size.width, size.height)
        s = short
        self.next = next
        self.live = live
        self.pulse = pulse
        fold = panes.map { p in
            let bleed = (size.width - p.width) / 2
            return CGRect(x: bleed + p.left, y: 0, width: p.gutter, height: size.height)
        }
        // Input is tight ink, not a font line box. Allow for x-height-only
        // Latin as well as readings taller than a full em. Round outwards.
        reserve = lines.map { r in
            let em = max(r.height, min(short * 0.72, max(short * 0.38, r.height * 2)))
            return r.insetBy(dx: -0.10 * em, dy: -0.16 * em).integral
        }
        ground = inks.ground.uiColor.cgColor
        ink = inks.ink.uiColor.cgColor
        sig = inks.sig.uiColor.cgColor
        hot = inks.hot.uiColor.cgColor
        dark = inks.dark.uiColor.cgColor
        deep = inks.deep.uiColor.cgColor
        mid = inks.mid.uiColor.cgColor
        paper = inks.paper.uiColor.cgColor
        tint = inks.t1.uiColor.cgColor
        tone = inks.t2.uiColor.cgColor
    }

    func printRow(_ theme: Int, picture: UIImage?) {
        switch theme {
        case 2: trail()
        case 3: mosaic()
        case 4: tape()
        case 5: manuscript()
        case 6: stairs()
        case 7: hill()
        case 8: spotlight()
        case 9: skyline()
        case 10: paperCuts()
        case 11: noren()
        case 12: pixel(picture)
        case 13: frontPage(picture)
        case 14: tide()
        case 15: weight()
        case 16: beads()
        case 17: piano()
        case 18: road()
        case 19: sleeve(picture)
        case 20: blinds()
        case 21: window()
        case 22: matchbox()
        case 23: route()
        case 24: panels()
        default: horizon()
        }
        // Do this *after* overprinting, independently for every wrap. In
        // particular, overlapping reservations are a union, not an even-odd clip.
        cg.setFillColor(ground)
        for rect in reserve { cg.fill(rect) }
    }

    // The print responds locally to the supplied attack, never a simulated
    // playhead. There is no travelling marker, even between adjacent words.
    func attack(_ x: CGFloat) -> CGFloat {
        guard pulse > 0, fold?.contains(CGPoint(x: x, y: h / 2)) != true else { return 0 }
        return live.reduce(CGFloat.zero) { value, r in
            let reach = r.width / 2 + 0.65 * s
            let k = max(0, 1 - abs(r.midX - x) / reach)
            return max(value, pulse * k * k * (3 - 2 * k))
        }
    }

    // Give the big motif the roomier end of the sheet. Stagger a balanced pair.
    var right: Bool {
        let l = reserve.map(\.minX).min() ?? 0
        let r = w - (reserve.map(\.maxX).max() ?? w)
        return abs(l - r) < s * 0.12 ? next : r > l
    }

    func scoped(_ draw: () -> Void) {
        cg.saveGState()
        draw()
        cg.restoreGState()
    }

    func rect(_ color: CGColor, _ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ radius: CGFloat = 0) {
        guard width > 0, height > 0 else { return }
        let box = CGRect(x: x, y: y, width: width, height: height)
        cg.setFillColor(color)
        if radius > 0 {
            let r = min(radius, width / 2, height / 2)
            cg.addPath(CGPath(roundedRect: box, cornerWidth: r, cornerHeight: r, transform: nil))
            cg.fillPath()
        } else { cg.fill(box) }
    }

    func disc(_ color: CGColor, _ x: CGFloat, _ y: CGFloat, _ radius: CGFloat, _ vertical: CGFloat? = nil) {
        let ry = vertical ?? radius
        cg.setFillColor(color)
        cg.fillEllipse(in: CGRect(x: x - radius, y: y - ry, width: 2 * radius, height: 2 * ry))
    }

    func paint(_ color: CGColor, _ path: CGPath, _ width: CGFloat = 0) {
        cg.addPath(path)
        if width > 0 {
            cg.setLineWidth(width)
            cg.setStrokeColor(color)
            cg.strokePath()
        } else {
            cg.setFillColor(color)
            cg.fillPath()
        }
    }

    func shape(_ color: CGColor, _ points: [(CGFloat, CGFloat)], _ width: CGFloat = 0) {
        let path = CGMutablePath()
        path.addLines(between: points.map { CGPoint(x: $0.0, y: $0.1) })
        paint(color, path, width)
    }

    // Extend the ends of the knockout without closing the fold or changing the
    // line's top/bottom. The edges are pieces of the design, never type masks.
    func ends(_ length: CGFloat, torn: Bool = false) {
        for r in reserve {
            for side: CGFloat in [-1, 1] {
                let x = side < 0 ? r.minX : r.maxX
                var run = min(length, r.height * 0.6)
                if let fold {
                    if side > 0, r.midX < fold.midX { run = min(run, fold.minX - x) }
                    if side < 0, r.midX > fold.midX { run = min(run, x - fold.maxX) }
                }
                guard run > 0 else { continue }
                if torn {
                    var edge = [(x - side, r.minY)]
                    for i in 0...8 {
                        let tooth = (i.isMultiple(of: 2) ? 0.25 : 0.6) + CGFloat(i) * 0.05
                        edge.append((x + side * run * tooth, r.minY + r.height * CGFloat(i) / 8))
                    }
                    edge.append((x - side, r.maxY))
                    shape(ground, edge)
                } else {
                    disc(ground, x, r.midY, run, r.height / 2)
                }
            }
        }
    }

    // MARK: - Sky, velocity and printed stock

    func horizon() {
        let x = right ? w - 0.36 * s : 0.36 * s
        let level = 0.64 * h
        let radius = 0.39 * s
        let sun = hot == ground ? ink : hot
        scoped {
            cg.clip(to: CGRect(x: 0, y: 0, width: w, height: level))
            disc(sun, x, level - 0.15 * s, radius)
            rect(ground, 0, level - 0.085 * s, w, 0.016 * s)
            rect(tone, 0, level - 0.032 * s, w, 0.015 * s)
        }
        rect(tone, 0, level, w, h - level)
        for i in 0..<5 {
            let f = CGFloat(i) / 5
            let y = level + (f + 0.075) * (h - level)
            let half = (0.36 - f * 0.23 + 0.04 * attack(x)) * s
            rect(tint, 0, y, w, 0.025 * s)
            rect(i == 1 ? ink : sun, x - half, y, half * 2, 0.045 * s * (1 - f))
        }
        for i in 0..<4 {
            let a = CGFloat(i) * w * 0.29 - 0.06 * s
            let y = (i.isMultiple(of: 2) ? 0.22 : 0.11) * h
            rect(tone, a, y, 0.48 * s, 0.027 * s, s)
            rect(tone, a + 0.14 * s, y - 0.035 * s, 0.18 * s, 0.06 * s, s)
        }
    }

    func trail() {
        cg.setLineCap(.round)
        for lower in [false, true] {
            scoped {
                if lower { cg.translateBy(x: w, y: h); cg.scaleBy(x: -1, y: -1) }
                let reach = w * (lower == next ? 0.82 : 0.68)
                for (i, c) in [sig, mid, ink].enumerated() {
                    let dx = CGFloat(i) * 0.29 * s
                    let y = 0.09 * s + CGFloat(i) * 0.115 * s
                    let x = reach - dx
                    let t = y + (0.29 - 0.09 * attack(lower ? w - x : x)) * s
                    let track = CGMutablePath()
                    track.move(to: CGPoint(x: -s, y: y))
                    track.addLine(to: CGPoint(x: x - 0.83 * s, y: y))
                    track.addCurve(to: CGPoint(x: x, y: t), control1: CGPoint(x: x - 0.44 * s, y: y),
                                   control2: CGPoint(x: x - 0.42 * s, y: t))
                    paint(c, track, (0.10 - CGFloat(i) * 0.02) * s)
                    disc(c, x + 0.17 * s, t, 0.055 * s)
                    disc(c, x + 0.31 * s, t, 0.03 * s)
                }
            }
        }
        ends(0.18 * s)
    }

    func mosaic() {
        let rows = w > 3 * h ? 2 : 3
        let tile = h / CGFloat(rows)
        let cols = Int(ceil(w / tile))
        let tones = [dark, hot, paper, mid, deep, hot]
        for j in 0..<rows {
            for i in 0..<cols {
                let k = (i + 3 * j + (next ? 2 : 0)) % tones.count
                let x = CGFloat(i) * tile, y = CGFloat(j) * tile
                let c = tones[(k + 1) % tones.count]
                rect(tones[k], x, y, tile + 0.5, tile + 0.5)
                scoped {
                    cg.clip(to: CGRect(x: x, y: y, width: tile, height: tile))
                    switch k {
                    case 0, 3:
                        disc(c, x + tile / 2, y + tile / 2, tile * (0.39 + 0.09 * attack(x + tile / 2)))
                    case 1, 4:
                        shape(c, [(x, y), (x + tile, y + tile), (x, y + tile)])
                    default:
                        let cx = k == 2 ? x : x + tile
                        disc(c, cx, y + tile, tile)
                        disc(tones[k], cx, y + tile, tile * 0.53)
                    }
                }
            }
        }
    }

    func tape() {
        rect(mid, 0, 0, w, h)
        for (j, c) in [dark, paper, hot].enumerated() {
            let rise = (j.isMultiple(of: 2) == next ? 1 : -1) * h * (j == 1 ? 0.54 : 0.28)
            let top = (0.28 * CGFloat(j) - 0.05) * h - rise / 2
            let depth = 0.47 * h
            shape(c, [(0, top), (w, top + rise), (w, top + rise + depth), (0, top + depth)])
            let pitch = 0.09 * s
            for i in 0...Int(w / pitch) {
                let x = CGFloat(i) * pitch
                let y = top + rise * x / w + 0.04 * s
                rect(j == 0 ? paper : dark, x, y, 0.05 * s, (0.012 + attack(x) * 0.017) * s)
            }
        }
        ends(0.095 * s, torn: true)
    }

    func manuscript() {
        let ruling = sig == ink ? mid : sig
        let hair = max(0.65, s * 0.005)
        let pitch = h / 5
        for i in 0..<5 {
            let y = CGFloat(i) * pitch
            rect(ruling, 0, y + 0.06 * pitch, w, hair)
            rect(ruling, 0, y + 0.88 * pitch, w, hair)
            for j in 0...Int(w / pitch) {
                rect(ruling, CGFloat(j) * pitch, y + 0.06 * pitch, hair, 0.82 * pitch)
            }
        }
        // A plum blossom cut into a square seal, not a character or a label.
        for bottom in [false, true] {
            scoped {
                let x = bottom == right ? w - 0.14 * s : 0.14 * s
                let side = (0.25 + 0.025 * attack(x)) * s
                cg.translateBy(x: x, y: bottom ? h - 0.13 * s : 0.13 * s)
                cg.rotate(by: bottom ? 0.11 : -0.09)
                rect(ruling, -side / 2, -side / 2, side, side, side * 0.08)
                for _ in 0..<5 {
                    disc(ground, 0, -side * 0.22, side * 0.124, side * 0.18)
                    cg.rotate(by: .pi * 2 / 5)
                }
            }
        }
    }

    func stairs() {
        let count = max(8, Int(w / (0.24 * s)))
        let step = w / CGFloat(count)
        let rise = h * 0.073
        for bottom in [false, true] {
            scoped {
                if bottom { cg.translateBy(x: w, y: h); cg.scaleBy(x: -1, y: -1) }
                for i in 0..<count {
                    let x = CGFloat(i) * step
                    let rank = (i + (next ? 3 : 0)) % 6
                    let lift = attack(bottom ? w - x - step / 2 : x + step / 2)
                    let y = (CGFloat(rank + 1) + 0.6 * lift) * rise
                    rect(bottom ? mid : tone, x, 0, step + 0.25, y)
                    rect(bottom ? ink : sig, x, y - rise, step + 0.25, rise)
                    shape(bottom ? sig : deep, [(x, y), (x + step, y),
                                               (x + 0.74 * step, y + 0.58 * rise), (x - 0.26 * step, y + 0.58 * rise)])
                }
            }
        }
    }

    func hill() {
        // Three off-axis hills share a skyline; only the front one has the
        // concentric bands of the old arced lettering.
        let x = right ? w - 0.27 * s : 0.27 * s
        let far = right ? 0.26 * w : 0.74 * w
        disc(tone, far, h, 0.68 * w, 0.79 * h)
        disc(mid, far, h, 0.58 * w, 0.63 * h)
        disc(deep, w / 2, h, 0.43 * w, 0.31 * h)
        let radius = min(w * 0.69, s * 1.39)
        for (j, c) in [hot, dark, paper, mid, hot, deep].enumerated() {
            let f = 1 - CGFloat(j) * 0.135
            disc(c, x, h, radius * f, (0.94 + attack(x) * 0.05) * h * f)
        }
        ends(s * 0.16)
    }

    func spotlight() {
        rect(dark, 0, 0, w, h)
        for side in [false, true] {
            let x = side ? w * 0.92 : w * 0.08
            let target = w - x
            let rx = w * (side == next ? 0.27 : 0.22)
            let y = h * 0.85
            let spread = 0.036 * s
            shape(side ? mid : deep, [(x - spread, 0), (x + spread, 0), (target + rx, y), (target - rx, y)])
            let bright = side == next ? hot : paper
            disc(bright, target, y, rx, (0.105 + 0.03 * attack(target)) * h)
            disc(bright, x, 0, 0.1 * s, 0.055 * s)
        }
        ends(0.28 * s)
    }

    func skyline() {
        let moon = right ? w - 0.25 * s : 0.25 * s
        disc(sig, moon, 0.23 * h, 0.19 * s)
        let heights: [CGFloat] = [0.52, 0.29, 0.69, 0.47, 0.83, 0.35, 0.18, 0.54, 0.76, 0.36]
        let n = max(7, Int(w / (0.21 * s)))
        let pitch = w / CGFloat(n)
        for layer in 0...1 {
            for i in -1...n {
                let x = (CGFloat(i) + CGFloat(layer) / 2) * pitch
                let k = (i + 1 + layer * 5 + (next ? 3 : 0)) % heights.count
                let roof = h * (1 - heights[k] * (layer == 0 ? 1 : 0.49))
                let c = layer == 0 ? mid : dark
                rect(c, x, roof, pitch + 0.25, h - roof)
                if k == 4 || k == 8 {
                    rect(c, x + pitch * 0.22, roof - 0.05 * s, pitch * 0.56, 0.07 * s)
                    rect(c, x + pitch * 0.47, roof - 0.13 * s, pitch * 0.06, 0.14 * s)
                }
                let unit = pitch / 5
                for j in 1...max(1, Int((h - roof) / unit)) {
                    for col in 1...3 where (k + j * 2 + col) % 4 != 0 {
                        let px = x + CGFloat(col) * unit
                        rect((j + k) % 3 == 0 ? paper : hot, px, roof + CGFloat(j) * unit,
                             0.62 * unit, (0.35 + 0.4 * attack(px)) * unit)
                    }
                }
            }
        }
    }
}

// MARK: - Collage, cloth, screens and rhythm

private extension SingingPrint {
    func paperCuts() {
        let count = max(3, Int(w / (s * 0.57)))
        let pitch = w / CGFloat(count)
        let colors = [hot, deep, paper, dark, mid]
        for j in 0...1 {
            for i in -1...count {
                let x = pitch * (CGFloat(i) + (j == 0 ? 0.1 : 0.59))
                let y = j == 0 ? h * 0.08 : h * 0.94
                let k = (i + 1 + j * 2 + (next ? 1 : 0)) % colors.count
                let r = (0.26 + attack(x) * 0.034) * s
                scoped {
                    cg.translateBy(x: x, y: y)
                    cg.rotate(by: CGFloat(k) * 0.54)
                    // Asymmetrical blades cut from a folded sheet.
                    for b in 0..<7 {
                        let length = b.isMultiple(of: 2) ? r : 0.74 * r
                        shape(colors[k], [(-0.20 * r, 0), (-0.38 * r, -length * 0.82),
                                          (0.09 * r, -length), (0.37 * r, -length * 0.71), (0.16 * r, 0)])
                        cg.rotate(by: .pi * 2 / 7)
                    }
                    disc(colors[(k + 2) % colors.count], 0, 0, 0.31 * r, 0.38 * r)
                }
            }
        }
        ends(s * 0.085, torn: true)
    }

    func noren() {
        let n = max(3, Int(w / (s * 0.68)))
        let unit = w / CGFloat(n)
        let hem: [CGFloat] = [0.93, 0.85, 0.96, 0.89]
        rect(ink, 0, 0.02 * s, w, 0.035 * s)
        for i in 0..<n {
            let x = unit * CGFloat(i), cx = x + unit / 2
            let y = h * (hem[(i + (next ? 1 : 0)) % 4] + 0.035 * attack(cx))
            let cloth = i.isMultiple(of: 2) == next ? deep : mid
            let gap = 0.016 * unit
            for side: CGFloat in [0.07, 0.72] { rect(cloth, x + unit * side, 0, 0.21 * unit, 0.10 * s) }
            rect(cloth, x + gap, 0.08 * s, unit - 2 * gap, y - 0.08 * s)
            rect(hot, x + gap, y - 0.06 * s, unit - 2 * gap, 0.023 * s)
            // A split wave crest dyed into each curtain near its suspension rod.
            let r = min(unit * 0.33, s * 0.16), cy = 0.12 * s + r
            disc(paper, cx, cy, r)
            scoped {
                cg.addEllipse(in: CGRect(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r))
                cg.clip()
                for j in 0..<6 {
                    let a = (1.5 - CGFloat(j) * 0.25) * r
                    disc(j.isMultiple(of: 2) ? cloth : paper, cx, cy + r, a)
                }
            }
        }
    }

    func pixel(_ picture: UIImage?) {
        let screen = ContactScreen.of(picture)
        let unit = MVPrint.tilePitch(width: fold?.minX ?? w, height: h)
        let rows = Int(ceil(h / unit))
        let base = fold?.maxX ?? w / 2
        let columns = Int(ceil(w / unit)) + 1
        let start = base - ceil(base / unit) * unit
        let inks = [dark, deep, mid, hot, paper]
        let edge = reserve.map { $0.insetBy(dx: -2 * unit, dy: -unit) }
        let center = right ? w - s * 0.24 : s * 0.24
        cg.setShouldAntialias(false)
        for i in 0..<columns {
            let x = start + CGFloat(i) * unit
            let cx = x + unit / 2
            let slope = sin(cx / s * 5 + (next ? 0.7 : 0))
            let lift = Int((attack(cx) * 2).rounded())
            let crest = Int((0.66 + 0.21 * slope) * CGFloat(rows)) - lift
            for j in 0..<rows {
                let y = h - CGFloat(rows - j) * unit
                let tile = CGRect(x: x, y: y, width: unit, height: unit)
                if reserve.contains(where: { $0.intersects(tile) }) { continue }
                let seed = (i * 17 + j * 13 + i * j * 3) % 23
                // Scatter the last two columns, including the shoulder inside
                // the crease. Never clip a second, independently phased grid.
                if seed < 9, edge.contains(where: { $0.intersects(tile) }) { continue }
                let sun = hypot(cx - center, y - 0.27 * s) < 0.215 * s
                let index: Int
                if let screen {
                    let value = screen.sample(i % 32, j % 32)
                    index = min(4, Int(value * 5))
                } else if j >= crest {
                    index = j == crest ? 2 : (j == crest + 1 ? 1 : 0)
                } else {
                    index = sun || seed == 4 ? 4 : 3
                }
                let color = inks[index]
                if color == ground, j >= crest || seed < 6 {
                    rect(index == 0 ? deep : dark, x, y, unit, unit)
                } else { rect(color, x, y, unit, unit) }
            }
        }
    }

    func frontPage(_ picture: UIImage?) {
        let screen = ContactScreen.of(picture)
        let unit = min(w * 0.42, s * 0.78)
        let x = right ? w - unit : 0
        let pitch = unit / 32
        let top = 0.11 * s
        let height = h - 0.20 * s
        let hair = max(0.75, 0.007 * s)
        rect(ink, 0, 0, w, 0.046 * s)
        rect(ink, 0, 0.066 * s, w, hair)
        rect(ink, 0, h - 0.047 * s, w, hair)
        rect(ink, 0, h - 0.022 * s, w, 0.022 * s)
        let center = right ? x - 0.035 * s : unit + 0.035 * s
        rect(ink, center, top, hair, height)
        let margin = right ? 0 : center
        let span = right ? center : w - center
        for i in 1..<4 { rect(ink, margin + CGFloat(i) * span / 4, top, hair, height) }
        let drop = 0.35 * s
        rect(sig, right ? 0 : w - drop, top, drop, 0.079 * s)
        scoped {
            cg.clip(to: CGRect(x: x, y: top, width: unit, height: height))
            for i in 0..<32 {
                let cx = x + (CGFloat(i) + 0.5) * pitch
                for j in 0...Int(height / pitch) {
                    let cy = top + (CGFloat(j) + 0.5) * pitch
                    let ring = hypot(cx - x - unit * 0.33, cy - h * 0.68)
                    let shade = screen?.sample(i, j % 32) ?? (ring < unit * 0.48 ? 0.84 : 0.12)
                    disc(ink, cx, cy, pitch * (0.71 - 0.61 * shade + 0.055 * attack(cx)))
                }
            }
        }
    }

    func tide() {
        let period = w / CGFloat(max(2, Int(w / (0.91 * s))))
        for (j, c) in [mid, paper, hot, deep].enumerated() {
            let offset = period * (CGFloat(j) * 0.27 + (next ? 0.41 : 0))
            let base = h * (0.51 + 0.15 * CGFloat(j))
            let amplitude = h * (0.36 - 0.083 * CGFloat(j))
            for i in -2...Int(ceil(w / period)) {
                let x = CGFloat(i) * period + offset
                let y = base - amplitude * (1 + 0.19 * attack(x))
                let path = CGMutablePath()
                path.move(to: CGPoint(x: x - 0.001 * period, y: h))
                path.addLine(to: CGPoint(x: x - 0.001 * period, y: base))
                path.addCurve(to: CGPoint(x: x + period * 0.68, y: y),
                              control1: CGPoint(x: x + period * 0.28, y: base),
                              control2: CGPoint(x: x + period * 0.36, y: y - amplitude * 0.53))
                path.addCurve(to: CGPoint(x: x + period, y: base),
                              control1: CGPoint(x: x + period * 0.44, y: y),
                              control2: CGPoint(x: x + period * 0.56, y: base))
                path.addLine(to: CGPoint(x: x + period, y: h))
                paint(c, path)
                if j < 2 {
                    disc(c, x + period * 0.73, y + amplitude * 0.15, 0.032 * s)
                    disc(c, x + period * 0.79, y + amplitude * 0.32, 0.017 * s)
                }
            }
        }
        ends(0.13 * s)
    }

    func weight() {
        // Move the hairline-to-black transition into the print, not the face.
        let width = w / CGFloat(max(2, Int(w / (1.4 * s))))
        let stem = width / 10
        let slant = (next ? -0.33 : 0.33) * s
        for i in -5...Int(w / stem) + 5 {
            let x = CGFloat(i) * stem
            let k = CGFloat((i + 10) % 10) / 9
            let a = stem * (0.045 + 0.87 * k * k)
            let b = min(stem, a + stem * 0.31 * attack(x))
            let c = k > 0.8 ? sig : ink
            shape(c, [(x, 0), (x + b, 0), (x + slant + a, h), (x + slant, h)])
        }
    }

    func beads() {
        let n = max(6, Int(w / (0.235 * s)))
        let pitch = w / CGFloat(n)
        let colors = [dark, hot, mid, ink]
        for bottom in [false, true] {
            var chain = [(CGFloat, CGFloat)]()
            for i in -1...n + 1 {
                let x = CGFloat(i) * pitch
                let angle = CGFloat(i) * 0.9 + (bottom == next ? 0.0 : .pi)
                let distance = (0.16 + 0.082 * sin(angle) - 0.06 * attack(x)) * s
                chain.append((x, bottom ? h - distance : distance))
            }
            shape(ink, chain, 0.021 * s)
            for (i, p) in chain.enumerated() {
                let k = (i + (bottom == next ? 2 : 0)) % colors.count
                let r = (i.isMultiple(of: 2) ? 0.51 : 0.38) * pitch
                disc(colors[k], p.0, p.1, r)
                disc(k == 1 ? dark : paper, p.0, p.1, r * 0.41)
                disc(ground, p.0, p.1, r * 0.18)
            }
        }
        ends(0.1 * s)
    }

    func piano() {
        let octaves = max(2, Int(w / (1.13 * s)))
        let n = octaves * 7
        let pitch = w / CGFloat(n)
        let gap = min(2, pitch * 0.05)
        let notes: [CGFloat] = [0.15, 0.32, 0.09, 0.24, 0.38, 0.13, 0.22]
        rect(deep, 0, 0, w, h)
        for i in 0..<n {
            let x = CGFloat(i) * pitch
            let length = notes[(i + (next ? 3 : 0)) % 7] * h
            let shift = 0.07 * h * attack(x + pitch / 2)
            rect(i.isMultiple(of: 3) ? paper : hot, x + gap, -gap, pitch - 2 * gap, length + shift, pitch * 0.16)
            rect(paper, x, h * 0.62 + shift, pitch - gap, h * 0.33, gap)
        }
        for i in 1..<n where i % 7 != 0 && i % 7 != 3 {
            let x = CGFloat(i) * pitch - 0.33 * pitch
            rect(dark, x, h * 0.61, pitch * 0.61, h * 0.235, gap)
        }
    }
}

// MARK: - Street, sleeve and graphic plates

private extension SingingPrint {
    func road() {
        // The Duo's two roads have one unbroken shoulder. Solve each straight
        // edge at the closest corner of every line, not just at the baseline.
        let shoulder = hot == ground ? dark : tone
        let stripe = hot == ground ? paper : hot
        rect(shoulder, 0, 0, w, h)
        let pages: [(CGFloat, CGFloat)] = fold.map { [(CGFloat.zero, $0.minX), ($0.maxX, w)] } ?? [(0, w)]
        for (l, r) in pages where r > l {
            let midX = (l + r) / 2
            let width = r - l
            let rail = min(s * 0.083, width * 0.045)
            let left = l - rail * 0.22, right = r + rail * 0.22
            var a = l + width * 0.27, b = r - width * 0.27
            for box in reserve where box.midX >= l && box.midX <= r {
                let f = max(0.05, 1 - max(0, box.minY) / h)
                a = min(a, left + (box.minX - left - rail) / f)
                b = max(b, right - (right - box.maxX - rail) / f)
            }
            a = max(l + 0.5 * rail, a)
            b = min(r - 0.5 * rail, b)
            shape(ground, [(a, 0), (b, 0), (right, h), (left, h)])
            shape(stripe, [(a, 0), (a + rail / 2, 0), (left + rail, h), (left, h)])
            shape(stripe, [(b, 0), (b - rail / 2, 0), (right - rail, h), (right, h)])
            for i in 0...4 {
                let f = CGFloat(i) / 5
                let y = (f * 0.6 + f * f * 0.7 + 0.02 * attack(midX)) * h
                let d = (f + 0.2) * rail * 0.55
                let end = y + (0.062 + 0.19 * f) * h
                shape(ink, [(midX - d, y), (midX + d, y), (midX + d * 1.24, end), (midX - d * 1.24, end)])
            }
        }
    }

    func sleeve(_ picture: UIImage?) {
        rect(mid, 0, 0, w, h)
        shape(deep, [(0, h * 0.67), (w, 0), (w, h), (0, h)])
        let x = right ? w - 0.34 * s : 0.34 * s
        let r = 0.62 * s
        scoped {
            cg.translateBy(x: x, y: h / 2)
            cg.rotate(by: -0.45 + 0.18 * attack(x))
            disc(dark, 0, 0, r)
            for upper in [false, true] {
                let d = upper ? -r : r
                shape(deep, [(0, 0), (d * 0.34, d * 0.93), (d * 0.23, d * 0.97), (-d * 0.18, d * 0.98)])
            }
            cg.setLineWidth(s * 0.004)
            cg.setStrokeColor(mid)
            for i in 1...11 {
                let groove = r * (1 - CGFloat(i) * 0.054)
                cg.strokeEllipse(in: CGRect(x: -groove, y: -groove, width: groove * 2, height: groove * 2))
            }
            disc(hot, 0, 0, r * 0.34)
            disc(paper, 0, 0, r * 0.12)
            disc(dark, 0, 0, r * 0.04)
        }
        scoped {
            let side = min(s * 0.95, w * 0.52)
            cg.translateBy(x: right ? side * 0.43 : w - side * 0.43, y: h / 2)
            cg.rotate(by: right ? -0.105 : 0.105)
            rect(paper, -side * 0.53, -side * 0.53, side * 1.06, side * 1.06)
            rect(hot, -side / 2, -side / 2, side, side)
            if let screen = ContactScreen.of(picture) {
                cg.scaleBy(x: 1, y: -1)
                cg.setBlendMode(.luminosity)
                cg.setAlpha(0.86)
                cg.draw(screen.image, in: CGRect(x: -side / 2, y: -side / 2, width: side, height: side))
            } else {
                disc(dark, 0, 0, side * 0.42)
                disc(paper, -0.09 * side, -0.09 * side, side * 0.29)
                shape(mid, [(-side / 2, side / 2), (0, -side * 0.17), (side / 2, side / 2)])
            }
        }
    }

    func blinds() {
        let x = right ? w - 0.39 * s : 0.39 * s
        let r = 0.58 * s
        let pitch = h / 11
        for i in 0..<11 {
            let y = CGFloat(i) * pitch
            let depth = pitch * (0.9 - CGFloat(i) * 0.071)
            rect(tone, 0, y, w, depth)
        }
        scoped {
            cg.addEllipse(in: CGRect(x: x - r, y: h / 2 - r, width: r * 2, height: r * 2))
            cg.clip()
            rect(dark, 0, 0, w, h)
            for i in 0..<11 {
                let y = CGFloat(i) * pitch
                let depth = pitch * (0.24 + CGFloat(i) * 0.06 + 0.13 * attack(x))
                rect(i < 6 ? hot : paper, x - r, y + pitch - depth, 2 * r, depth)
            }
        }
    }

    func window() {
        let n = max(2, Int(w / (s * 0.84)))
        let pitch = w / CGFloat(n)
        let mullion = 0.045 * s
        rect(deep, 0, 0, w, h)
        let glass = CGMutablePath()
        for i in 0..<n {
            let x = CGFloat(i) * pitch + mullion / 2
            let pane = CGRect(x: x, y: mullion, width: pitch - mullion, height: h - 2 * mullion)
            let curve = min(pane.width, pane.height) * 0.42
            glass.addRoundedRect(in: pane, cornerWidth: curve, cornerHeight: curve)
        }
        scoped {
            cg.addPath(glass)
            cg.clip()
            rect(hot, 0, 0, w, h)
            let sun = right ? w - pitch / 2 : pitch / 2
            disc(paper, sun, 0.32 * h, 0.205 * s)
            for i in -1...n {
                let x = CGFloat(i) * pitch
                let top = (i.isMultiple(of: 2) ? 0.32 : 0.18) * h
                shape(mid, [(x - pitch, h), (x, top), (x + pitch, h)])
            }
            rect(dark, 0, 0.79 * h, w, 0.21 * h)
            for i in 0..<n {
                let x = (CGFloat(i) + 0.17) * pitch
                let d = (0.35 + 0.064 * attack(x)) * s
                shape(paper, [(x + d, 0), (x + d + 0.073 * s, 0), (x, h), (x - 0.073 * s, h)])
                shape(paper, [(x + d + 0.103 * s, 0), (x + 0.034 * s, h)], 0.015 * s)
            }
        }
    }

    func matchbox() {
        let u = 0.032 * s
        rect(dark, 0, 0, w, h)
        // The striker bleeds beyond both side edges. Keep the bevels on all
        // four corners even on the short landscape print.
        for j in 0...Int(w / (u * 2)) {
            let x = CGFloat(j) * u * 2
            for y in [u, h - u] {
                shape(hot, [(x - 0.72 * u, y), (x, y - 0.72 * u), (x + 0.72 * u, y), (x, y + 0.72 * u)])
            }
        }
        rect(hot, 0, 2 * u, w, h - 4 * u, 3 * u)
        rect(dark, u, 3 * u, w - 2 * u, h - 6 * u, 2.5 * u)
        rect(ground, 1.5 * u, 3.5 * u, w - 3 * u, h - 7 * u, 2 * u)
        for trailing in [false, true] {
            scoped {
                let x = trailing ? w - s * 0.21 : s * 0.21
                let burn = 1 + 0.16 * attack(x)
                cg.translateBy(x: x, y: h * 0.5)
                if trailing { cg.scaleBy(x: -1, y: 1) }
                shape(ink, [(-0.14 * s, 0.37 * s), (0, -0.04 * s)], 0.034 * s)
                let flame = CGMutablePath()
                flame.move(to: CGPoint(x: -0.033 * s, y: -0.3 * s * burn))
                flame.addCurve(to: CGPoint(x: 0.08 * s, y: -0.12 * s), control1: CGPoint(x: -0.02 * s, y: -0.22 * s),
                               control2: CGPoint(x: 0.08 * s, y: -0.22 * s))
                flame.addArc(center: CGPoint(x: 0, y: -0.12 * s), radius: 0.08 * s, startAngle: 0, endAngle: .pi, clockwise: false)
                flame.addQuadCurve(to: CGPoint(x: -0.033 * s, y: -0.3 * s * burn), control: CGPoint(x: -0.04 * s, y: -0.21 * s))
                paint(sig, flame)
                disc(ground, 0, -0.097 * s, 0.031 * s, 0.049 * s)
                disc(ink, 0, -0.032 * s, 0.036 * s)
            }
        }
    }

    func route() {
        cg.setLineJoin(.round)
        let gauge = 0.061 * s
        let spacing = w / CGFloat(max(4, Int(w / (0.67 * s))))
        for lower in [false, true] {
            scoped {
                if lower { cg.translateBy(x: w, y: h); cg.scaleBy(x: -1, y: -1) }
                let x = (lower == next ? 0.35 : 0.7) * w
                let bend = 0.15 * s
                let c = lower ? mid : sig
                let y = 0.114 * s
                shape(c, [(-s, y + bend), (x - bend, y + bend), (x, y), (w + s, y)], gauge)
                shape(ink, [(0.28 * s, 0), (0.28 * s, 0.75 * h), (0.28 * s + 0.25 * h, h)], gauge * 0.81)
                for i in 0...Int(w / spacing) {
                    let a = (CGFloat(i) + 0.48) * spacing
                    guard abs(a - x) > bend, abs(a - 0.28 * s) > gauge * 2.4 else { continue }
                    let b = a < x ? y + bend : y
                    let radius = gauge * (0.93 + 0.29 * attack(lower ? w - a : a))
                    disc(c, a, b, radius)
                    disc(ground, a, b, radius * 0.46)
                }
                disc(ink, 0.28 * s, y + bend, gauge * 1.48)
                disc(ground, 0.28 * s, y + bend, gauge)
            }
        }
        ends(0.16 * s)
    }

    func panels() {
        let n = max(3, Int(w / (0.98 * s)))
        let width = w / CGFloat(n)
        let lean = width * 0.15
        let gap = s * 0.034
        rect(dark, 0, 0, w, h)
        for i in 0..<n {
            let x = CGFloat(i) * width
            let a = i.isMultiple(of: 2) == next ? lean : -lean
            let l = i == 0 ? -lean * 2 : x + gap
            let r = i == n - 1 ? w + lean * 2 : x + width - gap
            let face = CGMutablePath()
            face.addLines(between: [CGPoint(x: l + a, y: 0), CGPoint(x: r - a, y: 0),
                                    CGPoint(x: r + a, y: h), CGPoint(x: l - a, y: h)])
            scoped {
                cg.addPath(face)
                cg.clip()
                let cx = x + width / 2
                if i.isMultiple(of: 2) == next {
                    rect(hot, l - lean, 0, r - l + lean * 2, h)
                    let radius = 0.041 * s
                    for col in 0...Int((width + 2 * lean) / (radius * 2)) {
                        let dx = x - lean + CGFloat(col) * radius * 2
                        for j in 0...Int(h / (radius * 2)) {
                            let y = CGFloat(j) * radius * 2
                            disc(mid, dx, y, radius * (1 - y / h * 0.77))
                        }
                    }
                } else {
                    rect(paper, l - lean, 0, r - l + lean * 2, h)
                    cg.translateBy(x: cx, y: h * 0.5)
                    for j in 0..<30 {
                        let tip = (j.isMultiple(of: 3) ? 0.23 : 0.34) * s - 0.06 * s * attack(cx)
                        shape(dark, [(0, tip), (0.056 * s, 1.5 * h), (-0.056 * s, 1.5 * h)])
                        cg.rotate(by: .pi / 15)
                    }
                }
            }
        }
        ends(s * 0.12, torn: true)
    }
}

/// One small local cover separation for the tile screen, halftone and jacket.
/// A missing or flat print goes through the same paths with vector artwork.
@MainActor private final class ContactScreen {
    private static var last: ContactScreen?
    private weak var source: UIImage?
    private let samples: [CGFloat]
    let image: CGImage

    static func of(_ picture: UIImage?) -> ContactScreen? {
        guard let picture else { return nil }
        if let last, last.source === picture { return last }
        last = ContactScreen(picture)
        return last
    }

    func sample(_ x: Int, _ y: Int) -> CGFloat { samples[y * 32 + x] }

    private init?(_ picture: UIImage) {
        let side = 128
        guard let bitmap = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                     bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                                     bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        bitmap.translateBy(x: 0, y: CGFloat(side))
        bitmap.scaleBy(x: 1, y: -1)
        bitmap.interpolationQuality = .high
        UIGraphicsPushContext(bitmap)
        picture.draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        UIGraphicsPopContext()
        guard let image = bitmap.makeImage() else { return nil }
        self.image = image
        source = picture
        var shades = [CGFloat]()
        for j in 0..<32 {
            for i in 0..<32 {
                var sum = 0
                for y in 0..<4 {
                    let start = (j * 4 + y) * side + i * 4
                    for x in 0..<4 { sum += Int(pixels[start + x]) }
                }
                shades.append(CGFloat(sum))
            }
        }
        let sorted = shades.sorted()
        let lo = sorted[30], hi = sorted[sorted.count - 31]
        samples = shades.map { min(1, max(0, ($0 - lo) / max(1, hi - lo))) }
    }
}
