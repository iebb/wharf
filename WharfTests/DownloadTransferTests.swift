import Foundation
import Testing
import WharfTelegram
@testable import Wharf

struct DownloadTransferTests {
    private let name = "Unrecognised format (例).wharfdata"
    private let source = LocationRef.connection(UUID())

    private func telegramPaths() throws -> (String, String, String) {
        let folder = TelegramFolder(peer: TelegramPeer(kind: .user, id: 419))
        let directory = try TelegramRoute.folder(folder).component()
        let first = try TelegramRoute.media(TelegramMediaID(folder: folder, messageID: 17)).appending(to: directory)
        let second = try TelegramRoute.media(TelegramMediaID(folder: folder, messageID: 18)).appending(to: directory)
        return (directory, first, second)
    }

    private func job(sourcePath: String? = nil, state: String = "completed", intent: TransferIntent? = .download) -> TransferJob {
        TransferJob(id: "download-test", action: "copy", name: name, source: source, sourcePath: sourcePath ?? "Remote/\(name)",
                    sourceLabel: "Fixture", destination: .local, destinationDirectory: "Downloads chosen by user",
                    destinationName: name, destinationLabel: "On My iPhone", state: state, bytes: 0, total: 0,
                    message: "", code: "", sourcePresent: true, destinationExists: true, newNames: [], replace: false,
                    intent: intent)
    }

    @Test func intentRoundTripsAndLegacyRecordsStillDecode() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var original = job()
        original.savedFileIdentity = DownloadFileIdentity(device: 17, inode: 89, changedSeconds: 12, changedNanoseconds: 34)
        let data = try encoder.encode(original)
        let decoded = try decoder.decode(TransferJob.self, from: data)
        #expect(decoded.intent == .download)
        #expect(decoded.savedFileIdentity == original.savedFileIdentity)
        #expect(decoded.action == "copy")
        #expect(decoded.sourcePath == original.sourcePath)
        #expect(decoded.destinationDirectory == original.destinationDirectory)
        #expect(decoded.destinationName == name)

        var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old.removeValue(forKey: "savedFileIdentity")
        let preIdentityDownload = try decoder.decode(TransferJob.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(preIdentityDownload.intent == .download)
        #expect(preIdentityDownload.savedFileIdentity == nil)
        #expect(preIdentityDownload.state == "completed")

        old.removeValue(forKey: "intent")
        let legacy = try decoder.decode(TransferJob.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(legacy.intent == nil)
        #expect(legacy.savedFileIdentity == nil)
        #expect(legacy.name == name)
    }

    @Test func duplicateTelegramFilenamesKeepBothMessageIdentitiesAndExactNames() throws {
        let (directory, first, second) = try telegramPaths()
        let alias = "selection-key-2"
        let plan = TransferPlan(action: "copy", name: name, source: source, sourceDirectory: directory,
                                additionalNames: [alias], sourcePaths: [name: first, alias: second],
                                sourceFileNames: [alias: name], intent: .download)
        #expect(plan.files.map(\.name) == [name, name])
        #expect(plan.files.map(\.suggestedName) == [name, name])
        #expect(plan.files.compactMap(\.path) == [first, second])
        #expect(plan.files[0] != plan.files[1])

        let copy = TransferPlan(action: "copy", name: name, source: source, sourceDirectory: directory,
                                additionalNames: [alias], sourcePaths: [name: first, alias: second])
        #expect(copy.intent == nil)
        #expect(copy.files.map(\.name) == [name, alias])
    }

    @Test func explicitRetryRetainsLocalDirectoryAndExactSourceWithoutAReplaceDecision() throws {
        let (directory, _, route) = try telegramPaths()
        var failed = job(sourcePath: route, state: "failed")
        failed.destinationName = "Unrecognised format (例) 2.wharfdata"
        failed.replace = true
        let retry = TransferPlan.retrying(failed)
        #expect(retry.intent == .download)
        #expect(retry.sourceDirectory == directory)
        #expect(retry.files.first?.path == route)
        #expect(retry.files.first?.name == name)
        #expect(retry.retryDirectory == failed.destinationDirectory)
        #expect(retry.files.first?.suggestedName == failed.destinationName)

        failed.intent = nil
        let legacy = TransferPlan.retrying(failed)
        #expect(legacy.intent == nil)
        #expect(legacy.retryDirectory == nil)
        #expect(legacy.files.first?.suggestedName == name)
    }

    @Test func onlyVerifiedCompletedLocalFilesHaveAShowInFolderTarget() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var completed = job()
        let folder = root.appendingPathComponent(completed.destinationDirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(name)
        #expect(DownloadDestination.confirmedFileIdentity(completed, root: root) == nil)

        try Data().write(to: target) // A real zero-byte file, not a missing file or directory.
        #expect(DownloadDestination.completedFile(completed, root: root) == nil) // Legacy Download has no saved identity.
        completed.savedFileIdentity = try #require(DownloadDestination.confirmedFileIdentity(completed, root: root))
        #expect(DownloadDestination.completedFile(completed, root: root)?.path == target.resolvingSymlinksInPath().path)
        for state in ["failed", "canceled", "waiting", "copying"] {
            var unfinished = completed
            unfinished.state = state
            // An existing file is not completion; it could be a collision or leftover.
            #expect(DownloadDestination.completedFile(unfinished, root: root) == nil)
        }
        completed.destination = .folder(UUID())
        #expect(DownloadDestination.completedFile(completed, root: root) == nil)
        completed.destination = .local
        completed.total = 5
        #expect(DownloadDestination.confirmedFileIdentity(completed, root: root) == nil)
        try Data([0, 255, 4, 10, 25]).write(to: target)
        completed.savedFileIdentity = try #require(DownloadDestination.confirmedFileIdentity(completed, root: root))
        #expect(DownloadDestination.completedFile(completed, root: root)?.lastPathComponent == name)

        try FileManager.default.removeItem(at: target)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        #expect(DownloadDestination.completedFile(completed, root: root) == nil)
    }

    @Test func localDestinationRejectsTraversalAndSymbolicLinks() throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = sandbox.appendingPathComponent("Root", isDirectory: true)
        let alternative = sandbox.appendingPathComponent("Outside root", isDirectory: true)
        defer { try? fm.removeItem(at: sandbox) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: alternative, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: root.appendingPathComponent("Link"), withDestinationURL: alternative)
        #expect(DownloadDestination.directoryURL(root: root, path: "") != nil)
        for directory in ["../Outside root", "./", "/", "Link", "Folder//Other", "Folder\\Other"] {
            #expect(DownloadDestination.directoryURL(root: root, path: directory) == nil)
        }
        var completed = job()
        completed.destinationDirectory = "Link"
        #expect(DownloadDestination.confirmedFileIdentity(completed, root: root) == nil)
        completed.destinationDirectory = ""
        let outsideFile = alternative.appendingPathComponent(name)
        let localLink = root.appendingPathComponent(name)
        try Data().write(to: outsideFile)
        try fm.createSymbolicLink(at: localLink, withDestinationURL: outsideFile)
        #expect(DownloadDestination.confirmedFileIdentity(completed, root: root) == nil)
        #expect(!DownloadDestination.hasExactRegularFile(named: name, in: root))
        try fm.removeItem(at: outsideFile)
        #expect(DownloadDestination.entryExists(localLink))
    }

