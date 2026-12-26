import Foundation

// Inference conventions: didmar/ja-furigana (3a4c5cf, MIT). The separately
// installed small-6l weights, dictionaries and vocabularies are CC BY-SA 4.0.
//
// Copyright (c) 2026 Didier
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

/// The model uses Unicode scalar offsets, not grapheme or UTF-16 indices.
/// Every edge consumes at least one scalar; edges are in topological order.
nonisolated struct JapaneseLattice {
    typealias Scalar = Unicode.Scalar
    private typealias Entry = JapaneseLatticeLexicon.Entry
    static let limit = 96
    let text: String
    let scalars: [Scalar]
    let offsets: [Int]
    let outgoing: [[Int]]
    let scored: [Int]
    var nodes: [Node]

    struct Node {
        let span: Range<Int>
        let reading: String
        let kind: Int
        let features: [Float]
        var score: Double = 0
    }

    private struct Segment {
        let span: Range<Int>
        let entries: [Entry]
        let flags: Int
    }

    init?(_ text: String, lexicon: JapaneseLatticeLexicon) throws {
        guard text.utf8.count <= 4 * Self.limit else { return nil }
        let input = Array(text.unicodeScalars)
        guard input.count <= Self.limit, input.contains(where: Self.isKanji) else { return nil }
        self.text = text
        scalars = input
        var utf16 = [0]
        for scalar in input {
            utf16.append(utf16[utf16.count - 1] + (scalar.value > 0xffff ? 2 : 1))
        }
        offsets = utf16

        var segments = [Segment]()
        var candidates = 0
        for i in input.indices {
            try Task.checkCancellation()
            var key = [UInt8]()
            // Longest surface in the pinned lexicon has 34 scalars.
            for j in i..<min(i + 34, input.count) {
                key.append(contentsOf: String(input[j]).utf8)
                let match = try lexicon.lookup(key)
                var entries = match.entries
                if i == j { Self.supplement(input[i], entries: &entries) }
                if !entries.isEmpty {
                    candidates += entries.count
                    guard candidates <= 1_024 else { return nil }
                    let flags = entries.reduce(0) { $0 | $1.flags }
                    segments.append(Segment(span: i..<(j + 1), entries: entries, flags: flags))
                }
                if !match.canExtend { break }
            }
        }

        let longer = segments.filter { $0.span.count > 1 && $0.flags != 0 }
        var edges = [Node]()
        var starts = [[Int]](repeating: [], count: input.count)
        var overlap = [Int](repeating: 0, count: input.count)
        for segment in segments {
            try Task.checkCancellation()
            let span = segment.span
            var cover = 0
            for other in longer where other.span.count > span.count &&
                other.span.lowerBound <= span.lowerBound && other.span.upperBound >= span.upperBound {
                cover |= other.flags
            }
            let kanji = input[span].filter(Self.isKanji).count
            let kana = input[span].allSatisfy(Self.isKana)
            let single = span.count == 1 && kanji == 1
            let entries = Self.prune(segment, cover: single ? cover : 0)
            for entry in entries {
                let kind: Int
                if entry.reading.isEmpty { kind = 0 }
                else if span.count > 1 && entry.flags != 0 { kind = entry.flags & 2 != 0 ? 2 : 3 }
                else if kana { kind = 1 }
                else if single { kind = entry.flags != 0 ? 4 : 5 }
                else { kind = 7 }

                let known = entry.flags & 2 != 0 || (entry.flags & 1 != 0 && entry.cost < 15_000)
                let prior = known ? max(-1, min(1, Float(10_000 - entry.cost) / 5_000)) : -1
                // Frequency uses the unpruned alternatives, as during training.
                let features: [Float] = [
                    span.count >= 2 && entry.flags != 0 ? 1 : 0,
                    entry.flags & 1 != 0 ? 1 : 0, entry.flags & 2 != 0 ? 1 : 0, prior,
                    1 / Float(segment.entries.count), Float(min(span.count, 6)) / 6,
                    cover != 0 ? 1 : 0, Float(kanji) / Float(span.count)
                ]
                starts[span.lowerBound].append(edges.count)
                for i in span { overlap[i] += 1 }
                edges.append(Node(span: span, reading: entry.reading, kind: kind, features: features))
            }
        }
        nodes = edges
        outgoing = starts
        // An edge that intersects no other edge belongs to every path. Its
        // neural potential cancels, but its two transitions do not.
        scored = edges.indices.filter { index in edges[index].span.contains { overlap[$0] > 1 } }
    }

    private static func prune(_ segment: Segment, cover: Int) -> [Entry] {
        var entries = segment.entries
        if cover != 0 && segment.flags != 0 {
            entries.removeAll { $0.flags == 0 }
            if cover & 2 != 0 && segment.flags & 2 != 0 {
                let frequent = entries.filter { $0.flags & 2 != 0 }.sorted { lhs, rhs in
                    if lhs.cost != rhs.cost { return lhs.cost < rhs.cost }
                    return lhs.reading.utf8.lexicographicallyPrecedes(rhs.reading.utf8)
                }
                entries = Array(frequent.prefix(2))
            }
        }
        return entries.sorted { $0.reading.utf8.lexicographicallyPrecedes($1.reading.utf8) }
    }

    private static func supplement(_ scalar: Scalar, entries: inout [Entry]) {
        // Orthographic alternatives for Japanese grammatical particles are
        // input candidates, not decisions about which pronunciation to use.
        let extra: [String]
        switch scalar {
        case "。", "(", ")", "（", "）": extra = [""]
        case "は": extra = ["ハ", "ワ"]
        case "へ": extra = ["ヘ", "エ"]
        case "を": extra = ["ヲ", "オ"]
        default:
            if isKana(scalar) { extra = [String(katakana(scalar))] }
            else { extra = entries.isEmpty ? [String(scalar)] : [] }
        }
        for value in extra where !entries.contains(where: { $0.reading == value }) {
            entries.append(Entry(reading: value, flags: 0, cost: 15_000))
        }
    }

    private static func isKanji(_ scalar: Scalar) -> Bool {
        (0x4e00...0x9fff).contains(scalar.value) || scalar == "々" || scalar == "〇" || scalar == "〆"
    }

    static func isKana(_ scalar: Scalar) -> Bool {
        (0x3041...0x3094).contains(scalar.value) || (0x30a1...0x30f6).contains(scalar.value) || scalar == "ー"
    }

    static func katakana(_ scalar: Scalar) -> Scalar {
        guard (0x3041...0x3094).contains(scalar.value) else { return scalar }
        return Scalar(scalar.value + 96) ?? scalar
    }
}
