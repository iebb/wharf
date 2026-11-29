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
        Task {
            // A valid missing-record reply cheaply verifies the bridge before we
            // reserve space or evict anything. This command performs no file/network I/O.
            do {
                _ = try await EngineClient.callGo(EngineRequest(op: "cacheStatus", id: UUID().uuidString))
                offlineCacheIssue = .make("other", limit: offlinePlayback.limitBytes)
            } catch let failure as EngineFailure where failure.code == "notfound" {
                guard canCacheForOffline(file), let source = pilotSource(file) else { return }
                beginOfflineFill(file: file, name: file.name, from: source)
            } catch {
                offlineCacheIssue = .make("other", limit: offlinePlayback.limitBytes)
            }
        }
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
        // This sample never forwards credentials to an anonymous HTTP reader.
        if let connection = source.connection,
           !(KeychainStore.get(account: KeychainStore.passwordAccount(connection.id)) ?? "").isEmpty {
            offlineCacheIssue = .make("denied", limit: offlinePlayback.limitBytes)
            return
        }
        do {
            let reservation = try offlinePlayback.begin(name: name, mediaKind: source.mediaKind, scope: source.scope,
                                                        revision: source.fixture.sha256, expectedBytes: source.fixture.bytes)
            offlineCacheJob = OfflineCacheJob(id: reservation.id, file: file, name: name, scope: source.scope, fixture: source.fixture)
            Task { await runOfflineFill(reservation, from: source) }
        } catch {
            offlineCacheIssue = .make(offlineCacheErrorCode(error), limit: offlinePlayback.limitBytes)
        }
    }

    func suspendOfflineFill() {
        guard let job = offlineCacheJob, job.active else { return }
        offlinePlayback.cancel(job.id)
        offlineCacheJob?.canceling = true
    }

    func retryOfflineFill(_ job: OfflineCacheJob) {
        guard job.id == offlineCacheJob?.id, !job.active, job.failure != "status-unknown",
              let file = job.file, canCacheForOffline(file) else { return }
        cacheForOffline(file)
    }

    private func startOfflineJob(_ reservation: OfflinePlaybackReservation, from source: PilotSource) async throws {
        if source.connection == nil {
            #if DEBUG && targetEnvironment(simulator) && WHARF_OFFLINE_HTTPS_QA && !WHARF_SHARE_EXTENSION
            guard UIApplication.shared.applicationState == .active else {
                throw EngineFailure(code: "denied", message: "", data: nil)
            }
            guard let password = OfflinePlaybackHTTPSCredential.read() else {
                throw EngineFailure(code: "credential-missing", message: "", data: nil)
            }
            _ = try await EngineClient.startHTTPSFixture(id: reservation.id, origin: source.origin, fixture: source.fixture,
                                                         stage: reservation.directory.path, maxBytes: reservation.allowance, password: password)
            return
            #else
            throw EngineFailure(code: "denied", message: "", data: nil)
            #endif
        }
        let command = EngineRequest(op: "cacheStart", spec: EngineSpec(kind: "webdav", url: source.origin),
                                    path: source.fixture.path, dst: EngineSpec(kind: "local", root: reservation.directory.path),
                                    id: reservation.id.uuidString, maxBytes: reservation.allowance,
                                    expected: FileVersion(size: source.fixture.bytes, modTime: nil, sha256: source.fixture.sha256))
        _ = try await EngineClient.callGo(command)
    }

    private func runOfflineFill(_ reservation: OfflinePlaybackReservation, from source: PilotSource) async {
        let id = reservation.id
        let key = id.uuidString
        // A clear may run after admission but before this MainActor task starts.
        guard offlinePlayback.isAdmitted(id), pilotSourceIsCurrent(source) else {
            offlinePlayback.abort(id)
            offlineCacheJob?.state = .canceled
            return
        }
        var startFailure: String?
        do { try await startOfflineJob(reservation, from: source) }
        catch {
            // A malformed reply must not make us delete a directory still owned by the writer.
            startFailure = (error as? EngineFailure)?.code ?? "other"
        }
        var sentCancel = false
        let horizon = ContinuousClock.now + .seconds(315)
        while offlineCacheJob?.id == id {
            if ContinuousClock.now >= horizon {
                // No acknowledged terminal result: fence the writer and retain the
                // owned stage. A subsequent process can safely reconcile it on launch.
                offlinePlayback.cancel(id)
                _ = try? await EngineClient.callGo(EngineRequest(op: "cacheCancel", id: key))
                offlineCacheJob?.failure = "status-unknown"
                offlineCacheJob?.state = .failed
                return
            }
            let stillAdmitted = offlinePlayback.isAdmitted(id) && pilotSourceIsCurrent(source)
            if !stillAdmitted {
                offlineCacheJob?.canceling = true
                if !sentCancel {
                    do {
                        _ = try await EngineClient.callGo(EngineRequest(op: "cacheCancel", id: key))
                        sentCancel = true
                    } catch { /* Only a terminal status is permission to delete the stage. */ }
                }
            }
            do {
                guard let data = try await EngineClient.callGo(EngineRequest(op: "cacheStatus", id: key)).data else {
                    try? await Task.sleep(for: .milliseconds(200))
                    continue
                }
                let copied = max(0, min(data.bytes ?? 0, reservation.allowance))
                offlinePlayback.reportWritten(copied, for: id)
                offlineCacheJob?.copied = copied
                switch data.state {
                case "waiting", "copying":
                    offlineCacheJob?.state = copied == source.fixture.bytes ? .checking : (data.state == "waiting" ? .waiting : .copying)
                case "staged":
                    // Reevaluate after the suspension: neither connection edits nor a local Clear
                    // may let an old receipt republish an entry. Stage status means the worker is done.
                    guard offlinePlayback.isAdmitted(id), pilotSourceIsCurrent(source) else {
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
                    offlinePlayback.abort(id)
                    offlineCacheJob?.failure = data.code
                    offlineCacheJob?.state = data.state == "canceled" ? .canceled : .failed
                    return
                default:
                    break
                }
            } catch let failure as EngineFailure where failure.code == "notfound" {
                // The serial bridge has returned from start; only this explicit absence allows cleanup.
                offlinePlayback.abort(id)
                offlineCacheJob?.failure = startFailure ?? failure.code
                offlineCacheJob?.state = stillAdmitted ? .failed : .canceled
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
