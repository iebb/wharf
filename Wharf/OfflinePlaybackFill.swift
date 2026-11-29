import CryptoKit
import Foundation
import UIKit

/// The first slice is a controlled, non-DRM WebDAV fixture only. A QA launch can
/// supply an independently generated manifest, never one returned by the DAV host.
/// A cold replay needs only the pilot flag, not a manifest or a saved connection.
enum OfflinePlaybackPilot {
    struct Fixture: Decodable, Equatable, Sendable {
        let path: String
        let bytes: Int64
        let sha256: String
    }

    struct Manifest: Decodable, Sendable {
        let origin: String
        let files: [Fixture]

        static func parse(_ value: String?) -> Self? {
            guard let value, value.utf8.count <= 8_192,
                  let manifest = try? JSONDecoder().decode(Self.self, from: Data(value.utf8)),
                  OfflinePlaybackPilot.canonicalOrigin(manifest.origin) == manifest.origin,
                  (1...8).contains(manifest.files.count),
                  Set(manifest.files.map(\.path)).count == manifest.files.count,
                  manifest.files.allSatisfy({ part in
                      OfflinePlaybackPilot.safePath(part.path) && (1...8_000_000_000).contains(part.bytes) &&
                      part.sha256.utf8.count == 64 && part.sha256.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
                      OfflinePlaybackPilot.mediaKind(part.path) != nil
                  }) else { return nil }
            return manifest
        }
    }

    static let enabled: Bool = {
        #if DEBUG && targetEnvironment(simulator)
        ProcessInfo.processInfo.environment["WHARF_OFFLINE_PLAYBACK_PILOT"] == "1"
        #else
        false
        #endif
    }()

    static let manifest: Manifest? = {
        #if DEBUG && targetEnvironment(simulator) && WHARF_OFFLINE_HTTPS_QA && !WHARF_SHARE_EXTENSION
        guard !OfflinePlaybackHTTPSFixture.fillLaunch else { return nil }
        #endif
        return enabled ? Manifest.parse(ProcessInfo.processInfo.environment["WHARF_OFFLINE_PLAYBACK_FIXTURE_MANIFEST"]) : nil
    }()

    static func canonicalOrigin(_ raw: String) -> String? {
        guard raw.utf8.count <= 64,
              let parts = URLComponents(string: raw), parts.scheme == "http", parts.host == "127.0.0.1",
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.percentEncodedPath.isEmpty || parts.percentEncodedPath == "/",
              let port = parts.port, (1...65_535).contains(port) else { return nil }
        let origin = "http://127.0.0.1:\(port)"
        return raw == origin || raw == origin + "/" ? origin : nil
    }

    static func safePath(_ path: String) -> Bool {
        guard path.utf8.count <= 512, DownloadDestination.isRelativePath(path) else { return false }
        return path.split(separator: "/").allSatisfy { component in
            guard component.utf8.count <= 255, let first = component.utf8.first, let last = component.utf8.last,
                  first != 32, first != 46, last != 32, last != 46 else { return false }
            return component.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) ||
                    byte == 32 || byte == 45 || byte == 46 || byte == 95
            }
        }
    }

    static func mediaKind(_ path: String) -> OfflinePlaybackMediaKind? {
        switch (path as NSString).pathExtension.lowercased() {
        case "m4a": .audio
        case "mp4": .video
        default: nil
        }
    }
}

struct OfflineCacheIssue: Identifiable {
    let id = UUID()
    let title: String
    let message: String

