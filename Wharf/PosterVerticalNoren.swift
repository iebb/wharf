import UIKit

extension PosterVertical {
    /// Every cloth on a rail gets the same width, even if only one carries
    /// a reading. Reserve both clear edges *inside* the eight-percent gap.
    @MainActor private struct Rail {
        let measure: Measure
        let pitch, width, height, spaces, count: CGFloat

        init(_ measure: Measure) {
            self.measure = measure
            count = CGFloat(measure.groups.count)
            spaces = measure.groups.reduce(measure.line.text.trailing) { $0 + $1.gap }
            pitch = max(1.62, (1.32 + measure.rail) / 0.92)
            width = pitch * count + spaces
            height = measure.tallest + 1.5
        }

        func expanded(in room: CGFloat, size: CGFloat, limit: CGFloat) -> CGFloat {
            min(room, (count * max(pitch, limit) + spaces) * size)
        }

        func hang(size: CGFloat, top: CGFloat, right: CGFloat, width: CGFloat) -> [Column] {
            let step = (width - spaces * size) / count
            var x = right
            let longest = measure.tallest
            return measure.groups.map { group in
                x -= step + size * group.gap
                let left = x + (step - size * (1 + group.rail)) / 2
                let word = measure.place(group, x: left, y: top + size * 0.55, size: size)
                let depth = max(group.height, longest * (0.72 + 0.28 * PosterVertical.seed(group.word.index)))
                let cloth = CGRect(x: x + step * 0.04, y: top, width: step * 0.92, height: size * (0.97 + depth))
                return Column(box: measure.line.box, frame: word.frame, next: measure.line.next,
                              words: [word], cloth: cloth)
            }
        }
    }

    static func seed(_ index: Int) -> CGFloat {
        let n = sin(Double(index) * 127.1 + 311.7) * 43758.5453
        return CGFloat(n - floor(n))
    }

    static func clothFit(_ a: Measure, _ b: Measure?, book: Bool, cap: CGFloat, ratio: CGFloat) -> Fit? {
        let first = Rail(a)
        let box = a.line.box
        let available = box.height - 4
        var beside = min(cap, box.width / first.width, available / first.height)
        var below: CGFloat = 0
        if let b {
            let second = Rail(b)
            let w = second.width * ratio, h = second.height * ratio
            if book {
                beside = min(beside, b.line.box.width / w, (b.line.box.height - 4) / h)
            } else {
                below = min(beside, box.width / w, available / (first.height + h))
                beside = min(beside, box.width / (first.width + w + 0.4), available / h)
            }
        }
        let size = max(beside, below)
        return Fit(a: a, b: b, size: size, ratio: ratio, plans: [], stacked: below > beside,
                   score: size * (ratio < 0.75 ? 0.95 : 1))
    }

    static func hang(_ fit: Fit, book: Bool) -> [Column] {
        let first = Rail(fit.a)
        let second = fit.b.map { Rail($0) }
        let box = fit.a.line.box
        let s = fit.size, t = s * fit.ratio
        let rod = box.minY + 4
        if !book, !fit.stacked, let second {
            let available = box.width - 0.3 * s
            let share = available * first.width / (first.width + second.width * fit.ratio)
            let w = first.expanded(in: share, size: s, limit: 2.4)
            let v = second.expanded(in: available - share, size: t, limit: 2.4)
            let right = box.midX + (w + v + 0.3 * s) / 2
            let free = box.height - max(first.height * s, second.height * t)
            let top = max(rod, box.minY + free * 0.3 - 10)
            return first.hang(size: s, top: top, right: right, width: w) +
                second.hang(size: t, top: top, right: right - w - 0.3 * s, width: v)
        }
        let w = first.expanded(in: box.width, size: s, limit: 2.6)
        var result = first.hang(size: s, top: rod, right: box.midX + w / 2, width: w)
        if let second {
            let other = second.measure.line.box
            let w = second.expanded(in: other.width, size: t, limit: 2.6)
            let share = first.height / (first.height + fit.ratio * second.height)
            let top = book ? other.minY + 4 : rod + (box.height - 4) * share
            result += second.hang(size: t, top: top, right: other.midX + w / 2, width: w)
        }
        return result
    }

