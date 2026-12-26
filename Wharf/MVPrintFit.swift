import UIKit

@MainActor extension Array where Element == MVPrintWord {
    /// Mirror LyricMVText's break rules without joining the timed occurrences.
    func joinsLeft(at i: Int) -> Bool {
        guard i > 0, indices.contains(i), let first = self[i].text.first,
              let last = self[i - 1].text.last, let scalar = last.unicodeScalars.first else { return false }
        if self[i - 1].glyphs == 1 && "（(「『【《".contains(last) { return true }
        let japanese = scalar.properties.isIdeographic || (0x3000...0x30FF).contains(scalar.value)
            || (0xFF01...0xFF9F).contains(scalar.value)
        if "、。！？!?.,:;）」』】》…ーぁぃぅぇぉっゃゅょァィゥェォッャュョ".contains(first) {
            return japanese || first.isPunctuation
        }
        return japanese && self[i].reading == nil && self[i].text.utf16.count == 1
            && "とをはがにのへでやもか".contains(first)
    }

    /// Includes both ends; even an empty line has the single boundary 0.
    var breakEdges: [Int] { indices.filter { !joinsLeft(at: $0) } + [count] }
}

extension MVPrint {
    func rows(in rect: CGRect, count: Int? = nil, maxRows: Int = 5,
              gap: CGFloat = 0.25, space: CGFloat = 0.06, fill: Bool = false) -> [[Int]] {
        guard !words.isEmpty else { return [] }
        // Optimize over legal boundaries only. Expand back to original indices
        // before sizing or drawing, retaining each word's spacing and reading.
        let edges = words.breakEdges
        let n = edges.count - 1
        let forced = count.map { min(n, max(1, $0)) }
        let limit = forced ?? min(n, max(1, maxRows), 16)
        guard limit > 1, !rect.isEmpty, rect.width.isFinite, rect.height.isFinite,
              space.isFinite, gap.isFinite else { return [Array(words.indices)] }
        func indices(_ start: Int, _ end: Int) -> [Int] { Array(edges[start]..<edges[end]) }
        if forced == n { return (0..<n).map { indices($0, $0 + 1) } }

        let spacing = max(0, space) * 100
        var prefix: [CGFloat] = [0], heights = [CGFloat]()
        for i in 0..<n {
            var width = prefix[i], height: CGFloat = 0
            for word in words[edges[i]..<edges[i + 1]] {
                width = width + word.width + spacing
                height = max(height, word.height)
            }
            prefix.append(width)
            heights.append(height)
        }

        // Keep one balanced layout for each prefix and row count, not the power
        // set of breaks. A reading is already included in its word's height.
        var breaks = [[Int]]()
        if n <= 48 {
            typealias Cost = (width: CGFloat, height: CGFloat, squares: CGFloat)
            var previous = [Cost](repeating: (0, 0, 0), count: n + 1)
            for end in 1...n {
                let width = prefix[end] - spacing
                let height = max(previous[end - 1].height, heights[end - 1])
                previous[end] = (width, height, width * width)
            }
            breaks.append([Int](repeating: 0, count: n + 1))
            for k in 2...limit {
                var cuts = [Int](repeating: 0, count: n + 1)
                var next = previous
                for end in k...n {
                    var tallest: CGFloat = 0
                    var best = CGFloat.infinity
                    for start in stride(from: end - 1, through: k - 1, by: -1) {
                        tallest = max(tallest, heights[start])
                        let width = prefix[end] - prefix[start] - spacing
                        let prior = previous[start]
                        let widest = max(prior.width, width)
                        let height = prior.height + tallest + max(0, gap) * 100
                        let load = max(widest / rect.width, height / rect.height)
                        let squares = prior.squares + width * width
                        if cuts[end] == 0 || load < best || (load == best && squares < next[end].squares) {
                            cuts[end] = start
                            next[end] = (widest, height, squares)
                            best = load
                        }
                    }
                }
                breaks.append(cuts)
                previous = next
            }
        }

        var bestRows = [[Int]]()
        var bestScore: CGFloat = -1
        for k in (forced ?? 1)...limit {
            var groups = [[Int]]()
            if breaks.isEmpty {
                // Dense cues: a single forward scan per candidate, reserving
                // at least one unbreakable unit for each remaining row.
                var start = 0
                for remaining in stride(from: k, through: 1, by: -1) {
                    let target = prefix[start] + (prefix[n] - prefix[start]) / CGFloat(remaining)
                    var end = remaining == 1 ? n : start + 1
                    while end <= n - remaining && prefix[end] + prefix[end + 1] <= 2 * target {
                        end += 1
                    }
                    groups.append(indices(start, end))
                    start = end
                }
            } else {
                var end = n
                for row in (0..<k).reversed() {
                    let start = breaks[row][end]
                    groups.append(indices(start, end))
                    end = start
                }
                groups.reverse()
            }
            if forced != nil { return groups }
            let score = mvPrintSizing(groups, in: rect, gap: gap, space: space, fill: fill).score
            if score > bestScore {
                bestScore = score
                bestRows = groups
            }
        }
        return bestRows
    }