    static func make(_ code: String, limit: Int64) -> Self {
        switch code {
        case "off":
            Self(title: String(localized: "Playback Cache Is Off"), message: String(localized: "Set a Playback Cache Limit in Settings to cache this file."))
        case "too-large":
            Self(title: String(localized: "File Too Large to Cache"), message: limit < 8_000_000_000
                 ? String(localized: "This file is larger than your \(FileText.bytes(limit)) playback cache limit. Change the limit in Settings, or choose Download… to save a copy.")
                 : String(localized: "This file is larger than your \(FileText.bytes(limit)) playback cache limit. Choose Download… to save a copy."))
        case "in-use", "room":
            Self(title: String(localized: "Not Enough Room in the Playback Cache"), message: limit < 8_000_000_000
                 ? String(localized: "Try again after playback, or increase the cache limit in Settings.")
                 : String(localized: "Try again after playback."))
        case "storage":
            Self(title: String(localized: "Not Enough Storage"), message: String(localized: "Free up space on this device, then try again."))
        case "offline":
            Self(title: String(localized: "You’re Offline"), message: String(localized: "Connect to a network, then try again."))
        case "status-unknown":
            Self(title: String(localized: "Couldn’t Confirm Cache Transfer"), message: String(localized: "Close and reopen Wharf before trying again. No new offline copy was added."))
        default:
            Self(title: String(localized: "Couldn’t Cache File"), message: String(localized: "Try again from the original location."))
        }
    }
}

struct OfflineCacheJob: Identifiable {
    enum State { case waiting, copying, checking, completed, canceled, failed }
    let id: UUID
    let file: FileRef? // HTTPS fixture jobs have no provider file reference.
    let name: String
    let scope: String
    let fixture: OfflinePlaybackPilot.Fixture
    var state: State = .waiting
    var copied: Int64 = 0
    var canceling = false
    var failure: String?

    var active: Bool { state == .waiting || state == .copying || state == .checking }
}

extension AppModel {
    private struct PilotSource {
        let connection: Connection?
        let origin: String
        let fixture: OfflinePlaybackPilot.Fixture
        let mediaKind: OfflinePlaybackMediaKind
        let scope: String
    }

    private func pilotSource(_ file: FileRef) -> PilotSource? {
        guard let manifest = OfflinePlaybackPilot.manifest, case .connection(let id) = file.location,
              let connection = connections.first(where: { $0.id == id }), connection.service == .webdav,
              connection.user.isEmpty || connection.user == "wharf-fixture",
              connection.startFolder.isEmpty, file.handle == nil, file.size != nil,
              OfflinePlaybackPilot.canonicalOrigin(connection.address) == manifest.origin,
              let fixture = manifest.files.first(where: { $0.path == file.path && $0.bytes == file.size }),
              let kind = OfflinePlaybackPilot.mediaKind(fixture.path) else { return nil }
        let identity = "\(id.uuidString)\n\(manifest.origin)\n\(fixture.path)"
        let scope = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return PilotSource(connection: connection, origin: manifest.origin, fixture: fixture, mediaKind: kind, scope: scope)
    }

    func canCacheForOffline(_ file: FileRef) -> Bool {
        guard let source = pilotSource(file),
              !(offlineCacheJob?.active == true && offlineCacheJob?.scope == source.scope),
              !offlinePlayback.contains(scope: source.scope, revision: source.fixture.sha256) else { return false }
        return true
    }

    func cacheForOffline(_ file: FileRef) {
        guard canCacheForOffline(file) else { return }
        guard let source = pilotSource(file) else { return }
        beginOfflineFill(file: file, name: file.name, from: source)
    }

    #if DEBUG && targetEnvironment(simulator) && WHARF_OFFLINE_HTTPS_QA && !WHARF_SHARE_EXTENSION
    /// QA UI calls this only on an explicit fill action. The fixture is not a Connection.
    func cacheHTTPSFixtureForOffline(path: String) {
        guard let catalog = OfflinePlaybackHTTPSFixture.catalog,
              let fixture = catalog.files.first(where: { $0.path == path }),
              let mediaKind = OfflinePlaybackPilot.mediaKind(fixture.path) else { return }
        let identity = "https-fixture\n\(catalog.origin)\n\(fixture.path)"
        let scope = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        guard !offlinePlayback.contains(scope: scope, revision: fixture.sha256) else { return }
        beginOfflineFill(file: nil, name: (fixture.path as NSString).lastPathComponent,
                         from: PilotSource(connection: nil, origin: catalog.origin, fixture: fixture, mediaKind: mediaKind, scope: scope))
    }
    #endif

