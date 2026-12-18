import AVFoundation
import CryptoKit
import Darwin
import Foundation
import Synchronization

/// Passive collection only observes a pre-existing playback session. The
/// optional new request requires a second, one-use permit from that session;
/// never rebuild its URL or follow a redirect in the app.
private enum MusicCaptureBridge {
    struct Progress: Decodable, Sendable {
        enum State: String, Decodable, Sendable { case pending, complete, failed }
        let state: State
        let bytes: Int64
        let digest: String?
        let interrupted: Bool?
        let busy: Bool?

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

    static func version(session: String, scope: String, expected: Int64) -> String? {
        guard let raw = session.withCString({ WharfMusicVersion($0) }) else { return nil }
        defer { WharfFree(raw) }
        guard strlen(raw) == 64, let digest = String(validatingCString: raw),
              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return PlayedMusicPolicy.fingerprint([scope, String(expected), digest])
    }

    static func claim(session: String, spec: EngineSpec) -> MusicWiFiRequest? {
        let auth = "Basic " + Data((spec.user + ":" + spec.pass).utf8).base64EncodedString()
        guard let raw = session.withCString({ id in auth.withCString { WharfMusicRefillClaim(id, $0) } }) else { return nil }
        defer { WharfFree(raw) }
        let count = strlen(raw)
        guard (1...65536).contains(count) else { return nil }
        return try? JSONDecoder().decode(MusicWiFiRequest.self, from: Data(bytes: raw, count: count))
    }

    static func valid(_ session: String) -> Bool {
        session.withCString { WharfMusicRefillValid($0) == 1 }
    }

    static func validate(_ headers: Data, session: String) -> Bool {
        guard (1...32768).contains(headers.count) else { return false }
        return session.withCString { id in
            headers.withUnsafeBytes { raw in WharfMusicRefillHeaders(id, raw.baseAddress, Int32(raw.count)) == 1 }
        }
    }

    static func checkChunk(_ bytes: Data, session: String) -> Bool {
        guard (1...65536).contains(bytes.count) else { return false }
        return session.withCString { id in
            bytes.withUnsafeBytes { raw in WharfMusicRefillChunk(id, raw.baseAddress, Int32(raw.count)) == 1 }
        }
    }

