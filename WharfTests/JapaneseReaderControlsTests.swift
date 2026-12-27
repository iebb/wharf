import Combine
import CryptoKit
import Foundation
import Testing
@testable import Wharf

@Suite(.timeLimit(.minutes(1)))
struct JapaneseReaderControlsTests {
    private typealias Store = LyricModelStore
    private let support = URL.temporaryDirectory.appending(path: UUID().uuidString)
    private let names = ["CHANGES.txt", "LICENSE.md", "char_vocab.json", "encoder.raw", "kana_vocab.json",
                         "lexicon.deflate", "model_meta.json", "scorer.raw"]
    private var readerRoot: URL { support.appending(path: "WharfJapaneseReadings") }
    private var alignmentRoot: URL { support.appending(path: "WharfLyricModel") }
    private var store: Store { Store(applicationSupport: support, family: .readings) }

    // All payloads are tiny local fixtures. No transfer, network or real model is needed.
    private func fixture(_ names: [String], version: String = "fixture") -> Store.Manifest {
        func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        var package = Data()
        let files = names.map { name in
            let data = Data(name.utf8)
            package.append(data)
            return Store.File(name: name, bytes: Int64(data.count), sha256: digest(data))
        }
        let url = URL(string: "https://github.com/iebb/wharf-models/releases/download/fixture/data.wharfmodel")!
        return Store.Manifest(version: version, url: url, sha256: digest(package), files: files)
    }