    private func pilotSourceIsCurrent(_ source: PilotSource) -> Bool {
        if let connection = source.connection { return connections.contains(connection) }
        #if DEBUG && targetEnvironment(simulator) && WHARF_OFFLINE_HTTPS_QA && !WHARF_SHARE_EXTENSION
        guard let catalog = OfflinePlaybackHTTPSFixture.catalog else { return false }
        return catalog.origin == source.origin && catalog.files.contains(source.fixture)
        #else
        return false
        #endif
    }

    private func beginOfflineFill(file: FileRef?, name: String, from source: PilotSource) {
        #if DEBUG && targetEnvironment(simulator) && !WHARF_SHARE_EXTENSION
        guard UIApplication.shared.applicationState == .active else { return }
        guard offlineCacheJob?.active != true else {
            offlineCacheIssue = OfflineCacheIssue(title: String(localized: "Cache Transfer in Progress"),
                                                   message: String(localized: "Wait for the current file to finish, then try again."))
            return
        }
        if offlinePlayback.limitBytes == 0 || offline {
            offlineCacheIssue = .make(offlinePlayback.limitBytes == 0 ? "off" : "offline", limit: offlinePlayback.limitBytes)
            return
        }
        let start: EngineClient.OfflineCacheStart
        if let connection = source.connection {
            start = .anonymous(connectionID: connection.id)
        } else {
            #if WHARF_OFFLINE_HTTPS_QA
            start = .authenticated
            #else
            return
            #endif
        }
        do {
            let reservation = try offlinePlayback.begin(name: name, mediaKind: source.mediaKind, scope: source.scope,
                                                        revision: source.fixture.sha256, expectedBytes: source.fixture.bytes,
                                                        onUnclaimedFence: { [weak self] id in self?.offlineStartPrevented(id) })
            offlineCacheJob = OfflineCacheJob(id: reservation.id, file: file, name: name, scope: source.scope, fixture: source.fixture)
            let deadline = ContinuousClock.now + .seconds(315)
            offlineCacheDeadline?.cancel()
            offlineCacheDeadline = Task { [weak self] in
                do { try await Task.sleep(until: deadline, clock: .continuous) }
                catch { return }
                guard let self, self.offlineCacheJob?.id == reservation.id, self.offlineCacheJob?.active == true else { return }
                self.offlinePlayback.cancel(reservation.id)
                guard self.offlineCacheJob?.active == true else { return }
                // A claimed bridge could still have a writer. Leave the stage
                // quarantined; only a terminal receipt or the next process can clean it.
                self.offlineCacheJob?.failure = "status-unknown"
                self.offlineCacheJob?.state = .failed
            }
            EngineClient.enqueueOfflineCacheStart(start, origin: source.origin, fixture: source.fixture, reservation: reservation) { result in
                Task { @MainActor in await self.runOfflineFill(reservation, from: source, start: result) }
            }
        } catch {
            offlineCacheIssue = .make(offlineCacheErrorCode(error), limit: offlinePlayback.limitBytes)
        }
        #endif
    }

    func suspendOfflineFill() {
        guard let job = offlineCacheJob, job.active else { return }
        offlinePlayback.cancel(job.id)
        if offlineCacheJob?.active == true { offlineCacheJob?.canceling = true }
    }

    private func offlineStartPrevented(_ id: UUID) {
        guard offlineCacheJob?.id == id, offlineCacheJob?.active == true else { return }
        offlineCacheDeadline?.cancel()
        offlineCacheJob?.state = .canceled
    }

    func retryOfflineFill(_ job: OfflineCacheJob) {
        guard job.id == offlineCacheJob?.id, !job.active, job.failure != "status-unknown",
              let file = job.file, canCacheForOffline(file) else { return }
        cacheForOffline(file)
    }