    func fit(_ rows: [[Int]], in rect: CGRect, gap: CGFloat = 0.25, space: CGFloat = 0.06,
             fill: Bool = false, align: CGFloat = 0.5) -> [CGRect] {
        var boxes = [CGRect](repeating: .zero, count: words.count)
        guard !rows.isEmpty, !rect.isEmpty else { return boxes }
        let layout = mvPrintSizing(rows, in: rect, gap: gap, space: space, fill: fill)
        var y = rect.midY - layout.height / 2
        for (j, row) in rows.enumerated() {
            let scale = layout.scales[j]
            let width = layout.sizes[j].width * scale
            var x = rect.minX + max(0, rect.width - width) * min(1, max(0, align))
            let bottom = y + layout.sizes[j].height * scale
            for index in row {
                let word = words[index]
                let height = word.height * scale
                // Align the bases, leaving the extra reading rail above.
                boxes[index] = CGRect(x: x, y: bottom - height, width: word.width * scale, height: height)
                x += (word.width + max(0, space) * 100) * scale
            }
            y = bottom + layout.gap
        }
        return boxes
    }

    // Word metrics are at 100 pt. Use the same constraints for scoring and placement.
    private func mvPrintSizing(_ rows: [[Int]], in rect: CGRect, gap: CGFloat, space: CGFloat,
                               fill: Bool) -> (sizes: [CGSize], scales: [CGFloat], gap: CGFloat,
                                               height: CGFloat, score: CGFloat) {
        let sizes = rows.map { row -> CGSize in
            var width = CGFloat(max(0, row.count - 1)) * max(0, space) * 100
            var height: CGFloat = 0
            for index in row {
                width += words[index].width
                height = max(height, words[index].height)
            }
            return CGSize(width: max(0.001, width), height: max(0.001, height))
        }
        let leading = max(0, gap) * 100
        let gaps = leading * CGFloat(rows.count - 1)
        let caps = sizes.map { rect.width / $0.width }
        let total = sizes.reduce(gaps) { $0 + $1.height }
        var scale = min(rect.height / total, caps.min() ?? 0)
        if !fill || rows.count == 1 {
            let score = fill ? scale * scale * sizes[0].width : scale * (1 - 0.012 * CGFloat(rows.count))
            return (sizes, Array(repeating: scale, count: rows.count), leading * scale, total * scale, score)
        }

        // In fill mode a row stops growing as soon as it reaches full width.
        // Raise the shared ceiling until the stack just fits, including gaps.
        let gapCap = rect.width / 300
        func height(at ceiling: CGFloat) -> CGFloat {
            var used = gaps * min(ceiling, gapCap)
            for i in sizes.indices { used += sizes[i].height * min(ceiling, caps[i]) }
            return used
        }
        var upper = max(gapCap, caps.max() ?? 0)
        if height(at: upper) <= rect.height {
            scale = upper
        } else {
            for _ in 0..<24 {
                let mid = (scale + upper) / 2
                if height(at: mid) <= rect.height { scale = mid } else { upper = mid }
            }
        }
        let scales = caps.map { min(scale, $0) }
        var score: CGFloat = 0
        for i in sizes.indices { score += scales[i] * scales[i] * sizes[i].width }
        return (sizes, scales, leading * min(scale, gapCap), height(at: scale), score)
    }
}
