#if DEBUG && targetEnvironment(simulator)
import Foundation
import SwiftUI
import UIKit

/// An isolated playback fixture, not an inference test. Only the first launch
/// makes a recording and a Saved record. No model, provider or account.
struct DebugOfflineLyricsSample: Sendable {
    private typealias Store = SyncedLyricsStore
    private enum Phase: String, Sendable { case seed, reopen, replace, reclaim }
    private let phase: Phase
    let root: URL

    @MainActor static let launch: Self? = {
        let env = ProcessInfo.processInfo.environment
        guard env["WHARF_SAMPLE_PLAYLIST"] == "lyrics-offline" else { return nil }
        guard UIDevice.current.userInterfaceIdiom == .phone,
              let key = env["WHARF_SAMPLE_SYNC_ROOT"], let id = UUID(uuidString: key), key == id.uuidString,
              env["WHARF_SAMPLE_PLAYLIST_ROOT"] == key,
              let phase = env["WHARF_SAMPLE_SYNC_PHASE"].flatMap(Phase.init(rawValue:)) else {
            preconditionFailure("Expected the isolated iPhone sample")
        }
        return Self(phase: phase, root: URL.applicationSupportDirectory
            .appending(path: "WharfSyncQA/\(id.uuidString)", directoryHint: .isDirectory))
    }()

    var showsSettings: Bool { phase == .reclaim }