    private func runOfflineFill(_ reservation: OfflinePlaybackReservation, from source: PilotSource,
                                start: Result<Bool, EngineFailure>) async {
        let id = reservation.id
        guard offlineCacheJob?.id == id, offlineCacheJob?.active == true else { return }
        defer { if offlineCacheJob?.id == id { offlineCacheDeadline?.cancel() } }
        let key = id.uuidString
        let startFailure: String?
        switch start {
        case .success(false):
            // No bridge call was made; there is no writer to wait for.
            offlinePlayback.abort(id)
            offlineCacheJob?.state = .canceled
            return
        case .success(true):
            startFailure = nil
        case .failure(let failure):
            // A malformed reply must not make us delete a directory still owned by the writer.
            startFailure = failure.code
        }
        while offlineCacheJob?.id == id, offlineCacheJob?.active == true {
            if !pilotSourceIsCurrent(source) { offlinePlayback.cancel(id) }
            if !offlinePlayback.isAdmitted(id) { offlineCacheJob?.canceling = true }
            do {
                guard let data = try await EngineClient.callGo(EngineRequest(op: "cacheStatus", id: key)).data else {
                    try? await Task.sleep(for: .milliseconds(200))
                    continue
                }
                guard offlineCacheJob?.id == id, offlineCacheJob?.active == true else { return }
                let copied = max(0, min(data.bytes ?? 0, reservation.allowance))
                offlinePlayback.reportWritten(copied, for: id)
                offlineCacheJob?.copied = copied
                switch data.state {
                case "waiting", "copying":
                    offlineCacheJob?.state = copied == source.fixture.bytes ? .checking : (data.state == "waiting" ? .waiting : .copying)
                case "staged":
                    // Reevaluate after the suspension: neither connection edits nor a local Clear
                    // may let an old receipt republish an entry. Stage status means the worker is done.
                    guard offlinePlayback.isAdmitted(id), pilotSourceIsCurrent(source),
                          UIApplication.shared.applicationState == .active else {
                        offlinePlayback.abort(id)
                        offlineCacheJob?.state = .canceled
                        return
                    }
                    do {
                        guard data.bytes == source.fixture.bytes, data.sha256 == source.fixture.sha256 else {
                            throw EngineFailure(code: "verify", message: "", data: nil)
                        }
                        _ = try offlinePlayback.finish(id, verifiedBytes: copied)
                        offlineCacheJob?.state = .completed
                    } catch {
                        offlineCacheJob?.failure = offlineCacheErrorCode(error)
                        offlineCacheJob?.state = .failed
                        offlinePlayback.abort(id)
                    }
                    return
                case "failed", "canceled":
                    let canceled = data.state == "canceled" || !offlinePlayback.isAdmitted(id) || !pilotSourceIsCurrent(source)
                    offlinePlayback.abort(id)
                    offlineCacheJob?.failure = canceled ? nil : data.code
                    offlineCacheJob?.state = canceled ? .canceled : .failed
                    return
                default:
                    break
                }
            } catch let failure as EngineFailure where failure.code == "notfound" {
                // The serial bridge has returned from start; only this explicit absence allows cleanup.
                guard offlineCacheJob?.id == id, offlineCacheJob?.active == true else { return }
                let admitted = offlinePlayback.isAdmitted(id) && pilotSourceIsCurrent(source)
                offlinePlayback.abort(id)
                offlineCacheJob?.failure = admitted ? (startFailure ?? failure.code) : nil
                offlineCacheJob?.state = admitted ? .failed : .canceled
                return
            } catch { /* Keep the stage fenced until the next status proves a terminal result. */ }
            try? await Task.sleep(for: .milliseconds(200))
        }
    }

    private func offlineCacheErrorCode(_ error: Error) -> String {
        if let failure = error as? EngineFailure { return failure.code }
        switch error as? OfflinePlaybackStoreError {
        case .disabled: return "off"
        case .exceedsLimit: return "too-large"
        case .insufficientSpace: return "storage"
        case .insufficientRoom: return "room"
        default: return "other"
        }
    }
}
