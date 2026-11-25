import AVFoundation
import Foundation
import Testing
@testable import Wharf

/// Streaming evidence against Builder-local fixture servers (Engine/test-player.sh).
/// Skipped unless WHARF_STREAM_FIXTURES names the generated media folder.
/// All figures come from the iOS Simulator on a Builder Mac, not a device.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["WHARF_STREAM_FIXTURES"] != nil))
@MainActor
struct StreamingAcceptanceTests {
    struct Measurement: Codable {
        var backend: String
        var file: String
        var fileBytes: Int64
        var startupSeconds: Double?
        var bytesAtStart: Int64?
        var requestsAtStart: Int64?
        var footprintBeforeMB: Double
        var footprintAtStartMB: Double?
        var peakFootprintMB: Double?
        var seekTargetSeconds: Double?
        var seekSeconds: Double?
        var bytesAfterSeek: Int64?
        var seekVerified: Bool?
        var error: String?
    }

    struct FormatResult: Codable {
        var backend: String
        var file: String
        var outcome: String
        var detail: String?
    }

    struct Report: Codable {
        var environment = "iOS Simulator on an AirBuild Builder Mac; fixture servers on the same Mac's loopback. Simulator figures only."
        var playback: [Measurement] = []
        var formats: [FormatResult] = []
    }

    static var report = Report()

    let media = URL(fileURLWithPath: ProcessInfo.processInfo.environment["WHARF_STREAM_FIXTURES"] ?? "/nonexistent", isDirectory: true)

    private func sftpSpec() async throws -> EngineSpec {
        var key = ""
        do {
            _ = try await EngineClient.call(EngineRequest(op: "probe", host: "127.0.0.1", port: "2222"))
        } catch let failure as EngineFailure {
            key = failure.data?.hostKey ?? ""
        }
        return EngineSpec(kind: "sftp", host: "127.0.0.1", port: "2222", user: "fixture", pass: "fixture", hostKey: key)
    }

    private func remotes() async throws -> [(String, EngineSpec, String)] {
        var webdav = EngineSpec(kind: "webdav", user: "fixture", pass: "fixture")
        webdav.url = "http://127.0.0.1:18080/"
        var s3 = EngineSpec(kind: "s3", root: "wharf-stream")
        s3.provider = "Other"
        s3.endpoint = "http://127.0.0.1:15000"
        s3.region = "us-east-1"
        s3.accessKey = "fixture-access"
        s3.secretKey = "fixture-secret"
        return [
            ("sftp", try await sftpSpec(), "big.mp4"),
            ("smb", EngineSpec(kind: "smb", host: "127.0.0.1", port: "1445", user: "fixture", pass: "fixture", share: "share"), "big.mp4"),
            ("webdav", webdav, "big.mp4"),
            ("ftp", EngineSpec(kind: "ftp", host: "127.0.0.1", port: "12121", user: "fixture", pass: "fixture"), "big.mp4"),
            // Moto keeps objects in memory, so S3 gets the 400 MB cut of the same stream.
            ("s3-compatible", s3, "medium.mp4"),
        ]
    }

    private func mb(_ bytes: UInt64) -> Double { (Double(bytes) / 1_048_576 * 10).rounded() / 10 }