    @Test func replaceRequiresAFreshExactBasename() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let original = "Report.wharfdata"
        let changed = "report.wharfdata"
        let file = root.appendingPathComponent(original)
        let intermediate = root.appendingPathComponent("Intermediate.wharfdata")
        let updatedFile = root.appendingPathComponent(changed)
        try Data().write(to: file)
        #expect(DownloadDestination.hasExactRegularFile(named: original, in: root))
        #expect(!DownloadDestination.hasExactRegularFile(named: changed, in: root))

        // Rename through a distinct name so this works on both volume types.
        try fm.moveItem(at: file, to: intermediate)
        try fm.moveItem(at: intermediate, to: updatedFile)
        #expect(!DownloadDestination.hasExactRegularFile(named: original, in: root))
        #expect(DownloadDestination.hasExactRegularFile(named: changed, in: root))
        #expect(!DownloadDestination.hasExactRegularFile(named: changed, in: root.appendingPathComponent("Missing")))
    }

    @Test func sameSizeReplacementDoesNotRevealAsAnOlderDownload() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        var first = job()
        first.total = 3
        let folder = root.appendingPathComponent(first.destinationDirectory, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let target = folder.appendingPathComponent(name)
        let modification = Date(timeIntervalSince1970: 1_750_000_000)
        try Data([1, 2, 3]).write(to: target, options: .atomic)
        try fm.setAttributes([.modificationDate: modification], ofItemAtPath: target.path)
        first.savedFileIdentity = try #require(DownloadDestination.confirmedFileIdentity(first, root: root))
        let persisted = try JSONDecoder().decode(TransferJob.self, from: JSONEncoder().encode(first))
        #expect(DownloadDestination.completedFile(persisted, root: root) != nil)

        try Data([4, 5, 6]).write(to: target, options: .atomic)
        try fm.setAttributes([.modificationDate: modification], ofItemAtPath: target.path)
        var second = first
        second.id = "replacement"
        second.savedFileIdentity = try #require(DownloadDestination.confirmedFileIdentity(second, root: root))
        #expect(persisted.id != second.id)
        #expect(persisted.state == "completed")
        #expect(DownloadDestination.completedFile(persisted, root: root) == nil)
        #expect(DownloadDestination.completedFile(second, root: root) != nil)
    }

    @Test func downloadRecoveryDoesNotGuessTheCause() {
        #expect(FileText.downloadFailure(code: "disk-full", message: "internal") ==
                "There isn’t enough free space on this device. Free up some space, then try again.")
        #expect(FileText.downloadFailure(code: "source-denied", message: "internal") ==
                "You don’t have permission to copy this file.")
        #expect(FileText.downloadFailure(code: "denied", message: "Access could not be confirmed.") == "Access could not be confirmed.")
        #expect(FileText.downloadFailure(code: "other", message: "") == nil)
    }
}