    static func commitRefill(_ session: String) -> Bool {
        session.withCString { WharfMusicRefillCommit($0) == 1 }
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

// Captured by both a concurrent callback and an actor-bound observer.
private final class MusicTransferProgress: Sendable {
    let bytes = Mutex<Int64>(0)
}

#if DEBUG && targetEnvironment(simulator)
/// Only WiFiReplayTests binds this around a live fixture play. The load task
/// inherits it; the capture keeps that same observer across KVO and teardown.
@MainActor
final class WiFiReplayEvidence {
    @TaskLocal static var active: WiFiReplayEvidence?

    struct Occurrence: Encodable {
        let firstMS: Int
        let order: Int // Break ties between stages in the same millisecond.
        var count = 0
        var losses = 0
    }

    struct Summary: Encodable {
        let startMS: Int64
        var firstMiss: String?
        var firstLoss: String?
        var events: [String: Occurrence] = [:]
        var wallMS = 0
        var mediaMS = 0
    }

    private let origin = ProcessInfo.processInfo.systemUptime
    private var best = 0.0
    private var hasCredit = false
    private(set) var summary: Summary

    init(start: Double) { summary = Summary(startMS: Int64(start * 1000)) }

    private func ms(_ seconds: Double) -> Int {
        seconds.isFinite ? Int(min(240_000, max(0, seconds * 1000))) : 0
    }

    // One counter and one timestamp per fixed category, never a sample log.
    func mark(_ name: StaticString) {
        let key = name.description
        var item = summary.events[key] ?? Occurrence(firstMS: ms(ProcessInfo.processInfo.systemUptime - origin),
                                                     order: summary.events.count)
        item.count = min(item.count + 1, 4096)
        summary.events[key] = item
    }

    func miss(_ reason: StaticString, reset: Bool = false) {
        mark(reason)
        if summary.firstMiss == nil { summary.firstMiss = reason.description }
        // Count a lost window only once. A transport reset can also surface
        // as an epoch change and be followed by many missing-progress polls.
        if reset, hasCredit {
            if summary.firstLoss == nil { summary.firstLoss = reason.description }
            summary.events[reason.description]?.losses += 1
            hasCredit = false
        }
    }

    func sample(_ clock: MusicRefillClock, ready: Bool, busy: Bool, artwork: Bool) {
        mark("sample")
        switch clock.lastReset {
        case "invalid": miss("invalid", reset: true)
        case "gap": miss("gap", reset: true)
        case "rate": miss("rate", reset: true)
        case "stall": miss("stall", reset: true)
        case "drift": miss("drift", reset: true)
        case "jump": miss("jump", reset: true)
        default: break
        }
        hasCredit = clock.creditedSeconds > 0
        if clock.creditedSeconds > best {
            best = clock.creditedSeconds
            summary.wallMS = ms(best)
            summary.mediaMS = ms(clock.mediaSeconds)
        }
        if ready {
            mark("ready")
            if busy { miss("busy") }
            if artwork { miss("artwork") }
        }
    }
}
#endif

/// One opportunity to keep a recording. Reservation races normal stream-open:
/// an unready stage loses. Only an authenticated interruption can become a
/// single extra transfer; the player never waits for it.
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
    private var awaitingReservation = true
    private var reservation: OfflinePlaybackReservation?
    private var descriptor: Int32?
    private var worker: Task<Void, Never>?
    private var stopped = false
    private var didPlay = false
    private var observed: SongMetadata?
    private var awaitingArtwork = false
    private var clock = MusicRefillClock()
    private let epoch = MusicPlaybackEpoch()
    private var window: UUID?
    private var playObservation: NSKeyValueObservation?
    private var refillDisabled = false
    private var interrupted = false
    private var claimed = false
    private var version: String?
    private var progress: (@MainActor () -> (Double, Double)?)?
    private var liveAsset: AVURLAsset?
    #if DEBUG && targetEnvironment(simulator)
    var musicTestLoopbackPort: UInt16?
    var musicTestEvent: ((String) -> Void)?
    private let evidence = WiFiReplayEvidence.active
    #endif

    private func event(_ name: StaticString, rejected: Bool = false) {
        #if DEBUG && targetEnvironment(simulator)
        if rejected { evidence?.miss(name) } else { evidence?.mark(name) }
        musicTestEvent?(name.description)
        #endif
    }

    // No per-poll logging or injected callbacks between the permission checks.
    private func mark(_ name: StaticString) {
        #if DEBUG && targetEnvironment(simulator)
        evidence?.mark(name)
        #endif
    }

    private func miss(_ reason: StaticString) {
        #if DEBUG && targetEnvironment(simulator)
        evidence?.miss(reason)
        #endif
    }

    func bindRefill(asset: AVURLAsset, player: AVPlayer, sample: @escaping @MainActor () -> (Double, Double)?) {
        guard !stopped, !refillDisabled else { return }
        liveAsset = asset
        playObservation = player.observe(\.timeControlStatus, options: [.new]) { [epoch] _, change in
            if change.newValue != .playing { epoch.interrupt() }
        }
        progress = sample
    }

    func interruptRefill() {
        epoch.interrupt()
        #if DEBUG && targetEnvironment(simulator)
        if !stopped, window != nil { evidence?.miss("transport", reset: true) }
        #endif
        clock.reset()
        if claimed { stop() }
    }

    func disableRefill() {
        if !stopped { miss("disabled") }
        refillDisabled = true
        interruptRefill()
        if interrupted && !stopped { stop() }
    }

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
              model.offlinePlayback.limitBytes >= bytes else {
            #if DEBUG && targetEnvironment(simulator)
            WiFiReplayEvidence.active?.mark("ineligible")
            #endif
            ReplayStep.ineligible.report(); return nil
        }
        self.model = model
        self.store = model.offlinePlayback
        self.connection = id
        self.recording = file
        self.revision = model.placeRevisions[file.location]
        self.expected = bytes
        self.generation = model.offlinePlayback.captureGeneration
        model.musicCapture?.stop()
        model.musicCapture = self
        Task(priority: .utility) { [weak self] in self?.reserve() }
    }

    // Stream open, prior writer teardown and attach share this main-actor
    // gate. Only a busy store leaves the initial reservation pending.
    private func reserve() {
        guard !stopped, awaitingReservation else { return }
        awaitingReservation = false
        guard generation == store.captureGeneration, let model, model.musicCapture === self,
              model.placeRevisions[recording.location] == revision else { miss("reserveFence"); ReplayStep.fenced.report(); return }
        guard let prefix = model.musicOwner(connection, create: true, refresh: true) else {
            miss("ownerFailed")
            ReplayStep.ownerFailed.report()
            return
        }
        do {
            let ticket = try makeTicket(owner: prefix)
            reservation = ticket
            owner = prefix
            descriptor = try store.openCaptureFile(ticket)
            event("reserved")
        } catch OfflinePlaybackStoreError.busy where reservation == nil {
            awaitingReservation = true
            event("reserveBusy")
        } catch { miss("reserveFailed"); ReplayStep.reserveFailed.report(); stop() }
    }

