import Compression
import Foundation

/// Byte-sorted UTF-8 TSV. Retain one buffer, not 400,000 Swift dictionaries;
/// decode just the readings in rows that actually match a surface in the line.
nonisolated struct JapaneseLatticeLexicon {
    struct Entry {
        let reading: String
        let flags: Int
        let cost: Int
    }

    private let data: Data
    private static let decodedLength = 13_967_370
    private typealias Failure = JapaneseContextReader.Failure

    init(deflated source: Data) throws {
        // One extra byte distinguishes an exact decode from output truncation.
        var output = Data(count: Self.decodedLength + 1)
        let written = output.withUnsafeMutableBytes { (dest: UnsafeMutableRawBufferPointer) -> Int in
            source.withUnsafeBytes { (input: UnsafeRawBufferPointer) -> Int in
                guard let from = input.bindMemory(to: UInt8.self).baseAddress,
                      let to = dest.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(to, dest.count, from, input.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written == Self.decodedLength else { throw Failure.invalidData }
        output.removeLast()
        try self.init(rows: output)
    }

    init(rows: Data) throws {
        guard rows.count <= Self.decodedLength, rows.last == 10 else { throw Failure.invalidData }
        data = rows
    }

    /// Lower bound at a line boundary. A longer word must immediately follow
    /// the match (or start at the insertion point when the prefix is absent).
    func lookup(_ key: [UInt8]) throws -> (entries: [Entry], canExtend: Bool) {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var low = 0, high = bytes.count
            while low < high {
                let mid = (low + high) / 2
                var start = mid
                while start > low && bytes[start - 1] != 10 {
                    guard mid - start < 675 else { throw Failure.invalidData }
                    start -= 1
                }
                let row = bytes[start..<min(start + 676, high)]
                guard let end = row.firstIndex(of: 10), let tab = row[..<end].firstIndex(of: 9), tab > start else {
                    throw Failure.invalidData
                }
                let word = bytes[start..<tab]
                if word.elementsEqual(key) {
                    guard let value = String(bytes: bytes[(tab + 1)..<end], encoding: .utf8) else {
                        throw Failure.invalidData
                    }
                    let entries = try Self.parse(value)
                    return (entries, bytes[(end + 1)...].starts(with: key))
                }
                if word.lexicographicallyPrecedes(key) { low = end + 1 } else { high = start }
            }
            return ([], bytes[low...].starts(with: key))
        }
    }

    private static func parse(_ value: String) throws -> [Entry] {
        try value.split(separator: ",", omittingEmptySubsequences: false).map { entry in
            let parts = entry.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0].unicodeScalars.count <= 64,
                  let flags = Int(parts[1]), (0...3).contains(flags),
                  let cost = Int(parts[2]), (-32_768...32_767).contains(cost) else {
                throw Failure.invalidData
            }
            return Entry(reading: String(parts[0]), flags: flags, cost: cost)
        }
    }
}
