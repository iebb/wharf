import AVFoundation
import CryptoKit
import Darwin
import Foundation

/// No URL, server name, account name or login is sent to the writer. It can
/// observe only a pre-existing playback session and the one empty file we own.
private enum MusicCaptureBridge {
    struct Progress: Decodable, Sendable {
        enum State: String, Decodable, Sendable { case pending, complete, failed }
        let state: State
        let bytes: Int64
        let digest: String?

        #if DEBUG && targetEnvironment(simulator)
        struct Rejection: Decodable, Sendable {
            let reason: String
            let reads: Int
            let clean: Int
        }
        let rejection: Rejection?

        func reportRejection(connection: UUID) {
            enum Code: String {
                case proofnoeof, proofbody, proofclose, proofabort, proofopen, proofvalidator
                case proofpressure, proofsealed, proofdisk, proofdigest
            }
            guard let rejection, let code = Code(rawValue: rejection.reason),
                  (0...4096).contains(rejection.reads), (0...rejection.reads).contains(rejection.clean) else { return }
            let env = ProcessInfo.processInfo.environment
            guard env["WHARF_REPLAY_PHASE"] == "capture",
                  let run = env["WHARF_REPLAY_RUN"], UUID(uuidString: run) == connection,
                  let device = env["SIMULATOR_UDID"], device.uppercased() == env["WHARF_REPLAY_DEVICE"]?.uppercased() else { return }
            // Only fixed codes and bounded counts: admitted GETs, clean closes, unique staged bytes.
            print("WHARF_REPLAY_STEP \(code.rawValue)")
            print("WHARF_REPLAY_PROOF \(rejection.reads) \(rejection.clean) \(bytes)")
        }
        #endif
    }

    static func attach(session: String, fd: Int32, size: Int64) -> Bool {
        // Ownership passes even on rejection. Begin never reads the network.
        session.withCString { WharfMusicCaptureBegin($0, fd, size) == 1 }
    }

    @concurrent static func poll(session: String) async -> Progress? {
        guard let raw = session.withCString({ WharfMusicCapturePoll($0) }) else { return nil }
        defer { WharfFree(raw) }
        return try? JSONDecoder().decode(Progress.self, from: Data(bytes: raw, count: strlen(raw)))
    }

    @concurrent static func commit(session: String) async -> Bool {
        session.withCString { WharfMusicCaptureCommit($0) == 1 }
    }

    @concurrent static func end(session: String) async {
        session.withCString { WharfMusicCaptureEnd($0) }
    }
}

/// Verify a staged copy off the main actor, and recheck on explicit offline
/// replay. The bytes the user chose must still be present after a relaunch.
enum MusicPayload {
    @concurrent static func matches(url: URL, size: Int64, digest: String) async -> Bool {
        guard size > 0, digest.utf8.count == 64, !Task.isCancelled else { return false }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return false }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_size == size, info.st_nlink == 1, info.st_uid == geteuid() else { return false }
        var hash = SHA256()
        var remaining = size
        var buffer = [UInt8](repeating: 0, count: 128 * 1024)
        while remaining > 0, !Task.isCancelled {
            let n = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(descriptor, raw.baseAddress!, min(raw.count, Int(remaining)))
            }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { return false }
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0.prefix(n))) }
            remaining -= Int64(n)
        }
        var check = stat()
        guard remaining == 0, !Task.isCancelled, lstat(url.path, &check) == 0,
              check.st_dev == info.st_dev, check.st_ino == info.st_ino, check.st_size == info.st_size,
              check.st_nlink == 1, check.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
              check.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else { return false }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == digest
    }

    @concurrent static func inspectAudio(at url: URL, observed: SongMetadata?) async -> CachedMusicInfo? {
        guard url.isFileURL, !Task.isCancelled else { return nil }
        let asset = AVURLAsset(url: url, options: [
            AVURLAssetReferenceRestrictionsKey: NSNumber(value: AVAssetReferenceRestrictions.forbidAll.rawValue)
        ])
        do {
            let (playable, protected, time) = try await asset.load(.isPlayable, .hasProtectedContent, .duration)
            guard playable, !protected, time.isNumeric, time.seconds > 0,
                  try await asset.loadTracks(withMediaType: .video).isEmpty,
                  !(try await asset.loadTracks(withMediaType: .audio)).isEmpty, !Task.isCancelled else { return nil }
            // Bounded, local only, once per finished snapshot. Keep these
            // tags with the same atomic index instead of the folder cache.
            let source = BoundedSource(LocalFileSource(url: url))
            let tags = try? await MediaHeaderReader.audio(source, fileExtension: url.pathExtension)
            guard !Task.isCancelled else { return nil }
            return CachedMusicInfo.make(tags: tags, observed: observed, duration: time.seconds)
        } catch { return nil }
    }
}