    private func makeTicket(owner: String) throws -> OfflinePlaybackReservation {
        let scope = PlayedMusicPolicy.scope(owner: owner, file: recording)
        let suffix = (recording.name as NSString).pathExtension.lowercased()
        return try store.begin(name: recording.name, mediaKind: .audio, scope: scope,
                               revision: PlayedMusicPolicy.fingerprint([UUID().uuidString]),
                               expectedBytes: expected, diskHeadroom: PlayedMusicPolicy.headroom,
                               stageExtension: suffix)
    }

    func attach(_ stream: StreamSession) {
        guard !stopped, worker == nil else { return }
        guard stream.size == expected else { miss("sizeChanged"); ReplayStep.sizeChanged.report(); stop(); return }
        // Last chance before the player can start GETs. Never wait for a writer.
        reserve()
        guard let ticket = reservation, let fd = descriptor else {
            event("reserveMissed", rejected: true)
            ReplayStep.reserveMissed.report()
            stop()
            return
        }
        guard store.isAdmitted(ticket.id), model?.musicCapture === self else { miss("attachFence"); ReplayStep.fenced.report(); stop(); return }
        descriptor = nil
        guard MusicCaptureBridge.attach(session: stream.id, fd: fd, size: expected) else {
            miss("attachFailed")
            ReplayStep.attachFailed.report()
            stop()
            return
        }
        ReplayStep.attached.report()
        worker = Task(priority: .utility) { [self] in
            // Close even after a cancelled task or a destroyed player; a stage
            // is never removed while the worker could still be writing to it.
            let digest = await collect(stream.id, ticket: ticket)
            if let digest, let current = reservation, !Task.isCancelled {
                await publish(digest, ticket: current, session: stream.id)
            }
            event("bridgeEnd")
            await MusicCaptureBridge.end(session: stream.id)
            if let current = reservation { store.abort(current.id) }
            worker = nil
            reservation = nil
            stop()
            event("released")
            // A replacement may still be opening its stream. Don't retain it.
            model?.musicCapture?.reserve()
        }
        event("attached")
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
        if !stopped, !didPlay { mark("didPlay"); ReplayStep.played.report() }
        didPlay = true
    }

    func checkAuthorization(_ owners: Set<String>) {
        if let owner, !owners.contains(owner) { miss("ownerRevoked"); stop() }
    }

    func stop() {
        if !stopped {
            stopped = true
            if worker != nil { ReplayStep.cancelled.report(); event("cancelled", rejected: true) }
            event("stopped")
        }
        progress = nil
        liveAsset = nil
        playObservation = nil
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
            guard let progress = await MusicCaptureBridge.poll(session: session) else { miss("pollInvalid"); ReplayStep.pollInvalid.report(); return nil }
            guard !Task.isCancelled, store.isAdmitted(ticket.id) else { miss("pollFence"); ReplayStep.fenced.report(); return nil }
            guard (0...expected).contains(progress.bytes) else { miss("pollInvalid"); ReplayStep.pollInvalid.report(); return nil }
            store.reportWritten(progress.bytes, for: ticket.id)
            switch progress.state {
            case .failed:
                if progress.interrupted == true, !refillDisabled,
                   (recording.name as NSString).pathExtension.lowercased() == "m4a" {
                    if !interrupted { event("interrupted") }
                    interrupted = true
                    let latest = epoch.current
                    if window != latest {
                        #if DEBUG && targetEnvironment(simulator)
                        // Establishing the first epoch is not a lost window.
                        if window != nil { evidence?.miss("epoch", reset: true) }
                        #endif
                        clock.reset(); window = latest
                    }
                    guard didPlay, let (elapsed, rate) = self.progress?() else {
                        #if DEBUG && targetEnvironment(simulator)
                        evidence?.miss(didPlay ? "noProgress" : "noPlay", reset: true)
                        #endif
                        clock.reset(); continue
                    }
                    let ready = clock.sample(uptime: ProcessInfo.processInfo.systemUptime, elapsed: elapsed, rate: rate)
                    #if DEBUG && targetEnvironment(simulator)
                    evidence?.sample(clock, ready: ready, busy: progress.busy == true, artwork: awaitingArtwork)
                    #endif
                    guard ready, progress.busy != true, !awaitingArtwork else { continue }
                    return await refill(session, replacing: ticket)
                }
                event("noProof", rejected: true)
                ReplayStep.pollFailed.report()
                #if DEBUG && targetEnvironment(simulator)
                progress.reportRejection(connection: connection)
                #endif
                return nil
            case .pending: mark("pending"); continue
            case .complete:
                guard progress.bytes == expected, let digest = progress.digest else { miss("pollInvalid"); ReplayStep.pollInvalid.report(); return nil }
                // Startup probes may have opened or buffered the entire song.
                // Nothing is admitted until this very item actually played.
                // The writer alone waits for the existing thumbnail fallback;
                // playback never waits for this writer or issues a second read.
                #if DEBUG && targetEnvironment(simulator)
                if !didPlay { evidence?.miss("passiveNoPlay") }
                if awaitingArtwork { evidence?.miss("passiveArtwork") }
                #endif
                if didPlay && !awaitingArtwork {
                    if let owner {
                        version = MusicCaptureBridge.version(session: session, scope: PlayedMusicPolicy.scope(owner: owner, file: recording),
                                                             expected: expected)
                    }
                    ReplayStep.collected.report()
                    return digest
                }
            }
        }
        miss("pollFence")
        ReplayStep.fenced.report()
        return nil
    }

