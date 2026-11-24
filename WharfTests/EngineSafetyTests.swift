import Foundation
import Testing
@testable import Wharf

@Suite(.serialized)
struct EngineSafetyTests {
    private func wait(_ response: EngineResponse) async throws -> EngineData {
        let id = try #require(response.data?.id)
        for _ in 0..<300 {
            let data = try #require(try await EngineClient.call(EngineRequest(op: "transferStatus", id: id)).data)
            if ["completed", "failed", "canceled"].contains(data.state ?? "") { return data }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw EngineFailure(code: "test-timeout", message: "Transfer did not finish", data: nil)
    }

    @Test func localCopyMoveConflictAndSelfMove() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data("native iOS transfer ✓\n".utf8)
        try payload.write(to: root.appendingPathComponent("source.txt"))
        let spec = EngineSpec(kind: "local", root: root.path)
        _ = try await EngineClient.call(EngineRequest(op: "mkdir", spec: spec, path: "Folder"))
        let copied = try await wait(EngineClient.call(EngineRequest(op: "transferStart", action: "copy", src: spec, dst: spec, srcPath: "source.txt", dstPath: "Folder/copy.txt", replace: false)))
        #expect(copied.state == "completed")
        #expect(copied.sourcePresent == true)
        #expect(try Data(contentsOf: root.appendingPathComponent("Folder/copy.txt")) == payload)
        let selfMove = try await wait(EngineClient.call(EngineRequest(op: "transferStart", action: "move", src: spec, dst: spec, srcPath: "source.txt", dstPath: "source.txt", replace: true)))
        #expect(selfMove.state == "failed")
        #expect(try Data(contentsOf: root.appendingPathComponent("source.txt")) == payload)
        try Data("existing".utf8).write(to: root.appendingPathComponent("Folder/conflict.txt"))
        let conflict = try await wait(EngineClient.call(EngineRequest(op: "transferStart", action: "copy", src: spec, dst: spec, srcPath: "source.txt", dstPath: "Folder/conflict.txt", replace: false)))
        #expect(conflict.code == "exists")
        #expect(try String(contentsOf: root.appendingPathComponent("Folder/conflict.txt"), encoding: .utf8) == "existing")
        let moved = try await wait(EngineClient.call(EngineRequest(op: "transferStart", action: "move", src: spec, dst: spec, srcPath: "source.txt", dstPath: "Folder/moved.txt", replace: false)))
        #expect(moved.state == "completed")
        #expect(moved.sourcePresent == false)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("source.txt").path))
        #expect(try Data(contentsOf: root.appendingPathComponent("Folder/moved.txt")) == payload)
    }

    @Test func sftpRequiresTrustAndCopiesWithPinnedKey() async throws {
        var key = ""
        do {
            _ = try await EngineClient.call(EngineRequest(op: "probe", host: "127.0.0.1", port: "2222"))
            Issue.record("An untrusted server was accepted")
        } catch let failure as EngineFailure {
            #expect(failure.code == "fingerprint")
            #expect(failure.data?.fingerprint?.hasPrefix("SHA256:") == true)
            key = try #require(failure.data?.hostKey)
        }
        let spec = EngineSpec(kind: "sftp", host: "127.0.0.1", port: "2222", user: "fixture", pass: "fixture", hostKey: key)
        let listing = try await EngineClient.call(EngineRequest(op: "list", spec: spec, path: ""))
        #expect(listing.data?.items?.contains(where: { $0.name == "hello.txt" }) == true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let copied = try await wait(EngineClient.call(EngineRequest(op: "transferStart", action: "copy", src: spec, dst: EngineSpec(kind: "local", root: root.path), srcPath: "hello.txt", dstPath: "received.txt", replace: false)))
        #expect(copied.state == "completed")
        #expect(copied.sourcePresent == true)
        #expect(try String(contentsOf: root.appendingPathComponent("received.txt"), encoding: .utf8) == "hello from sftp\n")
    }