/// One opportunity to keep a recording. Reservation races normal stream-open:
/// an unready stage loses; it never holds up AVPlayer or issues a second GET.
@MainActor
final class PlayedMusicCapture {
    private weak var model: AppModel?
    private let store: OfflinePlaybackStore
    private let recording: FileRef
    let connection: UUID
    private let revision: UUID?
    private let expected: Int64
    private let generation: UUID
    private var owner: String?
    private var reservation: OfflinePlaybackReservation?
    private var descriptor: Int32?
    private var worker: Task<Void, Never>?
    private var stopped = false
    private var didPlay = false
    private var observed: SongMetadata?
    private var awaitingArtwork = false

    // The replay harness can report only fixed markers. Never log a session,
    // URL, owner, payload, digest or error, even on a disposable simulator.
    private enum ReplayStep {
        case ineligible, ownerFailed, reserveFailed, reserveMissed, sizeChanged, fenced
        case attachFailed, attached, cancelled, pollInvalid, pollFailed, played, collected
        case inspectFailed, digestFailed, commitFailed, ownerChanged, storeFailed, stored

        func report() {
            #if DEBUG && targetEnvironment(simulator)
            guard ProcessInfo.processInfo.environment["WHARF_REPLAY_PHASE"] != nil else { return }
            switch self {
            case .ineligible: print("WHARF_REPLAY_STEP ineligible")
            case .ownerFailed: print("WHARF_REPLAY_STEP ownerfailed")
            case .reserveFailed: print("WHARF_REPLAY_STEP reservefailed")
            case .reserveMissed: print("WHARF_REPLAY_STEP reservemissed")
            case .sizeChanged: print("WHARF_REPLAY_STEP sizechanged")
            case .fenced: print("WHARF_REPLAY_STEP fenced")
            case .attachFailed: print("WHARF_REPLAY_STEP attachfailed")
            case .attached: print("WHARF_REPLAY_STEP attached")
            case .cancelled: print("WHARF_REPLAY_STEP cancelled")
            case .pollInvalid: print("WHARF_REPLAY_STEP pollinvalid")
            case .pollFailed: print("WHARF_REPLAY_STEP pollfailed")
            case .played: print("WHARF_REPLAY_STEP played")
            case .collected: print("WHARF_REPLAY_STEP collected")
            case .inspectFailed: print("WHARF_REPLAY_STEP inspectfailed")
            case .digestFailed: print("WHARF_REPLAY_STEP digestfailed")
            case .commitFailed: print("WHARF_REPLAY_STEP commitfailed")
            case .ownerChanged: print("WHARF_REPLAY_STEP ownerchanged")
            case .storeFailed: print("WHARF_REPLAY_STEP storefailed")
            case .stored: print("WHARF_REPLAY_STEP stored")
            }
            #endif
        }
    }

    init?(model: AppModel, file: FileRef, spec: EngineSpec) {
        guard PlayedMusicPolicy.available, PlayedMusicPolicy.accepts(file, spec),
              let bytes = file.size, case .connection(let id) = file.location,
              model.connections.contains(where: { $0.id == id && $0.service == .webdav }),
              model.offlinePlayback.limitBytes >= bytes else { ReplayStep.ineligible.report(); return nil }
        self.model = model
        self.store = model.offlinePlayback
        self.connection = id
        self.recording = file
        self.revision = model.placeRevisions[file.location]
        self.expected = bytes
        self.generation = model.offlinePlayback.captureGeneration
        model.musicCapture?.stop()
        model.musicCapture = self
        Task(priority: .utility) { [weak self] in
            for attempt in 0...2 {
                guard let self, !self.stopped else { return }
                if self.reserve() { return }
                if attempt < 2 { try? await Task.sleep(for: .milliseconds(35)) }
            }
        }
    }

    private func reserve() -> Bool {
        guard !stopped, generation == store.captureGeneration, let model, model.musicCapture === self,
              model.placeRevisions[recording.location] == revision else { ReplayStep.fenced.report(); return true }
        guard let prefix = model.musicOwner(connection, create: true, refresh: true) else {
            ReplayStep.ownerFailed.report()
            return true
        }
        let scope = PlayedMusicPolicy.scope(owner: prefix, file: recording)
        let suffix = (recording.name as NSString).pathExtension.lowercased()
        do {
            let ticket = try store.begin(name: recording.name, mediaKind: .audio, scope: scope,
                                        revision: PlayedMusicPolicy.fingerprint([UUID().uuidString]),
                                        expectedBytes: expected, diskHeadroom: PlayedMusicPolicy.headroom,
                                        stageExtension: suffix)
            reservation = ticket
            owner = prefix
            descriptor = try store.openCaptureFile(ticket)
            return true
        } catch OfflinePlaybackStoreError.busy { return false }
        catch { ReplayStep.reserveFailed.report(); stop(); return true }
    }