    private func wait(timeout: Double, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    private func measure(backend: String, spec: EngineSpec?, file: String, seek: Bool) async -> Measurement {
        let size = (try? FileManager.default.attributesOfItem(atPath: media.appendingPathComponent(file).path)[.size] as? Int64) ?? -1
        var result = Measurement(backend: backend, file: file, fileBytes: size, footprintBeforeMB: mb(MemoryProbe.footprint()))
        let clock = ContinuousClock()
        let started = clock.now
        var session: StreamSession?
        let url: URL
        do {
            if let spec {
                let opened = try await StreamSession.open(spec: spec, path: file)
                session = opened
                url = opened.url
            } else {
                url = media.appendingPathComponent(file)
            }
        } catch {
            result.error = "open: \((error as? EngineFailure)?.code ?? String(describing: error))"
            return result
        }
        defer { if let session { Task { await session.close() } } }
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.play()
        var peak = MemoryProbe.footprint()
        let playing = await wait(timeout: 90) {
            peak = max(peak, MemoryProbe.footprint())
            return item.status == .failed || (player.timeControlStatus == .playing && player.currentTime().seconds >= 0.5)
        }
        guard playing, item.status != .failed else {
            result.error = "start: \(item.error.map { String(describing: $0) } ?? "timed out")"
            player.pause()
            return result
        }
        result.startupSeconds = Self.seconds(started.duration(to: clock.now))
        result.footprintAtStartMB = mb(MemoryProbe.footprint())
        if let stats = await session?.stats() {
            result.bytesAtStart = stats.bytes
            result.requestsAtStart = stats.requests
        }
        if seek {
            let duration = item.duration.seconds
            let target = (duration.isFinite ? duration : 60) * 0.75
            result.seekTargetSeconds = target.rounded()
            let seekStart = clock.now
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { _ in }
            let resumed = await wait(timeout: 60) {
                peak = max(peak, MemoryProbe.footprint())
                return player.timeControlStatus == .playing && player.currentTime().seconds >= target + 0.5
            }
            result.seekVerified = resumed
            if resumed { result.seekSeconds = Self.seconds(seekStart.duration(to: clock.now)) }
            if let stats = await session?.stats() { result.bytesAfterSeek = stats.bytes }
        }
        result.peakFootprintMB = mb(peak)
        player.pause()
        player.replaceCurrentItem(with: nil)
        return result
    }

    private static func seconds(_ duration: Duration) -> Double {
        let value = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return (value * 1000).rounded() / 1000
    }

    /// Mirrors PlaybackController: AVFoundation's own verdict, with remote
    /// read failures kept apart from format failures.
    private func classify(backend: String, spec: EngineSpec?, file: String) async -> FormatResult {
        var session: StreamSession?
        do {
            let url: URL
            if let spec {
                let opened = try await StreamSession.open(spec: spec, path: file)
                session = opened
                url = opened.url
            } else {
                url = media.appendingPathComponent(file)
            }
            defer { if let session { Task { await session.close() } } }
            let asset = AVURLAsset(url: url)
            let playable = try await asset.load(.isPlayable)
            guard playable else { return FormatResult(backend: backend, file: file, outcome: "unsupported", detail: "isPlayable=false") }
            let item = AVPlayerItem(asset: asset)
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            player.play()
            let ok = await wait(timeout: 30) { item.status == .failed || player.currentTime().seconds >= 0.5 }
            player.pause()
            if ok, item.status != .failed { return FormatResult(backend: backend, file: file, outcome: "plays") }
            let error = item.error
            return FormatResult(backend: backend, file: file, outcome: error.map { PlaybackText.isFormatError($0) } == true ? "unsupported" : "failed", detail: error.map { String(describing: $0) } ?? "timed out")
        } catch {
            if let code = await session?.stats()?.code, !code.isEmpty {
                return FormatResult(backend: backend, file: file, outcome: "read-\(code)")
            }
            return FormatResult(backend: backend, file: file, outcome: PlaybackText.isFormatError(error) ? "unsupported" : "failed", detail: String(describing: error))
        }
    }

    private func save() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Self.report)
        print("WHARF-STREAM-REPORT " + String(decoding: try JSONEncoder().encode(Self.report), as: UTF8.self))
        if let path = ProcessInfo.processInfo.environment["WHARF_STREAM_REPORT"] {
            try data.write(to: URL(fileURLWithPath: path))
        }
    }

    @Test func twoGigabyteVideoStartsBeforeDownloadAndSeeksOnEveryRemote() async throws {
        var results = [await measure(backend: "local", spec: nil, file: "big.mp4", seek: true)]
        for (name, spec, file) in try await remotes() {
            results.append(await measure(backend: name, spec: spec, file: file, seek: true))
        }
        Self.report.playback.append(contentsOf: results)
        try save()
        for result in results {
            #expect(result.error == nil, "\(result.backend): \(result.error ?? "")")
            #expect(result.seekVerified == true, "\(result.backend) seek")
            if let bytes = result.bytesAtStart {
                // Playback started with a small part of the file fetched.
                #expect(bytes < result.fileBytes / 10, "\(result.backend) fetched \(bytes) of \(result.fileBytes) before starting")
            }
            if let bytes = result.bytesAfterSeek {
                // Seeking to 75% used a range read rather than reading through.
                #expect(bytes < result.fileBytes / 4, "\(result.backend) fetched \(bytes) by the seek")
            }
        }
    }

    @Test func audioStartsBeforeDownloadOnEveryRemote() async throws {
        var results = [await measure(backend: "local", spec: nil, file: "audio.m4a", seek: true)]
        for (name, spec, _) in try await remotes() {
            results.append(await measure(backend: name, spec: spec, file: "audio.m4a", seek: true))
        }
        Self.report.playback.append(contentsOf: results)
        try save()
        for result in results {
            #expect(result.error == nil, "\(result.backend): \(result.error ?? "")")
            if let bytes = result.bytesAtStart { #expect(bytes < result.fileBytes / 2, "\(result.backend) audio fetched \(bytes)") }
        }
    }

    @Test func formatMatrixAndHonestMKVFailure() async throws {
        let sftp = try await sftpSpec()
        let files = ["audio.m4a", "audio.mp3", "audio-alac.m4a", "audio.flac", "audio.opus", "audio-opus.caf", "hevc.mov", "clip.mkv"]
        for file in files where FileManager.default.fileExists(atPath: media.appendingPathComponent(file).path) {
            Self.report.formats.append(await classify(backend: "local", spec: nil, file: file))
            Self.report.formats.append(await classify(backend: "sftp", spec: sftp, file: file))
        }
        try save()
        let mkv = Self.report.formats.filter { $0.file == "clip.mkv" }
        #expect(mkv.count == 2)
        #expect(mkv.allSatisfy { $0.outcome == "unsupported" }, "\(mkv)")
        for file in ["audio.m4a", "audio.mp3", "audio-alac.m4a", "hevc.mov"] {
            #expect(Self.report.formats.filter { $0.file == file }.allSatisfy { $0.outcome == "plays" }, "\(file)")
        }
    }
}
