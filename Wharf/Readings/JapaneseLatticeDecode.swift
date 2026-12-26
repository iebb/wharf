import Foundation

extension JapaneseLattice {
    typealias Prediction = JapaneseReadingSuggestions.Prediction

    /// Viterbi decides which non-overlapping spans to ask about. Confidence is
    /// instead a full path posterior, including alternative segmentations.
    func predictions(transitions: [[Double]]) throws -> [Prediction] {
        let chart = try decode(transitions)
        var groups = [[Prediction]]()
        for index in chart.bestPath {
            try Task.checkCancellation()
            let span = nodes[index].span
            guard let target = target(in: span) else { continue }
            let group = try rank(target, in: span, chart: chart, transitions: transitions)
            if !group.isEmpty { groups.append(group) }
        }
        // Respect the display validator's line budget without renormalizing
        // or losing later occurrences to one highly ambiguous early word.
        let limit = 256 / max(1, groups.count)
        return groups.flatMap { $0.prefix(limit) }
    }

    private struct State {
        var total = -Double.infinity
        var best = -Double.infinity
        var edge = -1
        var previous = -1
    }

    private struct Chart {
        let bestPath: [Int]
        let arrival: [Double]
        let suffix: [[Double]]
        let partition: Double
    }

    private static func logAdd(_ a: Double, _ b: Double) -> Double {
        if a == -.infinity { return b }
        if b == -.infinity { return a }
        return max(a, b) + log1p(exp(-abs(a - b)))
    }

    private func decode(_ transitions: [[Double]]) throws -> Chart {
        // Rows 0...7 = previous node type, 8 = BOS, 9 = EOS (indexed by
        // final node type). Sum in log space to avoid under/overflow.
        let count = scalars.count
        var states = [[State]](repeating: [State](repeating: State(), count: 9), count: count + 1)
        states[0][8] = State(total: 0, best: 0)
        var arrival = [Double](repeating: -.infinity, count: nodes.count)
        for (index, node) in nodes.enumerated() {
            let start = node.span.lowerBound, end = node.span.upperBound
            var next = states[end][node.kind]
            for prev in 0...8 {
                let state = states[start][prev]
                if !state.total.isFinite { continue }
                let added = transitions[prev][node.kind] + node.score
                arrival[index] = Self.logAdd(arrival[index], state.total + added)
                if state.best + added > next.best {
                    next.best = state.best + added
                    next.edge = index
                    next.previous = prev
                }
            }
            next.total = Self.logAdd(next.total, arrival[index])
            states[end][node.kind] = next
        }
        var suffix = [[Double]](repeating: [Double](repeating: -.infinity, count: 9), count: count + 1)
        var best = -Double.infinity, last = -1
        for kind in 0..<8 {
            suffix[count][kind] = transitions[9][kind]
            let score = states[count][kind].best + transitions[9][kind]
            if score > best { best = score; last = kind }
        }
        for node in nodes.reversed() {
            let rest = node.score + suffix[node.span.upperBound][node.kind]
            for prev in 0...8 {
                let start = node.span.lowerBound
                suffix[start][prev] = Self.logAdd(suffix[start][prev], transitions[prev][node.kind] + rest)
            }
        }
        let partition = suffix[0][8]
        guard last >= 0, best.isFinite, partition.isFinite else { throw JapaneseContextReader.Failure.invalidData }
        var path = [Int]()
        var end = count
        while end > 0 {
            let state = states[end][last]
            guard state.edge >= 0 else { throw JapaneseContextReader.Failure.invalidData }
            path.append(state.edge)
            end = nodes[state.edge].span.lowerBound
            last = state.previous
        }
        return Chart(bestPath: Array(path.reversed()), arrival: arrival, suffix: suffix, partition: partition)
    }

    /// Restrict rendering to exactly one ideographic run. Kana on its sides
    /// must match verbatim in each candidate. Don't attempt to split an
    /// internal kana anchor, a name with symbols, or a grapheme cluster.
    private struct Target {
        let base: NSRange
        let leading: [Scalar]
        let trailing: [Scalar]
        let maximum: Int

