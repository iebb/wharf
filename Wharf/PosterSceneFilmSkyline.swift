import UIKit

@MainActor extension PosterPairDrawing {
    private struct FilmTower {
        let row: Row
        let word: Word
        let material: Tone
        let roof: CGRect
    }

    private struct FilmBlock {
        let frame: CGRect
        let ceiling: CGFloat
        let ink: Ink
    }

    func filmSkyline(_ cg: CGContext, rows: [Row], time: Double) {
        guard let first = rows.first else { return }
        let walls: [Ink] = switch inks.groundRole {
        case .night: [inks.mid, inks.deep]
        case .deep: [inks.mid, inks.dark]
        case .mid: [inks.deep, inks.dark]
        default: [inks.deep, inks.mid]
        }
        let normal = walls.map { tone(on: $0, signal: inks.sig, next: false) }
        let played = normal.map { tone(on: $0.washed, next: false) }
        let preview = walls.map { tone(on: $0.mixed(with: inks.ground, amount: 0.5), next: true) }
        let heights: [CGFloat] = [0.12, 0.5, 0.28, 0.68]
        var towers = [FilmTower](), spare = [FilmBlock]()
        var n = layout.rows.prefix { $0.index < first.index }.reduce(0) { $0 + $1.words.count }
        var ceiling = first.zone.minY
        for (i, row) in rows.enumerated() where !row.next || exit == nil {
            let s = row.size, zone = row.zone
            let floor = i + 1 < rows.count ? (row.bottom + rows[i + 1].top) / 2 : zone.maxY
            let sky = max(ceiling, row.top - s * 0.14)
            let room = max(0, sky - ceiling - s * 0.08)
            var left = zone.minX
            for (j, word) in row.words.enumerated() {
                let q = word.frame
                let right: CGFloat
                if j + 1 < row.words.count {
                    right = (q.maxX + row.words[j + 1].frame.minX) / 2
                } else {
                    right = zone.maxX - q.maxX > s * 2.2 ? q.maxX + row.pad : zone.maxX
                }
                let live = lit(word, row: row, time: time)
                let done = sung(word, row: row, time: time)
                let wall = n % walls.count
                let material = row.next ? preview[wall] : (done ? played[wall] : normal[wall])
                let age = time - (word.group.start ?? time)
                let growth = live ? (reduced ? 1 : Self.out(CGFloat((age + 0.03) / 0.15))) : 0
                let rise = heights[n % heights.count]
                let top = sky - room * (rise + growth * (1 - rise))
                let tower = CGRect(x: left, y: top, width: right - left + 0.5, height: floor - top)
                cg.setFillColor((live ? material.live : material.ground).uiColor.cgColor)
                cg.fill(tower)
                let roof = CGRect(x: left, y: top, width: min(tower.width, q.width + row.pad * 2),
                                  height: max(0, q.minY - top))
                towers.append(FilmTower(row: row, word: word, material: material, roof: roof))
                left = right
                n += 1
            }
            if zone.maxX - left > 4 {
                let gap = zone.maxX - left
                let distant = walls[n % walls.count].mixed(with: inks.ground, amount: row.next ? 0.78 : 0.5)
                if !row.next { spare.removeAll(keepingCapacity: true) }
                for k in 0...1 {
                    let y = sky + s * (k == 0 ? 0.5 : 0.12)
                    let frame = CGRect(x: left + gap * (k == 0 ? 0.16 : 0.56), y: y,
                                       width: gap * (k == 0 ? 0.3 : 0.26), height: max(0, floor - y))
                    cg.setFillColor(distant.uiColor.cgColor)
                    cg.fill(frame)
                    if !row.next { spare.append(FilmBlock(frame: frame, ceiling: ceiling + s * 0.1, ink: distant)) }
                }
            }
            ceiling = floor
        }
        if layout.firstTimed && !first.next {
            cg.saveGState()
            filmOutsideText(cg, rows: rows)
            filmWindows(cg, towers: towers, spare: spare, unit: first.size * 0.13, time: time)
            cg.restoreGState()
        }
        for tower in towers {
            paint(cg, row: tower.row, word: tower.word, tone: tower.material, time: time)
        }
    }

    /// Each new floor gets a stable pattern. Seeking backwards removes floors
    /// without reshuffling the lights in the ones that remain.
    private func filmWindows(_ cg: CGContext, towers: [FilmTower], spare: [FilmBlock], unit: CGFloat, time: Double) {
        guard unit > 0 else { return }
        let light = inks.groundRole == .hot ? inks.paper : inks.sig
        func windows(_ x: CGFloat, _ y: CGFloat, width: CGFloat, seed: Int, lit: Double) {
            let pitch = unit * 1.8
            let count = max(1, Int((width - unit) / pitch))
            let start = x + (width - CGFloat(count - 1) * pitch - unit) / 2
            cg.setFillColor(light.uiColor.cgColor)
            for i in 0..<count {
                let id = Double(i * 7 + seed * 13) + Double(layout.phase)
                let sample = sin(id * 127.1 + 311.7) * 43758.5453
                if sample - floor(sample) < lit {
                    cg.fill(CGRect(x: start + CGFloat(i) * pitch, y: y, width: unit, height: unit))
                }
            }
        }
        if spare.isEmpty {
            // On a full row the lights go in the space above each sung word.
            for tower in towers where !tower.row.next {
                guard let start = tower.word.group.start, time >= start else { continue }
                let room = tower.roof
                guard room.height > 1.7 * unit else { continue }
                let amount = reduced ? 0.8 : 0.8 * min(1, (time - start) / 0.2)
                windows(room.minX, room.midY - unit / 2, width: room.width,
                        seed: tower.word.group.index, lit: amount)
            }
        } else {
            let steps = filmSteps(time: time, duration: 0.26), height = unit * 2
            for (index, block) in spare.enumerated() {
                let q = block.frame
                let available = max(0, floor((q.minY - block.ceiling) / height))
                let levels = min(available, steps * 0.5 + (index == 0 && steps > 0 ? 0.5 : 0))
                guard levels * height > 0.5 else { continue }
                cg.setFillColor(block.ink.uiColor.cgColor)
                cg.fill(CGRect(x: q.minX, y: q.minY - levels * height, width: q.width, height: levels * height + 1))
                for k in 0..<Int(levels + 0.02) {
                    let y = q.minY - CGFloat(k + 1) * height + unit / 2
                    windows(q.minX, y, width: q.width, seed: k + index * 5, lit: 0.72)
                }
            }
        }
    }
}