    @MainActor func open(viewer: ViewerCenter) async throws {
        let model = viewer.model
        guard model.connections.isEmpty, model.pickedFolders.isEmpty, !LyricsPreferences.shared.lookUpOnline,
              model.localRoot == root.appendingPathComponent("Files", isDirectory: true) else { throw CancellationError() }
        let files = model.localRoot
        if showsSettings {
            guard let pin = LyricModelPin.current else { throw CancellationError() }
            let broken = root.appending(path: "WharfLyricModel/current", directoryHint: .isDirectory)
                .appending(path: pin.version, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
            try Data([1]).write(to: broken.appending(path: "tensors.bin"), options: .withoutOverwriting)
            return
        }
        if phase == .replace {
            guard !FileManager.default.fileExists(atPath: root.appending(path: "WharfLyricModel").path) else {
                throw CancellationError()
            }
            try await verifyRename(model, in: files)
        }
        try await prepare(in: files)
        try Task.checkCancellation()
        if phase == .reopen {
            // No replacement of missing data and no fresh folder open as a fallback.
            let history = model.mediaHistory
            await history.waitForPersistence()
            let entries = history.entries
            guard entries.count == 1, entries[0].file.path == Self.file.path, entries[0].kind == .music else {
                throw CancellationError()
            }
            try await viewer.openHistory(entries, at: 0)
        } else {
            guard let version = HistoryFile.version(Self.file, root: files) else { throw CancellationError() }
            let item = EngineItem(name: Self.file.name, path: Self.file.path, isDir: false, size: version.size, hasSize: true)
            viewer.open(item, location: .local, directory: "", siblings: [item])
        }
        guard viewer.surface == .nowPlaying else { throw CancellationError() }
    }

    private static let file = FileRef(location: .local, directory: "", name: "Harbor.wav", size: nil)

    // Exercise the same app and engine entry point as Files → Rename. Verify
    // a nondefault timing choice in both directions before testing replacement.
    @MainActor private func verifyRename(_ model: AppModel, in files: URL) async throws {
        let shelf = LyricsCoordinator.shelf
        let old = Self.file.name, new = "Evening Walk.wav", temporary = "Temporary name"
        func recording(_ name: String) throws -> Store.Recording {
            guard let stamp = Self.version(in: files, name: name) else { throw CancellationError() }
            return Store.Recording(scope: Store.localScope, id: name, version: stamp,
                                   currentVersion: { Self.version(in: files, name: name) })
        }
        let first = try recording(old)
        guard let saved = try await shelf.load(first), saved.useSyncedTiming else { throw CancellationError() }
        try await shelf.setUseSyncedTiming(false, for: first, matching: saved.original)
        for (from, to) in [(old, temporary), (temporary, new), (new, old)] {
            try await model.mutate(op: "rename", location: .local, path: from, newPath: to)
            // A name without its extension is intentionally not playable.
            // Require the unchanged save as soon as the audio suffix returns.
            if to == temporary { continue }
            let renamed = try recording(to)
            guard let moved = try await shelf.load(renamed), !moved.useSyncedTiming,
                  saved.original == moved.original, saved.alignment == moved.alignment,
                  saved.producer == moved.producer else { throw CancellationError() }
        }
        // One other song with an independent save. Only successful Delete can retire it.
        let fm = FileManager.default
        let records = root.appending(path: "WharfSyncedLyrics", directoryHint: .isDirectory)
        func keys() throws -> [String] { try fm.contentsOfDirectory(atPath: records.path).filter { !$0.hasPrefix(".") } }
        let retained = try keys()
        guard retained.count == 1 else { throw CancellationError() }
        let disposable = "Another.wav"
        try fm.copyItem(at: files.appending(path: old), to: files.appending(path: disposable))
        let second = try recording(disposable)
        try await shelf.synchronize(second, original: saved.original, producer: saved.producer,
                                    currentOriginal: { saved.original }) { saved.alignment }
        guard try keys().count == 2 else { throw CancellationError() }
        try await model.mutate(op: "delete", location: .local, path: disposable)
        guard try keys() == retained, !fm.fileExists(atPath: files.appending(path: disposable).path),
              let surviving = try await shelf.load(recording(old)), !surviving.useSyncedTiming,
              surviving.alignment == saved.alignment else { throw CancellationError() }

        // Replace the original via the real, approved, app-owned transfer route.
        let target = TransferTarget(location: .local, directory: "", name: old)
        let source = "Short take.wav"
        try DebugPlaylistSample.writeTone(to: files.appending(path: source), seconds: 15, frequency: 494)
        guard let approval = model.replacement(for: target) else { throw CancellationError() }
        try await model.startTransfer(action: "copy", name: source, source: .local, sourceDirectory: "",
            destination: .local, destinationDirectory: "", replace: true, destinationName: old, approval: approval)
        for _ in 0..<100 {
            await model.refreshTransfers()
            if !model.hasPolledTransfers { break }
            try await Task.sleep(for: .milliseconds(80))
        }
        guard model.transfers.count == 1, model.transfers.first?.state == "completed", try keys().isEmpty,
              try await shelf.load(recording(old)) == nil else { throw CancellationError() }
    }

    private static func version(in files: URL, name: String = "Harbor.wav") -> Store.Version? {
        let target = FileRef(location: .local, directory: "", name: name, size: nil)
        guard let found = HistoryFile.version(target, root: files) else { return nil }
        let stamp = found.identity
        return .local(device: stamp.device, inode: stamp.inode, size: found.size,
                      changedSeconds: stamp.changedSeconds, changedNanoseconds: stamp.changedNanoseconds,
                      modifiedSeconds: found.modifiedSeconds, modifiedNanoseconds: found.modifiedNanoseconds)
    }

    private static func original(at url: URL) throws -> Store.Original {
        let raw = try String(contentsOf: url, encoding: .utf8)
        let lines = LRCParser.lines(from: raw).lines.map { Store.Line(sequence: $0.sequence, text: $0.text, time: $0.time) }
        return .init(source: .sidecar, text: raw, lines: lines)
    }

    @concurrent private func prepare(in files: URL) async throws {
        let audio = files.appending(path: Self.file.name)
        let sidecar = files.appending(path: "Harbor.lrc")
        let manager = FileManager.default
        switch phase {
        case .seed:
            guard !manager.fileExists(atPath: audio.path) else { throw CancellationError() }
            // Same synthetic, untagged PCM generator as the local Files checks.
            try DebugPlaylistSample.writeTone(to: audio, seconds: 45, frequency: 392)
            guard let version = Self.version(in: files) else { throw CancellationError() }
            let recording = Store.Recording(scope: "wharf-local-v1", id: Self.file.path, version: version,
                                            currentVersion: { Self.version(in: files) })
            let text = "[00:04.00]｜宇宙《そら》 宇宙\n[00:36.00]夜（ああ）"
            try Data(text.utf8).write(to: sidecar, options: .withoutOverwriting)
            let original = try Self.original(at: sidecar)
            let store = Store(applicationSupport: root)
            // Hand-authored intervals for seek/restore QA only. Raw UTF-16
            // offsets address the two bases, not the reading. The unresolved
            // parenthetical has no inferred words and keeps its original cue.
            try await store.synchronize(recording, original: original,
                producer: .init(modelVersion: "manual-timing-fixture", algorithmVersion: 1),
                currentOriginal: { try? Self.original(at: sidecar) }) {
                .init(duration: 45, lines: [
                    .init(start: 8, end: 32, words: [
                        .init(location: 1, length: 2, start: 8, end: 18),
                        .init(location: 8, length: 2, start: 21, end: 32)
                    ]), nil
                ])
            }
            // Only remove our temporary synthetic source. Even the first open
            // must use the real player's saved-record resolver, not this task.
            try manager.removeItem(at: sidecar)
        case .reopen, .replace, .reclaim:
            break
        }
        guard !LyricsSidecar.candidates(for: Self.file.name).contains(where: {
            manager.fileExists(atPath: files.appending(path: $0).path)
        }) else { throw CancellationError() }
    }
}

/// A real ViewerCenter without Home, external connections or inbox processing.
struct DebugOfflineLyricsRoot: View {
    let sample: DebugOfflineLyricsSample
    @EnvironmentObject private var viewer: ViewerCenter
    @State private var started = false

    @State private var settings = false
    var body: some View {
        Group {
            if settings { SettingsView() }
            else { Color.clear.viewerRoot() }
        }.tint(WharfColor.accent).preferredColorScheme(.light).task {
            guard !started else { return }
            started = true
            do { try await sample.open(viewer: viewer); settings = sample.showsSettings }
            catch { preconditionFailure("Isolated playback fixture unavailable") }
        }
    }
}
#endif
