import Foundation
import Testing
@testable import Wharf

/// The loopback range bridge, through the iOS-compiled engine.
@Suite(.serialized)
struct RangeBridgeTests {
    private func makeFile(_ payload: Data) throws -> (URL, EngineSpec) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try payload.write(to: root.appendingPathComponent("clip one.mp4"))
        return (root, EngineSpec(kind: "local", root: root.path))
    }

    private func fetch(_ url: URL, method: String = "GET", range: String? = nil) async throws -> (HTTPURLResponse, Data) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        let (data, response) = try await URLSession.shared.data(for: request)
        return (try #require(response as? HTTPURLResponse), data)
    }

    @Test func advertisesRangeServer() async throws {
        let ping = try await EngineClient.call(EngineRequest(op: "ping"))
        #expect(ping.data?.rangeServer == true)
    }

    @Test func servesPartialContentFromLoopbackOnly() async throws {
        let payload = Data((0..<50_000).map { UInt8($0 % 251) })
        let (root, spec) = try makeFile(payload)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await StreamSession.open(spec: spec, path: "clip one.mp4")
        defer { Task { await session.close() } }

        #expect(session.url.host() == "127.0.0.1")
        #expect(session.url.scheme == "http")
        #expect(!session.url.absoluteString.contains(root.path))
        #expect(session.size == 50_000)
        #expect(session.seekable)

        let (partial, bytes) = try await fetch(session.url, range: "bytes=1000-1999")
        #expect(partial.statusCode == 206)
        #expect(partial.value(forHTTPHeaderField: "Content-Range") == "bytes 1000-1999/50000")
        #expect(partial.value(forHTTPHeaderField: "Accept-Ranges") == "bytes")
        #expect(partial.value(forHTTPHeaderField: "Content-Type") == "video/mp4")
        #expect(bytes == payload.subdata(in: 1000..<2000))

        let (tail, tailBytes) = try await fetch(session.url, range: "bytes=-100")
        #expect(tail.statusCode == 206)
        #expect(tailBytes == payload.suffix(100))

        let (full, all) = try await fetch(session.url)
        #expect(full.statusCode == 200)
        #expect(all == payload)

        let (bad, _) = try await fetch(session.url, range: "bytes=60000-")
        #expect(bad.statusCode == 416)

        let stats = try #require(await session.stats())
        let fetched = try #require(stats.bytes)
        let expected: Int64 = 1000 + 100 + 50_000
        #expect(fetched == expected)
        // The 416 counts as a request but not as a served ranged read.
        #expect(stats.ranged == 2)
    }

    @Test func rejectsWrongTokenAndMethod() async throws {
        let (root, spec) = try makeFile(Data("private bytes".utf8))
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await StreamSession.open(spec: spec, path: "clip one.mp4")
        defer { Task { await session.close() } }
        var parts = session.url.pathComponents
        #expect(parts.count == 3)
        parts[1] = String(repeating: "A", count: parts[1].count)
        var forged = URLComponents(url: session.url, resolvingAgainstBaseURL: false)!
        forged.path = parts.joined(separator: "/").replacingOccurrences(of: "//", with: "/")
        let (rejected, body) = try await fetch(try #require(forged.url))
        #expect(rejected.statusCode == 404)
        #expect(!String(decoding: body, as: UTF8.self).contains("private"))

        let (post, _) = try await fetch(session.url, method: "POST")
        #expect(post.statusCode == 405)
    }

    @Test func closingStopsServing() async throws {
        let (root, spec) = try makeFile(Data("bytes".utf8))
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await StreamSession.open(spec: spec, path: "clip one.mp4")
        await session.close()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 3
        do {
            // Another test's session may still keep the listener open; the
            // closed token must then be refused.
            let (_, response) = try await URLSession(configuration: config).data(from: session.url)
            #expect((response as? HTTPURLResponse)?.statusCode == 404)
        } catch {
            // The listener closed with the last session.
        }
    }

    @Test func missingFileMapsToNotFound() async throws {
        let (root, spec) = try makeFile(Data())
        defer { try? FileManager.default.removeItem(at: root) }
        await #expect {
            _ = try await StreamSession.open(spec: spec, path: "absent.mp4")
        } throws: { error in
            (error as? EngineFailure)?.code == "notfound"
        }
    }
}
