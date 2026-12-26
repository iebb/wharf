import UIKit

extension MVPrint {
    func book(_ panes: LyricMVPanes, frame: PosterFrame, at time: Double) {
        guard !words.isEmpty, w > 1, h > 1 else { return }
        let left = CGRect(x: 0, y: 0, width: panes.left, height: h)
        let right = CGRect(x: panes.left + panes.gutter, y: 0, width: panes.right, height: h)
        scoped {
            cg.clip(to: artBounds)
            fill(artBounds, ground)
            if theme == 19 {
                let even = lineIndex.isMultiple(of: 2)
                let cover = toSides(even ? left : right)
                let box = even ? right : left
                cg.clip(to: [cover, box])
                sleeve(cover: cover, box: box.insetBy(dx: 8, dy: short * 0.04))
            } else {
                cg.clip(to: [left, right])
                let cues = frame.cue.spans
                let duration: Double
                if let first = cues.first, let last = cues.last { duration = last.end - first.start }
                else { duration = frame.cue.pop?.duration ?? Double(words.count) }
                if whole {
                    let n = max(1, words.count)
                    let mid = max(1, (n + 1) / 2)
                    @MainActor func notes(_ panel: CGRect, _ slice: ArraySlice<MVPrintWord>) {
                        guard !slice.isEmpty else { return }
                        scoped {
                            cg.translateBy(x: panel.minX, y: 0)
                            MVPrint(cg: cg, size: panel.size, words: Array(slice), japanese: verticalScript, frame: frame,
                                    active: nil, at: time, still: true).render()
                        }
                    }
                    notes(left, words.prefix(mid))
                    notes(right, words.dropFirst(mid))
                } else { bookPiano(panes, duration: max(0.4, CGFloat(duration))) }
            }
        }
    }

    // Coordinates up to the final paint step are lengths along a continuous
    // score with the gutter removed. A sustained note may span the hinge,
    // but its lettering, including its reading, belongs to exactly one page.
    private func bookPiano(_ panes: LyricMVPanes, duration: CGFloat) {
        let run = panes.left + panes.right
        func x(_ u: CGFloat) -> CGFloat { u > panes.left ? u + panes.gutter : u }
        let step = max(6, run * 0.5 / duration)
        var tick: CGFloat = 0
        while tick < run {
            fill(CGRect(x: x(tick) - 1, y: 0, width: 2, height: h), t1)
            tick += step
        }
        let head = active.map { i in
            let word = words[i]
            return run * (word.start + (reduced ? 0 : progress) * (word.end - word.start))
        }
        let groups = rows(in: CGRect(x: 0, y: 0, width: run, height: h), count: 6, space: 0.4)
        let pitch = h / CGFloat(groups.count)
        let cap = min(short * 0.2, pitch * (words.contains { $0.reading != nil } ? 0.56 : 0.72))
        for (j, row) in groups.enumerated() {
            let y = pitch * (CGFloat(j) + 0.5)
            let units = row.map { words[$0].width + 40 }
            let tallest = row.reduce(CGFloat.zero) { max($0, words[$1].height) }
            var scale = min(cap / 100, pitch * 0.81 / tallest, run * 0.94 / units.reduce(0, +))
            // Assign the run by its natural label centers. Once the first
            // label goes right, every subsequent one stays to its right.
            let cut = row.indices.first { k in
                words[row[k]].start * run + units[k] * scale / 2 > panes.left
            } ?? row.count
            let first = units[..<cut].reduce(0, +), last = units[cut...].reduce(0, +)
            scale = min(scale, panes.left * 0.94 / max(first, 1), panes.right * 0.94 / max(last, 1))
            var labels = [CGRect]()
            var edge: CGFloat = 0, remaining = first * scale
            for (k, i) in row.enumerated() {
                if k == cut { edge = panes.left; remaining = last * scale }
                let end = k < cut ? panes.left : run
                let start = max(edge, min(words[i].start * run, end - remaining))
                let height = words[i].height * scale
                labels.append(CGRect(x: start + 18 * scale, y: y - height / 2,
                                     width: words[i].width * scale, height: height))
                edge = start + units[k] * scale
                remaining -= units[k] * scale
            }
            for (k, i) in row.enumerated() {
                let word = words[i], label = labels[k]
                let near = k == 0 ? 0 : (labels[k - 1].maxX + label.minX) / 2
                let far = k + 1 == row.count ? run : (label.maxX + labels[k + 1].minX) / 2
                let a = max(near, min(word.start * run, label.minX - 12 * scale))
                let b = min(far, max(word.end * run - 3, label.maxX + 12 * scale))
                let box = CGRect(x: x(a), y: y - pitch * 0.45, width: x(b) - x(a), height: pitch * 0.9)
                let text = label.offsetBy(dx: k < cut ? 0 : panes.gutter, dy: 0)
                let radius = min(box.height * 0.16, 18 * scale)
                if whole || (reduced && i == active) {
                    fill(box, sig, radius: radius)
                    draw(i, in: text, color: onSig)
                    continue
                }
                let plate = word.past ? mid : t2
                fill(box, plate, radius: radius)
                guard i == active, let head else {
                    draw(i, in: text, color: legible(color(i), on: plate, minimum: word.past ? 5.6 : 4.5))
                    continue
                }
                let tail = max(0, b - word.end * run)
                let close = max(0, 1 - (1 - progress) * word.duration / 0.16)
                let end = min(b, max(a + 3, head + tail * close * close))
                var highlight = box
                highlight.size.width = x(end) - box.minX
                scoped {
                    cg.clip(to: highlight)
                    fill(box, sig, radius: radius)
                }
                mask(i, in: text) {
                    fill(text, ink)
                    fill(highlight, onSig)
                }
            }
        }
        if let head, !whole {
            let width = min(4, short * 0.012)
            let origin = head > panes.left ? panes.left + panes.gutter : 0
            let limit = head > panes.left ? panes.width : panes.left
            let left = max(origin, min(limit - width, x(head) - width / 2))
            fill(CGRect(x: left, y: 0, width: width, height: h), sig)
        }
    }
}