    func attach(_ stream: StreamSession) {
        guard !stopped else { stop(); return }
        guard let ticket = reservation, let fd = descriptor else { ReplayStep.reserveMissed.report(); stop(); return }
        guard stream.size == expected else { ReplayStep.sizeChanged.report(); stop(); return }
        guard store.isAdmitted(ticket.id), model?.musicCapture === self else { ReplayStep.fenced.report(); stop(); return }
        descriptor = nil
        guard MusicCaptureBridge.attach(session: stream.id, fd: fd, size: expected) else {
            ReplayStep.attachFailed.report()
            stop()
            return
        }
        ReplayStep.attached.report()
        worker = Task(priority: .utility) { [self] in
            // Close even after a cancelled task or a destroyed player; a stage
            // is never removed while the worker could still be writing to it.
            let digest = await collect(stream.id, ticket: ticket)
            if let digest, !Task.isCancelled { await publish(digest, ticket: ticket, session: stream.id) }
            await MusicCaptureBridge.end(session: stream.id)
            store.abort(ticket.id)
            worker = nil
            reservation = nil
            stop()
        }
    }

    func observe(_ metadata: SongMetadata, awaitingArtwork: Bool) {
        guard !stopped, !didPlay, observed == nil else { return }
        observed = metadata
        self.awaitingArtwork = awaitingArtwork
    }

    // Only the original item's single native read can fill this slot.
    // A failed read resolves it too. Never change the frozen text tags.
    func finishObservedArtwork(_ data: Data?) {
        guard !stopped, awaitingArtwork else { return }
        observed?.artwork = data
        awaitingArtwork = false
    }

    func playing() {
        if !stopped, !didPlay { ReplayStep.played.report() }
        didPlay = true
    }

    func checkAuthorization(_ owners: Set<String>) {
        if let owner, !owners.contains(owner) { stop() }
    }

    func stop() {
        if !stopped, worker != nil { ReplayStep.cancelled.report() }
        stopped = true
        observed = nil
        if model?.musicCapture === self { model?.musicCapture = nil }
        if let descriptor { Darwin.close(descriptor); self.descriptor = nil }
        guard let ticket = reservation else { return }
        if let worker {
            store.cancel(ticket.id)
            worker.cancel()
        } else {
            store.abort(ticket.id)
            reservation = nil
        }
    }

    private func collect(_ session: String, ticket: OfflinePlaybackReservation) async -> String? {
        while !Task.isCancelled, !stopped, store.isAdmitted(ticket.id) {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return nil }
            guard let progress = await MusicCaptureBridge.poll(session: session) else { ReplayStep.pollInvalid.report(); return nil }
            guard !Task.isCancelled, store.isAdmitted(ticket.id) else { ReplayStep.fenced.report(); return nil }
            guard (0...expected).contains(progress.bytes) else { ReplayStep.pollInvalid.report(); return nil }
            store.reportWritten(progress.bytes, for: ticket.id)
            switch progress.state {
            case .failed:
                ReplayStep.pollFailed.report()
                #if DEBUG && targetEnvironment(simulator)
                progress.reportRejection(connection: connection)
                #endif
                return nil
            case .pending: continue
            case .complete:
                guard progress.bytes == expected, let digest = progress.digest else { ReplayStep.pollInvalid.report(); return nil }
                // Startup probes may have opened or buffered the entire song.
                // Nothing is admitted until this very item actually played.
                // The writer alone waits for the existing thumbnail fallback;
                // playback never waits for this writer or issues a second read.
                if didPlay && !awaitingArtwork { ReplayStep.collected.report(); return digest }
            }
        }
        ReplayStep.fenced.report()
        return nil
    }

    private func publish(_ digest: String, ticket: OfflinePlaybackReservation, session: String) async {
        guard store.isAdmitted(ticket.id), didPlay, !stopped else { ReplayStep.fenced.report(); return }
        guard let info = await MusicPayload.inspectAudio(at: ticket.file, observed: observed) else {
            ReplayStep.inspectFailed.report()
            return
        }
        guard await MusicPayload.matches(url: ticket.file, size: expected, digest: digest) else {
            ReplayStep.digestFailed.report()
            return
        }
        guard !Task.isCancelled, !stopped, store.isAdmitted(ticket.id) else { ReplayStep.fenced.report(); return }
        guard await MusicCaptureBridge.commit(session: session) else { ReplayStep.commitFailed.report(); return }
        guard !Task.isCancelled, !stopped, store.isAdmitted(ticket.id) else { ReplayStep.fenced.report(); return }
        guard let model, model.musicCapture === self, let owner,
              model.placeRevisions[recording.location] == revision,
              model.musicOwner(connection, refresh: true) == owner else { ReplayStep.ownerChanged.report(); return }
        // The store accounts for superseded snapshots before selecting LRU
        // victims, even if a prior index claims the same digest.
        do {
            _ = try store.finish(ticket.id, verifiedBytes: expected, contentDigest: digest, musicInfo: info)
            ReplayStep.stored.report()
        } catch { ReplayStep.storeFailed.report() }
    }
}
