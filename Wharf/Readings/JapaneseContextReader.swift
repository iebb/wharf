import Foundation

/// One session per serial, off-main worker. Deliberately not Sendable: the
/// native encoder and scorer reuse their working buffers between calls.
nonisolated final class JapaneseContextReader {
    enum Failure: Error {
        case invalidData
        case inference(Int32)
    }

    private let session: OpaquePointer
    private let lexicon: JapaneseLatticeLexicon
    private let vocabulary: Vocabulary
    private let transitions: [[Double]]

    /// The installer authenticates all six immutable files before use. No
    /// runtime graph, operator descriptions or executable code in this pack.
    init(directory: URL) throws {
        try Task.checkCancellation()
        guard directory.isFileURL else { throw Failure.invalidData }
        func data(_ name: String, limit: Int) throws -> Data {
            let url = directory.appendingPathComponent(name)
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, let size = info.fileSize, (1...limit).contains(size) else {
                throw Failure.invalidData
            }
            let contents = try Data(contentsOf: url, options: .mappedIfSafe)
            guard contents.count == size else { throw Failure.invalidData }
            return contents
        }
        let meta = try JSONDecoder().decode(Metadata.self, from: data("model_meta.json", limit: 16_384))
        guard meta.lexical_feat_dim == 8, meta.max_chars >= JapaneseLattice.limit,
              meta.transitions.count == 10, meta.transitions.allSatisfy({ row in
                  row.count == 8 && row.allSatisfy { $0.isFinite && abs($0) < 100 }
              }) else { throw Failure.invalidData }
        transitions = meta.transitions
        vocabulary = try Vocabulary(characters: data("char_vocab.json", limit: 512_000),
                                    kana: data("kana_vocab.json", limit: 8_192))
        try Task.checkCancellation()
        lexicon = try JapaneseLatticeLexicon(deflated: data("lexicon.deflate", limit: 10_000_000))
        try Task.checkCancellation()
        var status: Int32 = 0
        guard let opened = WharfReaderOpen(directory.appendingPathComponent("encoder.raw").path,
                                           directory.appendingPathComponent("scorer.raw").path,
                                           { Task.isCancelled ? 1 : 0 }, &status) else {
            if status == 1 { throw CancellationError() }
            throw Failure.inference(status)
        }
        session = opened
    }

    deinit { WharfReaderClose(session) }

    /// Accept exactly the supplied control line. In particular, there is no
    /// adjacent-gloss override or document-wide reading consistency pass.
    func predict(_ text: String) throws -> [JapaneseReadingSuggestions.Prediction] {
        try Task.checkCancellation()
        guard var lattice = try JapaneseLattice(text, lexicon: lexicon), !lattice.scored.isEmpty else { return [] }
        let ids = vocabulary.encode(lattice.scalars)
        var batch = [WharfReaderNode]()
        var readings = [Int32]()
        var features = [Float]()
        batch.reserveCapacity(lattice.scored.count)
        features.reserveCapacity(lattice.scored.count * 8)
        for index in lattice.scored {
            let node = lattice.nodes[index]
            let before = readings.count
            vocabulary.append(node.reading, to: &readings)
            batch.append(WharfReaderNode(start: Int32(node.span.lowerBound), length: Int32(node.span.count),
                                         readingCount: Int32(readings.count - before)))
            features.append(contentsOf: node.features)
        }
        var scores = [Float](repeating: 0, count: batch.count)
        let status = WharfReaderScore(session, ids, Int32(ids.count), batch, Int32(batch.count),
                                      readings, Int32(readings.count), features, &scores,
                                      { Task.isCancelled ? 1 : 0 })
        try Task.checkCancellation()
        if status == 1 { throw CancellationError() }
        guard status == 0, scores.allSatisfy(\.isFinite) else { throw Failure.inference(status) }
        for (index, score) in zip(lattice.scored, scores) {
            lattice.nodes[index].score = Double(score)
        }
        return try lattice.predictions(transitions: transitions)
    }

    private struct Metadata: Decodable {
        let lexical_feat_dim: Int
        let max_chars: Int
        let transitions: [[Double]]
    }

    private struct Vocabulary {
        private struct Characters: Decodable {
            let cls_id, sep_id, unk_id, pad_id: Int32
            let vocab: [String: Int32]
        }
        private struct Kana: Decodable {
            let pad_id, unk_id, empty_id: Int32
            let id_to_token: [String]
        }
        private let chars: [Unicode.Scalar: Int32]
        private let kanaIDs: [Unicode.Scalar: Int32]

        init(characters: Data, kana: Data) throws {
            // Two quad-space keys are canonically equivalent to distinct
            // space keys. Keep them separate across Swift String decoding.
            guard let json = String(data: characters, encoding: .utf8) else { throw Failure.invalidData }
            let escaped = json.replacingOccurrences(of: "\u{2000}", with: "<enquad>", options: .literal)
                .replacingOccurrences(of: "\u{2001}", with: "<emquad>", options: .literal)
            let tokens = try JSONDecoder().decode(Characters.self, from: Data(escaped.utf8))
            let sounds = try JSONDecoder().decode(Kana.self, from: kana)
            guard tokens.pad_id == 0, tokens.cls_id == 1, tokens.sep_id == 2, tokens.unk_id == 3,
                  tokens.vocab.count == 22_012, tokens.vocab.values.allSatisfy({ (0...22_011).contains($0) }),
                  sounds.pad_id == 0, sounds.unk_id == 1, sounds.empty_id == 2,
                  sounds.id_to_token.count == 152 else { throw Failure.invalidData }
            var characters = [Unicode.Scalar: Int32]()
            for (key, id) in tokens.vocab where id >= 5 {
                let raw = key == "<enquad>" ? "\u{2000}" : (key == "<emquad>" ? "\u{2001}" : key)
                guard raw.unicodeScalars.count == 1, let scalar = raw.unicodeScalars.first else {
                    throw Failure.invalidData
                }
                characters[scalar] = id
            }
            var readings = [Unicode.Scalar: Int32]()
            for (index, token) in sounds.id_to_token.enumerated().dropFirst(3) {
                guard token.unicodeScalars.count == 1, let scalar = token.unicodeScalars.first else {
                    throw Failure.invalidData
                }
                readings[scalar] = Int32(index)
            }
            guard characters.count == 22_007, readings.count == 149 else { throw Failure.invalidData }
            chars = characters
            kanaIDs = readings
        }

        func encode(_ scalars: [Unicode.Scalar]) -> [Int32] {
            var ids: [Int32] = [1] // CLS
            for scalar in scalars {
                if let id = chars[scalar] {
                    ids.append(id)
                } else {
                    // Normalize only a missing token, never the source or its ranges.
                    let first = String(scalar).precomposedStringWithCompatibilityMapping.unicodeScalars.first
                    ids.append(first.flatMap { chars[$0] } ?? 3)
                }
            }
            ids.append(2) // SEP
            return ids
        }

        func append(_ reading: String, to ids: inout [Int32]) {
            if reading.isEmpty { ids.append(2) }
            for scalar in reading.unicodeScalars { ids.append(kanaIDs[scalar] ?? 1) }
        }
    }
}