    func drawCloths(_ cg: CGContext, bounds: CGRect, drawing: PosterPairDrawing, time: Double) {
        let inks = drawing.inks
        let colors: [Ink]
        switch inks.groundRole {
        case .hot, .paper: colors = [inks.deep, inks.mid]
        case .night: colors = [inks.mid, inks.deep]
        default: colors = [inks.dark, inks.groundRole == .deep ? inks.mid : inks.deep]
        }
        let now = colors.map { drawing.tone(on: $0, signal: inks.sig, next: false) }
        let washed = now.map { drawing.tone(on: $0.ground.mixed(with: inks.sig, amount: 0.3), next: false) }
        let next = colors.map { drawing.tone(on: $0.mixed(with: inks.ground, amount: 0.5), next: true) }
        var rods = [(CGRect, Ink)]()

        // All moving hems are behind *every* still cloth. The next cloth's
        // reading can therefore never end up on a swinging neighbour.
        if !drawing.reduced && !drawing.quiet && firstTimed {
            cg.saveGState()
            if book { cg.clip(to: firstBox) }
            let flash = inks.groundRole == .hot ? inks.paper : inks.sig
            cg.setFillColor(flash.uiColor.cgColor)
            var previous: Double?
            for column in columns where !column.next {
                guard let cloth = column.cloth, let start = column.words.first?.group.start else { continue }
                let age = time - start
                defer { previous = start }
                guard (0...1.05).contains(age) else { continue }
                let fast = previous.map { start <= ($0 + 0.27).nextUp } ?? false
                let swing = sin(age * 9.5) * exp(-3.4 * age) * (fast ? 0.372 : 0.62)
                let down = 0.26 * exp(-2.6 * age) * min(1, age / 0.06) * min(1, (1.1 - age) / 0.3)
                clothPath(cg, cloth, drop: (0.12 + CGFloat(down)) * column.size, swing: CGFloat(swing) * column.size)
            }
            cg.restoreGState()
        }
        for (i, column) in columns.enumerated() where !column.next || drawing.exit == nil {
            guard let cloth = column.cloth, let word = column.words.first else { continue }
            let rail = book ? column.box : bounds
            let thickness = max(4, column.size * 0.08)
            let rod = CGRect(x: rail.minX, y: cloth.minY - thickness / 2, width: rail.width, height: thickness)
            if rods.last?.0.midY != rod.midY || rods.last?.0.minX != rod.minX {
                let ink = column.next ? inks.ink.mixed(with: inks.ground, amount: 0.45) : inks.ink
                rods.append((rod, ink))
            }
            let opacity = column.next ? drawing.reveal?.opacity(word.group.index, at: time) ?? 1 : 1
            guard opacity > 0 else { continue }
            if opacity < 1 {
                cg.saveGState()
                cg.setAlpha(opacity)
                cg.beginTransparencyLayer(in: cloth.insetBy(dx: -1, dy: -10), auxiliaryInfo: nil)
            }
            let beat = column.next || drawing.quiet ? nil : word.live(at: time)
            let done = (word.group.end ?? .infinity) <= time
            let index = (i + drawing.layout.phase) & 1
            let tone = column.next ? next[index] : done ? washed[index] : now[index]
            let growth = drawing.reduced ? 1 : PosterPairDrawing.out(CGFloat((time - (word.group.start ?? time) + 0.03) / 0.15))
            cg.setFillColor((beat == nil ? tone.ground : tone.live).uiColor.cgColor)
            clothPath(cg, cloth, drop: beat == nil ? 0 : column.size * 0.16 * growth, swing: 0)
            typeset(cg, word: word, tone: tone, next: column.next, time: time, live: beat,
                    full: !column.next && !firstTimed && !drawing.quiet, reversed: beat != nil)
            if opacity < 1 {
                cg.endTransparencyLayer()
                cg.restoreGState()
            }
        }
        for (rect, ink) in rods {
            cg.setFillColor(ink.uiColor.cgColor)
            cg.fill(rect)
        }
    }

    private func clothPath(_ cg: CGContext, _ rect: CGRect, drop: CGFloat, swing: CGFloat) {
        let y = rect.minY, bottom = rect.maxY + drop
        let left = rect.minX, right = rect.maxX
        let h = min(9, rect.width * 0.06)
        let middle = (y + bottom) / 2, foot = y + 0.8 * (bottom - y)
        cg.beginPath()
        cg.move(to: CGPoint(x: left, y: y))
        cg.addLine(to: CGPoint(x: right, y: y))
        cg.addCurve(to: CGPoint(x: right + swing, y: bottom), control1: CGPoint(x: right, y: middle),
                    control2: CGPoint(x: right + swing / 2, y: foot))
        cg.addQuadCurve(to: CGPoint(x: rect.midX + swing, y: bottom),
                        control: CGPoint(x: right - rect.width / 4 + swing, y: bottom + h))
        cg.addQuadCurve(to: CGPoint(x: left + swing, y: bottom),
                        control: CGPoint(x: left + rect.width / 4 + swing, y: bottom - h))
        cg.addCurve(to: CGPoint(x: left, y: y), control1: CGPoint(x: left + swing / 2, y: foot),
                    control2: CGPoint(x: left, y: middle))
        cg.closePath()
        cg.fillPath()
    }
}
