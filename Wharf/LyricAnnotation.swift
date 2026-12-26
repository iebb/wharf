import Foundation

/// Authored notation only. Every range is UTF-16 in the unmodified line;
/// neither presentation suggestions nor model tokens are source annotations.
nonisolated struct LyricAnnotation: Sendable, Equatable {
    let source: NSRange
    let base: NSRange
    let reading: NSRange
    let supportsTiming: Bool

    static func parse(_ text: String) -> [Self] {
        guard text.contains("｜") || text.contains("ルビ") else { return [] }
        var result = [Self]()
        // Start at a delimiter, not a greedy run of ideographs. Only a paired,
        // labelled suffix licenses looking back for the contiguous kanji base.
        let notation = #/｜([^｜《》\s]+)《([^｜《》\s]+)》|([(（])\h*ルビ\h*[:：]\h*([^｜《》()（）\s]+)\h*([)）])/#
        for match in text.matches(of: notation) {
            let (_, marked, pronunciation, open, label, close) = match.output
            let base, reading: Substring
            var whole = match.range
            if let marked, let pronunciation {
                base = marked
                reading = pronunciation
            } else if let label, label.allSatisfy(isKana),
                      (open == "(" && close == ")") || (open == "（" && close == "）") {
                let end = whole.lowerBound
                var start = end
                while start > text.startIndex {
                    let previous = text.index(before: start)
                    guard isKanji(text[previous]) else { break }
                    start = previous
                }
                guard start < end else { continue }
                base = text[start..<end]
                reading = label
                whole = start..<whole.upperBound
            } else {
                continue
            }
            // Delimited ruby can display spellings outside the alignment
            // format. Only a word and a kana reading can be timed as one.
            result.append(Self(source: NSRange(whole, in: text),
                               base: NSRange(base.startIndex..<base.endIndex, in: text),
                               reading: NSRange(reading.startIndex..<reading.endIndex, in: text),
                               supportsTiming: base.allSatisfy { $0.isLetter || $0.isNumber } && reading.allSatisfy(isKana)))
        }
        return result
    }

    private static func isKanji(_ character: Character) -> Bool {
        character == "々" || (character.isLetter && character.unicodeScalars.first?.properties.isIdeographic == true)
    }

    static func isKana(_ character: Character) -> Bool {
        guard character.isLetter, let scalar = character.unicodeScalars.first else { return false }
        switch scalar.value {
        case 0x3041...0x309F, 0x30A1...0x30FF, 0x31F0...0x31FF, 0xFF66...0xFF9F: return true
        default: return false
        }
    }
}