    @Test func smbListsAndCopiesOnIOS() async throws {
        let spec = EngineSpec(kind: "smb", host: "127.0.0.1", port: "1445", user: "fixture", pass: "fixture", share: "share")
        let listing = try await EngineClient.call(EngineRequest(op: "list", spec: spec, path: ""))
        #expect(listing.data?.items?.contains(where: { $0.name == "hello.txt" }) == true)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let copied = try await wait(EngineClient.call(EngineRequest(op: "transferStart", action: "copy", src: spec, dst: EngineSpec(kind: "local", root: root.path), srcPath: "hello.txt", dstPath: "received.txt", replace: false)))
        #expect(copied.state == "completed")
        #expect(copied.sourcePresent == true)
        #expect(try String(contentsOf: root.appendingPathComponent("received.txt"), encoding: .utf8) == "hello from smb\n")
        let remoteName = "upload-\(UUID().uuidString).txt"
        let uploaded = try await wait(EngineClient.call(EngineRequest(op: "transferStart", action: "copy", src: EngineSpec(kind: "local", root: root.path), dst: spec, srcPath: "received.txt", dstPath: remoteName, replace: false)))
        #expect(uploaded.state == "completed")
        let roundTrip = try await wait(EngineClient.call(EngineRequest(op: "transferStart", action: "copy", src: spec, dst: EngineSpec(kind: "local", root: root.path), srcPath: remoteName, dstPath: "roundtrip.txt", replace: false)))
        #expect(roundTrip.state == "completed")
        #expect(try Data(contentsOf: root.appendingPathComponent("roundtrip.txt")) == Data(contentsOf: root.appendingPathComponent("received.txt")))
        _ = try await EngineClient.call(EngineRequest(op: "delete", spec: spec, path: remoteName, isDir: false))
    }

    @Test func verifiedServicesCopyAcrossRemotesOnIOS() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = Data((0..<1048579).map { UInt8($0 % 251) })
        try payload.write(to: root.appendingPathComponent("source.bin"))
        let local = EngineSpec(kind: "local", root: root.path)
        var webdav = EngineSpec(kind: "webdav", user: "fixture", pass: "fixture")
        webdav.url = "http://127.0.0.1:18080/"
        var s3 = EngineSpec(kind: "s3", root: "wharf-native/compatible")
        s3.endpoint = "http://127.0.0.1:15000"; s3.region = "us-east-1"; s3.provider = "Other"
        s3.accessKey = "fixture-access"; s3.secretKey = "fixture-secret"
        var aws = s3; aws.root = "wharf-native/aws"; aws.provider = "AWS"
        let ftp = EngineSpec(kind: "ftp", host: "127.0.0.1", port: "12121", user: "fixture", pass: "fixture")
        let smb = EngineSpec(kind: "smb", host: "127.0.0.1", port: "1445", user: "fixture", pass: "fixture", share: "share")
        let specifications = [webdav, s3, aws, ftp, smb]
        let filename = "roundtrip-\(UUID().uuidString).bin"
        var source = local
        var sourceName = "source.bin"
        for (index, destination) in specifications.enumerated() {
            let copied = try await wait(EngineClient.call(EngineRequest(op: "transferStart", action: "copy", src: source, dst: destination, srcPath: sourceName, dstPath: filename, replace: false)))
            #expect(copied.state == "completed", "\(destination.kind): \(copied.error ?? "")")
            #expect(copied.sourcePresent == true)
            let listing = try await EngineClient.call(EngineRequest(op: "list", spec: destination, path: ""))
            #expect(listing.data?.items?.contains(where: { $0.name == filename }) == true)
            let receivedName = "received-\(index).bin"
            let downloaded = try await wait(EngineClient.call(EngineRequest(op: "transferStart", action: "copy", src: destination, dst: local, srcPath: filename, dstPath: receivedName, replace: false)))
            #expect(downloaded.state == "completed")
            #expect(try Data(contentsOf: root.appendingPathComponent(receivedName)) == payload)
            let collision = try await wait(EngineClient.call(EngineRequest(op: "transferStart", action: "copy", src: local, dst: destination, srcPath: "source.bin", dstPath: filename, replace: false)))
            #expect(collision.code == "exists")
            source = destination; sourceName = filename
        }
        for destination in specifications {
            _ = try await EngineClient.call(EngineRequest(op: "delete", spec: destination, path: filename, isDir: false))
        }
    }

}