    @discardableResult
    private func write(_ pin: Store.Manifest, to root: URL) throws -> URL {
        let directory = root.appending(path: "current").appending(path: pin.version)
        for file in pin.files {
            let url = directory.appending(path: file.name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(file.name.utf8).write(to: url)
        }
        return directory
    }

    @Test func exactWireLayoutIsBoundToFamilyAndReleaseOrigin() throws {
        let pin = fixture(names)
        try pin.validate(for: .readings)
        if let active = JapaneseReaderPin.current { try active.validate(for: .readings) }
        #expect(pin.requiredBytes == pin.bytes + 16 * 1_024 * 1_024)
        #expect(throws: Store.Failure.invalidManifest) { try pin.validate(for: .alignment) }
        #expect(throws: Store.Failure.invalidManifest) { try LyricModelPin.candidate.validate(for: .readings) }
        var reordered = names
        reordered.swapAt(2, 3)
        var wrongPath = names
        wrongPath[3] = "../encoder.raw"
        let wrongHost = URL(string: "https://example.invalid/iebb/wharf-models/releases/download/fixture/data.wharfmodel")!
        let foreign = Store.Manifest(version: pin.version, url: wrongHost, sha256: pin.sha256, files: pin.files)
        for invalid in [fixture(reordered), fixture(wrongPath), fixture(names + ["tokenizer"]),
                        fixture(Array(names.dropLast())), fixture(names, version: ".."), foreign] {
            #expect(throws: Store.Failure.invalidManifest) { try invalid.validate(for: .readings) }
        }
    }

    @Test func checkingAndRemovingEitherFamilyPreservesTheOtherTree() async throws {
        defer { try? FileManager.default.removeItem(at: support) }
        let alignment = Store(applicationSupport: support)
        let alignPin = fixture(LyricModelPin.candidate.files.map(\.name))
        let reader = store, pin = fixture(names)
        let aligned = try write(alignPin, to: alignmentRoot)
        let readings = try write(pin, to: readerRoot)
        for root in [alignmentRoot, readerRoot] {
            try FileManager.default.createDirectory(at: root.appending(path: "pending"), withIntermediateDirectories: true)
        }
        #expect(try await reader.installed(pin)?.path == readings.path)
        #expect(!FileManager.default.fileExists(atPath: readerRoot.appending(path: "pending").path))
        #expect(FileManager.default.fileExists(atPath: alignmentRoot.appending(path: "pending").path))
        #expect(try await alignment.installed(alignPin)?.path == aligned.path)
        try await reader.remove()
        #expect(try await reader.localModel(pin) == .missing)
        #expect(try await alignment.installed(alignPin)?.path == aligned.path)
        try write(pin, to: readerRoot)
        try await alignment.remove()
        #expect(try await reader.installed(pin)?.path == readings.path)
    }

    @Test func rejectsExtraDirectoryLinksTruncationAndBothDigestMismatches() async throws {
        defer { try? FileManager.default.removeItem(at: support) }
        let reader = store, pin = fixture(names)
        let directory = try write(pin, to: readerRoot)
        let manager = FileManager.default
        let tokenizer = directory.appending(path: "tokenizer")
        try manager.createDirectory(at: tokenizer, withIntermediateDirectories: false)
        await #expect(throws: Store.Failure.layout) { _ = try await reader.installed(pin) }
        try manager.removeItem(at: tokenizer)
        let wrongDigest = Store.Manifest(version: pin.version, url: pin.url, sha256: String(repeating: "0", count: 64), files: pin.files)
        await #expect(throws: Store.Failure.checksum) { _ = try await reader.installed(wrongDigest) }
        let file = directory.appending(path: "encoder.raw"), outside = support.appending(path: "copy")
        try manager.moveItem(at: file, to: outside)
        try manager.createSymbolicLink(at: file, withDestinationURL: outside)
        await #expect(throws: Store.Failure.layout) { _ = try await reader.installed(pin) }
        try manager.removeItem(at: file)
        try manager.linkItem(at: outside, to: file)
        await #expect(throws: Store.Failure.layout) { _ = try await reader.installed(pin) }
        try manager.removeItem(at: file)
        try Data([0]).write(to: file)
        await #expect(throws: Store.Failure.length) { _ = try await reader.installed(pin) }
        try Data(repeating: 0, count: "encoder.raw".utf8.count).write(to: file)
        await #expect(throws: Store.Failure.checksum) { _ = try await reader.installed(pin) }
        #expect(try await reader.localModel(pin) == .corrupt)
    }

    @MainActor @Test func availabilityAndRefreshAreLocalOnly() async throws {
        defer { try? FileManager.default.removeItem(at: support) }
        for unavailable in [nil, LyricModelPin.current] {
            let model = JapaneseReaderModel(manifest: unavailable, applicationSupport: support)
            #expect(!model.isAvailable)
            await #expect(throws: JapaneseReaderModel.Failure.unavailable) { _ = try await model.requireModel(allowDownload: false) }
        }
        let pin = fixture(names)
        let model = JapaneseReaderModel(manifest: pin, applicationSupport: support)
        await model.refresh()
        #expect(model.isAvailable && !model.installed && !model.checking && !model.busy)
        #expect(!model.beginUse())
        await #expect(throws: JapaneseReaderModel.Failure.notInstalled) { _ = try await model.requireModel(allowDownload: false) }
        #expect(!FileManager.default.fileExists(atPath: readerRoot.path))
        try write(fixture(names, version: "older"), to: readerRoot)
        await model.refresh()
        #expect(model.localModel == .otherVersion && !model.installed)
        await model.remove()
        #expect(!FileManager.default.fileExists(atPath: readerRoot.path))
    }

    @MainActor @Test func removingAReaderClearsOptInAndReinstallationAloneDoesNotRestoreIt() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: support)
        }
        let pin = fixture(names)
        try write(pin, to: readerRoot)
        let model = JapaneseReaderModel(manifest: pin, applicationSupport: support)
        let preference = JapaneseReadingPreference(model: model, defaults: defaults)
        await model.refresh()
        #expect(model.installed && !preference.enabled)
        #expect(preference.enableIfInstalled())
        #expect(model.beginUse())
        await model.remove()
        #expect(preference.enabled && model.installed)
        model.endUse()
        await model.remove()
        #expect(!preference.enabled && !model.installed)
        try write(pin, to: readerRoot)
        await model.refresh()
        #expect(model.installed && !preference.enabled)
        let reopened = JapaneseReadingPreference(model: model, defaults: defaults)
        #expect(!reopened.enabled)
        #expect(reopened.enableIfInstalled())
        try FileManager.default.removeItem(at: readerRoot)
        await model.refresh()
        #expect(!model.installed && !reopened.enabled)
        #expect(!FileManager.default.fileExists(atPath: readerRoot.path))
    }

    @MainActor @Test func cancellationDoesNotLatchAndUseExcludesRemoval() async throws {
        defer { try? FileManager.default.removeItem(at: support) }
        let pin = fixture(names)
        let folder = try write(pin, to: readerRoot)
        let model = JapaneseReaderModel(manifest: pin, applicationSupport: support)
        await model.refresh()
        let observation = model.$checking.dropFirst().sink { if $0 { model.cancel() } }
        await #expect(throws: CancellationError.self) { _ = try await model.requireModel(allowDownload: false) }
        observation.cancel()
        #expect(!model.busy && model.phase == .idle && model.failure == nil)
        let verified = try await model.requireModel(allowDownload: false)
        #expect(verified.path == folder.path)
        #expect(model.beginUse())
        #expect(model.inUse && model.busy)
        #expect(!model.beginUse())
        await #expect(throws: JapaneseReaderModel.Failure.busy) { _ = try await model.requireModel(allowDownload: false) }
        await model.remove()
        #expect(model.installed && FileManager.default.fileExists(atPath: folder.path))
        model.endUse()
        try Data([0]).write(to: folder.appending(path: "scorer.raw"))
        await #expect(throws: JapaneseReaderModel.Failure.verification) { _ = try await model.requireModel(allowDownload: false) }
        #expect(!model.installed && model.failure == .verification)
        await model.remove()
        #expect(!model.busy && model.failure == nil && !FileManager.default.fileExists(atPath: readerRoot.path))
    }
}