        func stem(_ reading: String) -> String? {
            let kana = reading.unicodeScalars
            let length = kana.count - leading.count - trailing.count
            guard (1...maximum).contains(length), kana.starts(with: leading),
                  kana.suffix(trailing.count).elementsEqual(trailing) else { return nil }
            var stem = ""
            for scalar in kana.dropFirst(leading.count).prefix(length) {
                if (0x30a1...0x30f4).contains(scalar.value), let hira = Scalar(scalar.value - 96) {
                    stem.unicodeScalars.append(hira)
                } else if (0x3041...0x3096).contains(scalar.value) {
                    stem.unicodeScalars.append(scalar)
                } else { return nil }
            }
            return stem
        }
    }

    private func target(in span: Range<Int>) -> Target? {
        let surface = scalars[span]
        guard let start = surface.firstIndex(where: { !Self.isKana($0) }),
              let last = surface.lastIndex(where: { !Self.isKana($0) }) else { return nil }
        let end = last + 1
        guard end - start <= 6, scalars[start..<end].allSatisfy({ (0x4e00...0x9fff).contains($0.value) }) else {
            return nil
        }
        let range = NSRange(location: offsets[start], length: offsets[end] - offsets[start])
        guard let indices = Range(range, in: text), text.indices.contains(indices.lowerBound),
              indices.upperBound == text.endIndex || text.indices.contains(indices.upperBound) else { return nil }
        return Target(base: range, leading: surface[..<start].map(Self.katakana),
                      trailing: surface[end...].map(Self.katakana), maximum: min(16, 4 * (end - start)))
    }

    private func rank(_ target: Target, in span: Range<Int>, chart: Chart,
                      transitions: [[Double]]) throws -> [Prediction] {
        // Only enumerate paths *inside* this span; sum all left/right contexts
        // using the chart. Paths crossing either boundary stay in Z, making us
        // less confident. Abstain on excessive ambiguity rather than truncating
        // the search and treating a partial set as exhaustive.
        var masses = [String: Double]()
        var budget = 4_096
        func visit(_ position: Int, after previous: Int?, weight: Double, reading: String) throws -> Bool {
            for index in outgoing[position] {
                let node = nodes[index]
                if node.span.upperBound > span.upperBound { continue }
                guard budget > 0 else { return false }
                budget -= 1
                if budget.isMultiple(of: 256) { try Task.checkCancellation() }
                let total: Double
                if let previous { total = weight + transitions[previous][node.kind] + node.score }
                else { total = chart.arrival[index] }
                let combined = reading + node.reading
                let next = node.span.upperBound
                if next == span.upperBound {
                    guard let stem = target.stem(combined) else { continue }
                    let full = total + chart.suffix[next][node.kind]
                    masses[stem] = Self.logAdd(masses[stem] ?? -.infinity, full)
                } else if try !visit(next, after: node.kind, weight: total, reading: combined) {
                    return false
                }
            }
            return true
        }
        guard try visit(span.lowerBound, after: nil, weight: 0, reading: "") else { return [] }
        var alternatives = masses.map { reading, value in
            Prediction(base: target.base, reading: reading, confidence: exp(min(0, value - chart.partition)))
        }
        guard !alternatives.isEmpty else { return [] }
        // The consumer treats a non-kana alternative as unavailable, but
        // keeps its mass for the margin. Never promote a runner-up when an
        // incompatible segmentation or unmatched suffix is more likely.
        let supported = alternatives.map(\.confidence).sorted().reduce(0, +)
        if 1 - supported > 1e-10 {
            alternatives.append(Prediction(base: target.base, reading: "?", confidence: 1 - supported))
        }
        return alternatives.sorted { lhs, rhs in
            if lhs.confidence != rhs.confidence { return lhs.confidence > rhs.confidence }
            return lhs.reading.utf8.lexicographicallyPrecedes(rhs.reading.utf8)
        }
    }
}