    private func current(_ ticket: OfflinePlaybackReservation, refresh: Bool = false) -> Bool {
        // Keep the checks in order; never repeat an owner refresh or AV read for evidence.
        guard !stopped, !refillDisabled, !Task.isCancelled else { miss("currentClosed"); return false }
        guard window == epoch.current else { miss("currentEpoch"); return false }
        guard let model, let owner else { miss("currentMissing"); return false }
        guard model.musicCapture === self else { miss("currentCapture"); return false }
        guard model.placeRevisions[recording.location] == revision else { miss("currentRevision"); return false }
        guard store.captureGeneration == generation, store.isAdmitted(ticket.id) else { miss("currentTicket"); return false }
        guard model.acceptsMusicScope(recording.musicScope, at: recording.location) else { miss("currentScope"); return false }
        guard model.musicOwner(connection, refresh: refresh) == owner else { miss("currentOwner"); return false }
        guard let (elapsed, rate) = progress?() else { miss("currentProgress"); return false }
        guard elapsed.isFinite, elapsed >= 0, rate.isFinite, rate > 0 else { miss("currentInvalid"); return false }
        return true
    }

    private func refill(_ session: String, replacing old: OfflinePlaybackReservation) async -> String? {
        guard !claimed else { miss("alreadyClaimed"); return nil }
        guard let owner else { miss("noOwner"); return nil }
        guard current(old, refresh: true) else { return nil }
        let scope = PlayedMusicPolicy.scope(owner: owner, file: recording)
        guard let version = MusicCaptureBridge.version(session: session, scope: scope, expected: expected) else {
            event("noVersion", rejected: true); return nil
        }
        guard !store.entries.contains(where: {
            $0.scope == scope && ($0.musicInfo?.sourceVersion == nil || $0.musicInfo?.sourceVersion == version)
        }) else { event("duplicate", rejected: true); return nil }
        // Inspect only the asset the listener already has open, off the
        // playback startup path. Unknown or protected never qualifies.
        claimed = true // Cancellation fence, not a grant from the bridge.
        @MainActor func reject(_ reason: StaticString) -> String? {
            miss(reason); event("rejected"); return nil
        }
        do {
            mark("assetEnter")
            defer { mark("assetExit") }
            guard let asset = liveAsset else { return reject("noAsset") }
            guard let protected = try? await asset.load(.hasProtectedContent) else { return reject("protectionLoad") }
            guard !protected else { return reject("protected") }
            guard let tracks = try? await asset.loadTracks(withMediaType: .audio) else { return reject("tracksLoad") }
            guard !tracks.isEmpty else { return reject("noAudio") }
        }
        guard current(old, refresh: true) else { event("rejected"); return nil }
        guard let model, let spec = try? model.spec(for: recording.location, directory: recording.directory) else { return reject("noSpec") }
        guard PlayedMusicPolicy.accepts(recording, spec), let worker else { return reject("policyOrWorker") }

        // Poll reports the interrupted state only AFTER the old fd closes.
        // Retire it and reserve from scratch without suspension, preserving
        // the original owner's generation and all intervening Clear/Off fences.
        store.abort(old.id)
        reservation = nil
        guard !store.loadFailed, let ticket = try? makeTicket(owner: owner) else { return reject("newTicket") }
        reservation = ticket
        guard let window else { return reject("noWindow") }
        guard current(ticket, refresh: true) else { event("rejected"); return nil }
        guard ticket.dispatch.claimDispatch(cancel: { worker.cancel() }) else { return reject("dispatchDenied") }
        guard let fd = try? store.openCaptureFile(ticket) else { return reject("stageOpen") }
        mark("claimAttempt")
        guard let request = MusicCaptureBridge.claim(session: session, spec: spec) else {
            Darwin.close(fd); event("claimFailed", rejected: true); return nil
        }
        self.version = version
        event("claimed")
        let port: UInt16?
        #if DEBUG && targetEnvironment(simulator)
        port = musicTestLoopbackPort
        #else
        port = nil
        #endif
        // One bounded counter rather than one UI task per buffer. Cancellation
        // is also synchronous via dispatch.close() on pause, clear or revoke.
        let written = MusicTransferProgress()
        let check = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(125)) } catch { return }
                guard let self else { return }
                guard self.current(ticket) else { self.stop(); return }
                guard MusicCaptureBridge.valid(session) else { self.miss("grantLost"); self.stop(); return }
                self.store.reportWritten(written.bytes.withLock { $0 }, for: ticket.id)
            }
        }
        defer { check.cancel() }
        mark("receiveEnter")
        let digest = await MusicWiFiTransfer.receive(request, expected: expected, descriptor: fd, loopbackTestPort: port,
            allowed: { [epoch] in epoch.current == window && ticket.dispatch.allowsWorkerDispatch && MusicCaptureBridge.valid(session) },
            validateHeaders: { MusicCaptureBridge.validate($0, session: session) },
            validateChunk: { MusicCaptureBridge.checkChunk($0, session: session) },
            report: { count in written.bytes.withLock { $0 = count } })
        mark("receiveExit")
        guard let digest, current(ticket) else { event("wireFailed", rejected: true); return nil }
        guard MusicCaptureBridge.valid(session) else { miss("grantLost"); event("wireFailed"); return nil }
        store.reportWritten(expected, for: ticket.id)
        return digest
    }

    private func publish(_ digest: String, ticket: OfflinePlaybackReservation, session: String) async {
        guard store.isAdmitted(ticket.id), didPlay, !stopped else { miss("publishFence"); ReplayStep.fenced.report(); return }
        guard var info = await MusicPayload.inspectAudio(at: ticket.file, observed: observed) else {
            event("inspectFailed", rejected: true)
            ReplayStep.inspectFailed.report()
            return
        }
        guard await MusicPayload.matches(url: ticket.file, size: expected, digest: digest) else {
            event("digestFailed", rejected: true)
            ReplayStep.digestFailed.report()
            return
        }
        guard !Task.isCancelled, !stopped, store.isAdmitted(ticket.id) else { miss("publishFence"); ReplayStep.fenced.report(); return }
        if !claimed {
            guard await MusicCaptureBridge.commit(session: session) else { miss("passiveCommitFailed"); ReplayStep.commitFailed.report(); return }
        }
        guard !Task.isCancelled, !stopped, store.isAdmitted(ticket.id) else { miss("publishFence"); ReplayStep.fenced.report(); return }
        guard let model, model.musicCapture === self, let owner,
              model.placeRevisions[recording.location] == revision,
              model.musicOwner(connection, refresh: true) == owner else { miss("ownerChanged"); ReplayStep.ownerChanged.report(); return }
        info.sourceVersion = version
        // No actor suspension between the last transport/session check,
        // irrevocably consuming this permit, and atomic local publication.
        if claimed && (!current(ticket) || version == nil || !MusicCaptureBridge.commitRefill(session)) {
            event("commitFailed", rejected: true); return
        }
        // The store accounts for superseded snapshots before selecting LRU
        // victims, even if a prior index claims the same digest.
        do {
            _ = try store.finish(ticket.id, verifiedBytes: expected, contentDigest: digest, musicInfo: info)
            event("stored")
            ReplayStep.stored.report()
        } catch { event("storeFailed", rejected: true); ReplayStep.storeFailed.report() }
    }
}
