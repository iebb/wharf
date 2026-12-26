import Foundation
import Observation

/// The shared installer never receives a song, its text, or its annotations.
@MainActor protocol TrackReadingModel: AnyObject {
    func requireModel(allowDownload: Bool) async throws -> URL
    func beginUse() -> Bool
    func endUse()
    func cancel()
}

extension JapaneseReaderModel: TrackReadingModel {}

/// One per playback owner, shared across all presentations of this recording.
@MainActor @Observable final class TrackReadings {
    enum Phase: Equatable {
        case idle, preparing, suggesting, shown, hidden, empty, failed(String?)
    }

    /// Original compares the *bytes* of the source and each occurrence, not
    /// canonical String equality. Keep word evidence even in Original Timing.
    private struct Source: Equatable {
        let itemID: UUID
        let original: SyncedLyricsStore.Original
        let alignment: SyncedLyricsStore.Alignment?

        init(_ itemID: UUID, _ lyrics: TrackLyrics) {
            self.itemID = itemID
            original = lyrics.original
            alignment = lyrics.savedSync?.alignment
        }
    }

    private let model: any TrackReadingModel
    private let open: TrackReadingPass.Open
    @ObservationIgnored private var job: Task<Void, Never>?
    private var source: Source?
    private var results = TrackReadingPass.Results()
    private(set) var phase = Phase.idle
    /// Opaque, short-lived identity for menu handlers and pending consent.
    private(set) var selection: UUID?
    /// A changed layout can rewrap lines above a stationary playback cue.
    var visibleSelection: UUID? { phase == .shown ? selection : nil }

    init(model: any TrackReadingModel = JapaneseReaderModel.shared,
         open: @escaping TrackReadingPass.Open = { folder in
             let reader = try JapaneseContextReader(directory: folder)
             return reader.predict
         }) {
        self.model = model
        self.open = open
    }

    deinit { job?.cancel() }

    /// Called only when the player's authorized document changes, never per tick.
    func update(itemID: UUID, lyrics: TrackLyrics?) {
        guard let lyrics else { reset(); return }
        let next = Source(itemID, lyrics)
        guard next != source else { return }
        reset()
        guard TrackReadingPass.supports(next.original) else { return }
        source = next
        selection = UUID()
    }

    func reset() {
        // Dropping this song's waiter must not cancel a shared model install.
        job?.cancel()
        selection = nil
        source = nil
        results = [:]
        phase = .idle
    }

    func suggestions(itemID: UUID, lyrics: TrackLyrics) -> TrackReadingPass.Results {
        guard phase == .shown, source == Source(itemID, lyrics) else { return [:] }
        return results
    }

    func setVisible(_ visible: Bool, for id: UUID) {
        guard selection == id, phase == .shown || phase == .hidden else { return }
        phase = visible ? .shown : .hidden
    }

    func dismissNotice(for id: UUID) {
        guard selection == id else { return }
        switch phase {
        case .empty, .failed: phase = .idle
        default: break
        }
    }

    func cancel() {
        guard phase == .preparing || phase == .suggesting else { return }
        job?.cancel()
        if phase == .preparing { model.cancel() }
        phase = .idle
    }

    func suggest(for id: UUID, allowDownload: Bool = false) {
        guard id == selection else { return }
        switch phase {
        case .idle, .failed: break
        default: return
        }
        phase = .preparing
        // A cancelled predecessor may still be leaving native code. Wait for
        // it to relinquish its lease before requesting another one.
        let prior = job
        job = Task(priority: .userInitiated) { [weak self, model, open] in
            await prior?.value
            guard !Task.isCancelled, self?.selection == id else { return }
            defer { if !Task.isCancelled, self?.selection == id { self?.job = nil } }
            do {
                let folder = try await model.requireModel(allowDownload: allowDownload)
                try Task.checkCancellation()
                guard self?.selection == id, let source = self?.source else { return }
                guard model.beginUse() else { throw JapaneseReaderModel.Failure.busy }
                defer { model.endUse() }
                self?.phase = .suggesting
                let pass = TrackReadingPass(directory: folder, open: open)
                let rows = try await pass.run(source.original, alignment: source.alignment)
                guard !Task.isCancelled, self?.selection == id else { return }
                self?.results = rows
                self?.phase = rows.isEmpty ? .empty : .shown
            } catch {
                guard !Task.isCancelled, self?.selection == id else { return }
                // Never expose a path, lyric fragment or a native error description.
                let message = (error as? JapaneseReaderModel.Failure)?.message
                self?.phase = error is CancellationError ? .idle : .failed(message)
            }
        }
    }
}

