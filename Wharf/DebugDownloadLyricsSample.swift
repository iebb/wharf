#if DEBUG && targetEnvironment(simulator)
import Combine
import CryptoKit
import Foundation
import SwiftUI
import UIKit

/// A single synthetic recording in a fresh app container. No QA calls to
/// install, cancel, remove, align, save, seek, or synthesize a player state.
@MainActor final class DebugDownloadLyricsSample {
    private enum Phase: String { case exercise, manage, reopen }
    private struct Reference: Decodable { let starts: [Double]; let duration: Double }
    private typealias Store = SyncedLyricsStore
    private static let file = FileRef(location: .local, directory: "", name: "Harbor.wav", size: nil)
    private static let lines = ["Blue boats cross the bay.", "Wait for the green light.",
                                "Blue boats cross the bay.", "Then take the last train home."]
    private var modelRoot: URL { root.appending(path: "WharfLyricModel", directoryHint: .isDirectory) }

    static let launch: DebugDownloadLyricsSample? = {
        #if WHARF_LYRICS_DOWNLOAD_QA
        let env = ProcessInfo.processInfo.environment
        guard env["WHARF_SAMPLE_PLAYLIST"] == "lyrics-download" else { return nil }
        guard UIDevice.current.userInterfaceIdiom == .phone,
              let raw = env["WHARF_SAMPLE_SYNC_ROOT"], let id = UUID(uuidString: raw), id.uuidString == raw,
              env["WHARF_SAMPLE_PLAYLIST_ROOT"] == raw,
              let phase = env["WHARF_SAMPLE_SYNC_PHASE"].flatMap(Phase.init(rawValue:)),
              let pin = LyricModelPin.current,
              pin.url.absoluteString.hasPrefix("https://github.com/iebb/wharf-models/releases/download/"),
              pin.bytes > 0, pin.files.count == 11,
              let speech = Bundle.main.url(forResource: "WharfQASpeech", withExtension: "wav"),
              let truth = Bundle.main.url(forResource: "WharfQAReference", withExtension: "json"),
              let reference = try? JSONDecoder().decode(Reference.self, from: Data(contentsOf: truth)),
              reference.starts.count == lines.count else { preconditionFailure("Expected the controlled iPhone fixture") }
        return DebugDownloadLyricsSample(id: id, phase: phase, speech: speech, reference: reference, pin: pin)
        #else
        return nil
        #endif
    }()

    let root: URL
    private let phase: Phase
    private let speech: URL
    private let reference: Reference
    private let pin: LyricModelStore.Manifest
    private var subscriptions = Set<AnyCancellable>()
    private var attempts = 0
    private var previous = LyricModelController.Phase.idle
    private var cancelledPartial = false
    private var verified = false
    private var analyzing = false
    private var proof: URL { root.appending(path: "VerifiedAlignment") }

    private init(id: UUID, phase: Phase, speech: URL, reference: Reference, pin: LyricModelStore.Manifest) {
        root = URL.applicationSupportDirectory.appending(path: "WharfSyncQA/\(id.uuidString)", directoryHint: .isDirectory)
        self.phase = phase
        self.speech = speech
        self.reference = reference
        self.pin = pin
    }

    // Return true only when the real Settings view can check the installed
    // files on a fresh launch. Never perform the removal in the fixture.
    func open(viewer: ViewerCenter) async throws -> Bool {
        let model = viewer.model, files = model.localRoot
        let fm = FileManager.default
        let audio = files.appending(path: Self.file.name), sidecar = files.appending(path: "Harbor.lrc")
        let text = Data(Self.lines.joined(separator: "\n").utf8)
        guard model.connections.isEmpty, model.pickedFolders.isEmpty, !LyricsPreferences.shared.lookUpOnline,
              files == root.appendingPathComponent("Files", isDirectory: true) else { throw CancellationError() }
        observe(viewer.playback.lyrics)
        if phase == .exercise {
            guard !fm.fileExists(atPath: self.modelRoot.path), !fm.fileExists(atPath: proof.path) else { throw CancellationError() }
            try fm.copyItem(at: speech, to: audio)
            try text.write(to: sidecar, options: .withoutOverwriting)
            guard let version = HistoryFile.version(Self.file, root: files) else { throw CancellationError() }
            let item = EngineItem(name: Self.file.name, path: Self.file.path, isDir: false, size: version.size, hasSize: true)
            viewer.open(item, location: .local, directory: "", siblings: [item])
        } else {
            guard fm.contentsEqual(atPath: speech.path, andPath: audio.path), try Data(contentsOf: sidecar) == text,
                  !fm.fileExists(atPath: self.modelRoot.appending(path: "pending").path),
                  fm.fileExists(atPath: self.modelRoot.path) == (phase == .manage) else { throw CancellationError() }
            try await checkSaved(files: files)
            if phase == .manage { return true }
            // Remove just the test input, never the model or the app's save.
            // With no model, sidecar or online lookup only history + Saved can work.
            try fm.removeItem(at: sidecar)
            let history = model.mediaHistory
            await history.waitForPersistence()
            let entries = history.entries
            guard entries.count == 1, entries[0].file.path == Self.file.path, entries[0].kind == .music,
                  !LyricsSidecar.candidates(for: Self.file.name).contains(where: { fm.fileExists(atPath: files.appending(path: $0).path) })
            else { throw CancellationError() }
            try await viewer.openHistory(entries, at: 0, startOver: true)
        }
        guard viewer.surface == .nowPlaying else { throw CancellationError() }
        return false
    }