/// A single off-main actor owns the non-Sendable native session for the
/// entire document. Cache only raw predictions, never decisions about an occurrence.
actor TrackReadingPass {
    typealias Results = [Int: [LyricWordText.Ruby]]
    typealias Read = (String) throws -> [JapaneseReadingSuggestions.Prediction]
    typealias Open = @Sendable (URL) throws -> Read

    private let directory: URL
    private let open: Open
    private var read: Read?
    private var predictions = [Data: [JapaneseReadingSuggestions.Prediction]]()
    private var failure: Error?

    init(directory: URL, open: @escaping Open) {
        self.directory = directory
        self.open = open
    }

    static func supports(_ original: SyncedLyricsStore.Original) -> Bool {
        guard (1...2_048).contains(original.lines.count), original.text.utf8.count <= 262_144 else { return false }
        var remaining = 262_144
        var candidate = false
        for line in original.lines {
            let bytes = line.text.utf8.count
            guard bytes <= remaining else { return false }
            remaining -= bytes
            if !candidate, bytes <= 1_024, line.text.unicodeScalars.contains(where: { $0.properties.isIdeographic }) {
                candidate = true
            }
        }
        return candidate
    }

    private func predict(_ control: String) -> [JapaneseReadingSuggestions.Prediction] {
        guard !Task.isCancelled, failure == nil else { return [] }
        let key = Data(control.utf8)
        if let rows = predictions[key] { return rows }
        do {
            if read == nil { read = try open(directory) }
            let rows = try read?(control) ?? []
            predictions[key] = rows
            return rows
        } catch {
            // The suggestion API is nonthrowing. Abort the entire job rather
            // than publishing a partial result or reporting an empty success.
            failure = error
            return []
        }
    }

    func run(_ original: SyncedLyricsStore.Original, alignment: SyncedLyricsStore.Alignment?) async throws -> Results {
        defer { read = nil; predictions.removeAll() }
        try Task.checkCancellation()
        let lines = original.lines
        guard Self.supports(original), Set(lines.map(\.sequence)).count == lines.count,
              alignment == nil || alignment?.lines.count == lines.count,
              let boundaries = Self.enhancedBoundaries(original) else { return [:] }

        let timing: [[NSRange]] = alignment?.lines.map { cue in
            cue?.words.map { NSRange(location: $0.location, length: $0.length) } ?? []
        } ?? []
        let suggestions = await JapaneseReadingSuggestions.suggestions(lines.map(\.text), timedWords: timing) { text in
            await self.predict(text)
        }
        try Task.checkCancellation()
        if let failure { throw failure }
        guard suggestions.count == lines.count else { return [:] }
        var results = Results()
        for (index, spans) in suggestions.enumerated() where !spans.isEmpty {
            try Task.checkCancellation()
            var allowed = spans
            if let cuts = boundaries[index] {
                var separateVocal = false
                allowed.removeAll { span in
                    let split = cuts.contains { $0 > span.source.location && $0 < NSMaxRange(span.source) }
                    if split && span.source != span.base { separateVocal = true }
                    return split
                }
                // The removed aside made the reader's control ambiguous. Keep
                // other confirmed glosses, but do not insert missing readings.
                if separateVocal { allowed.removeAll { $0.source == $0.base } }
            }
            if !allowed.isEmpty { results[lines[index].sequence] = allowed }
        }
        return results
    }

    /// The LRC parser strips enhanced word timestamps. Recover their boundaries
    /// as vetoes only, never as new timing. Reuse its ordering for repeated cues
    /// and fail closed if the marked parse doesn't round-trip to this document.
    private static func enhancedBoundaries(_ original: SyncedLyricsStore.Original) -> [Int: [Int]]? {
        let pattern = #/<\d{1,3}:\d{1,2}(?:\.\d{1,3})?>/#
        guard original.text.contains("<"), original.text.contains(pattern) else { return [:] }
        let marker = "\u{E000}"
        guard !original.text.contains(marker) else { return nil }
        let marked = LRCParser.lines(from: original.text.replacing(pattern, with: marker)).lines
        guard marked.count == original.lines.count else { return nil }
        var boundaries = [Int: [Int]]()
        var remaining = 1_048_576
        for (index, line) in marked.enumerated() {
            guard !Task.isCancelled, line.text.utf8.count <= remaining else { return nil }
            remaining -= line.text.utf8.count
            let source = original.lines[index]
            guard line.time == source.time, line.sequence == source.sequence else { return nil }
            guard line.text.contains(marker) else {
                guard line == source else { return nil }
                continue
            }
            let parts = line.text.components(separatedBy: marker)
            let stripped = parts.joined()
            guard stripped.trimmingCharacters(in: .whitespacesAndNewlines).utf8.elementsEqual(source.text.utf8)
            else { return nil }
            var offset = -stripped.prefix(while: \.isWhitespace).utf16.count
            for part in parts.dropLast() {
                offset += part.utf16.count
                if offset > 0, offset < source.text.utf16.count { boundaries[index, default: []].append(offset) }
            }
        }
        return boundaries
    }
}