    // Observe the real controller synchronously, including transitions too short
    // for AX polling. Its positive progress comes only from completed file writes.
    private func observe(_ lyrics: LyricsCoordinator) {
        let controller = LyricModelController.shared
        precondition(controller.phase == .idle && !controller.busy)
        controller.$phase.dropFirst().sink { [weak self] next in
            guard let self else { return }
            if self.phase == .manage {
                precondition(next == .removing || next == .idle)
                return
            }
            precondition(self.phase == .exercise)
            let fm = FileManager.default
            let staged = self.modelRoot.appending(path: "pending")
            let installed = self.modelRoot.appending(path: "current")
            switch (self.previous, next) {
            case (.idle, .downloading(0)):
                self.attempts += 1
                precondition(self.attempts == 1 || (self.attempts == 2 && self.cancelledPartial))
                precondition(!controller.installed && lyrics.syncPhase == .preparing)
            case (.downloading(let old), .downloading(let count)):
                precondition(old < count && count < self.pin.bytes)
                if self.attempts == 1 && old == 0 {
                    let first = staged.appending(path: self.pin.version).appending(path: self.pin.files[0].name)
                    let size = try? first.resourceValues(forKeys: [.fileSizeKey]).fileSize
                    precondition((size ?? 0) > 0 && !fm.fileExists(atPath: installed.path))
                }
            case (.downloading(let count), .idle):
                // Not a cancellation at zero, during verification, or after
                // publication. The actual staging directory must be gone.
                precondition(self.attempts == 1 && count > 0 && count < self.pin.bytes)
                precondition(!controller.installed && controller.failure == nil && lyrics.syncPhase == .idle)
                precondition(!fm.fileExists(atPath: installed.path) && !fm.fileExists(atPath: staged.path))
                self.cancelledPartial = true
            case (.downloading(let count), .installing):
                precondition(self.attempts == 2 && count > 0 && self.cancelledPartial)
            case (.installing, .idle):
                precondition(controller.installed && controller.failure == nil && !fm.fileExists(atPath: staged.path))
                precondition(fm.fileExists(atPath: installed.appending(path: self.pin.version).path))
                self.verified = true
            default: preconditionFailure("Unexpected model transition")
            }
            self.previous = next
        }.store(in: &subscriptions)
        lyrics.$syncPhase.sink { [weak self] stage in
            guard let self else { return }
            switch stage {
            case .aligning:
                precondition(self.verified && controller.inUse && controller.installed)
                self.analyzing = true
            case .saved(let partial):
                guard self.analyzing, !partial, case .loaded(let track) = lyrics.state, let saved = track.savedSync,
                      let digest = try? self.digest(saved) else { preconditionFailure("Incomplete on-device alignment") }
                do { try digest.write(to: self.proof, options: .withoutOverwriting) }
                catch { preconditionFailure("Missing verification witness") }
            default: break
            }
        }.store(in: &subscriptions)
    }

    // Read, never seed, the store. Compare the actual measured boundaries to
    // independently generated onsets and check both occurrences and every word.
    private func digest(_ saved: Store.Saved) throws -> Data {
        guard saved.useSyncedTiming, saved.producer.modelVersion == pin.version,
              saved.original.source == .sidecar, saved.original.text == Self.lines.joined(separator: "\n"),
              saved.original.lines.map(\.text) == Self.lines, saved.original.lines.allSatisfy({ $0.time == nil }),
              abs(saved.alignment.duration - reference.duration) < 0.02, saved.alignment.lines.count == Self.lines.count
        else { throw CancellationError() }
        var end = 0.0
        for i in Self.lines.indices {
            guard let timing = saved.alignment.lines[i], abs(timing.start - reference.starts[i]) < 0.55,
                  timing.start > end, saved.highlight(at: (end + timing.start) / 2) == nil,
                  timing.words.count == Self.lines[i].split(separator: " ").count else { throw CancellationError() }
            for word in timing.words {
                let hit = saved.highlight(at: (word.start + word.end) / 2)
                guard hit?.sequence == saved.original.lines[i].sequence, hit?.word == word else { throw CancellationError() }
            }
            end = timing.end
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return Data(SHA256.hash(data: try encoder.encode(saved.alignment)))
    }

    private func checkSaved(files: URL) async throws {
        let file = Self.file
        guard let version = HistoryFile.version(file, root: files) else { throw CancellationError() }
        let id = version.identity
        let stamp = Store.Version.local(device: id.device, inode: id.inode, size: version.size,
            changedSeconds: id.changedSeconds, changedNanoseconds: id.changedNanoseconds,
            modifiedSeconds: version.modifiedSeconds, modifiedNanoseconds: version.modifiedNanoseconds)
        let recording = Store.Recording(scope: "wharf-local-v1", id: file.path, version: stamp,
                                        currentVersion: { HistoryFile.version(file, root: files) == version ? stamp : nil })
        guard let saved = try await Store(applicationSupport: root).load(recording),
              try digest(saved) == Data(contentsOf: proof) else { throw CancellationError() }
    }
}

struct DebugDownloadLyricsRoot: View {
    let sample: DebugDownloadLyricsSample
    @EnvironmentObject private var viewer: ViewerCenter
    @State private var started = false
    @State private var settings = false

    var body: some View {
        Group {
            if settings { SettingsView() }
            else { Color.clear.viewerRoot() }
        }
        .preferredColorScheme(.light).tint(WharfColor.accent)
        .task {
            guard !started else { return }
            started = true
            do { settings = try await sample.open(viewer: viewer) }
            catch { preconditionFailure("Isolated download fixture unavailable") }
        }
    }
}
#endif
