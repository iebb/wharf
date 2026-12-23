import AVFoundation
import Foundation
import Testing
@testable import Wharf
@testable import WharfTelegram

/// No registry, credentials, network, real account or shared container.
private actor DownloadProbe: TelegramMusicDownloadService {
    let original: TelegramMediaItem
    let bytes: Data
    var result: TelegramMediaItem
    private(set) var offsets: [Int64] = []
    private(set) var checks = 0
    var short = false

    init(_ item: TelegramMediaItem, bytes: Data) {
        original = item
        result = item
        self.bytes = bytes
    }
    func change(_ item: TelegramMediaItem) { result = item }
    func truncate() { short = true }
    func musicExportItem(_ id: TelegramMediaID, expectedAccountID: Int64, expectedAudioRevision: String,
                         renditionID: UUID) async throws -> TelegramMediaItem {
        #expect(id == original.id)
        #expect(expectedAccountID == 42)
        #expect(expectedAudioRevision == original.audio?.revisionKey)
        #expect(renditionID == original.audio?.rendition?.id)
        checks += 1
        return result
    }
    func read(_ id: TelegramMediaID, offset: Int64, length: Int, purpose: TelegramReadPurpose,
              expectedAccountID: Int64?, expectedAudioRevision: String?, rendition: TelegramAudioRendition?) async throws -> Data {
        #expect(purpose == .export)
        #expect(id == original.id)
        #expect(expectedAccountID == 42)
        #expect(expectedAudioRevision == original.audio?.revisionKey)
        #expect(rendition === original.audio?.rendition)
        offsets.append(offset)
        return bytes.subdata(in: Int(offset)..<(Int(offset) + length - (short ? 1 : 0)))
    }
}

@MainActor @Suite(.serialized)
struct TelegramMusicDownloadTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let connection = UUID()
    private let name = "Fictional.wav"
    private let saved = "Fictional 2.wav"
    private let revision = "synthetic-version"
    private let media = TelegramMediaID(folder: TelegramFolder(peer: TelegramPeer(kind: .channel, id: 7, accessHash: 987654321), topicID: 9),
                                        messageID: 11, attachment: "document:13")
    // A generated mono PCM WAV longer than one upload.getFile block.
    private var payload: Data {
        let length = UInt32(512 * 1024)
        let words: [UInt32] = [0x46464952, length + 36, 0x45564157, 0x20746D66, 16, 0x00010001, 44100, 88200,
                                0x00100002, 0x61746164, length]
        return words.map(\.littleEndian).withUnsafeBytes { Data($0) } + Data(repeating: 0, count: Int(length))
    }

    private func fixture() throws -> (AppModel, EngineItem, TelegramMediaItem, TelegramMusicDownload.Source) {
        let model = AppModel(isolatedRoot: root)
        model.connections = [Connection(id: connection, name: "Fixture", service: .telegram, address: "", port: nil, user: "42",
                                        share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "")]
        model.saveConnections()
        let chat = TelegramChat(peer: media.folder.peer, kind: .supergroup, title: "Fictional chat", isArchived: false,
                                isForum: true, isProtected: false, canSendMedia: true)
        model.telegramCache.chats[TelegramCache.key(connection, TelegramCache.peerKey(chat.peer))] = chat
        let login = try #require(model.telegramBrowseSession(.connection(connection)))
        var audio = TelegramAudioMetadata(revisionKey: revision)
        audio.rendition = TelegramAudioRendition(accountID: 42, generation: 1, revision: revision)
        let item = TelegramMediaItem(id: media, kind: .audio, fileName: name, size: Int64(payload.count), mimeType: "audio/wav",
                                     date: Date(timeIntervalSince1970: 0), hasThumbnail: false, isProtected: false, audio: audio)
        let directory = try TelegramRoute.folder(media.folder).component()
        let row = try TelegramEngineAdapter.engineItem(item, root: directory, session: login)
        return (model, row, item, try TelegramMusicDownload.Source(row, session: login, directory: directory, model: model))
    }

    @Test func exactSelectionThroughKeepBothQueueAndColdLocalReadback() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, row, item, song) = try fixture()
        let probe = DownloadProbe(item, bytes: payload)
        _ = try await song.item(using: probe)
        let directory = song.binding.directory
        let folder = model.localRoot.appendingPathComponent("Music", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let existing = folder.appendingPathComponent(name)
        try Data([55]).write(to: existing)
        let plan = TransferPlan(action: "copy", name: row.id, source: .connection(connection), sourceDirectory: directory,
                                sourcePaths: [row.id: row.path], sourceFileNames: [row.id: name], intent: .download,
                                telegramDownloadSession: song.binding.session, telegramMusic: [row.path: song])
        let file = try #require(plan.files.first)
        let rules = model.nameRules(for: .local, directory: "Music")
        let chosen = rules.keepBoth(file.name, reserved: [rules.key(file.name)])
        #expect(chosen == saved)
        var admitted: EngineRequest?
        model.transferStart = { request in
            admitted = request
            return EngineResponse(ok: true, data: EngineData(id: "telegram-queued"))
        }
        try await model.startTransfer(action: plan.action, name: file.name, source: plan.source, sourceDirectory: directory,
                                      destination: .local, destinationDirectory: "Music", replace: false, destinationName: chosen,
                                      sourcePath: file.path, intent: plan.intent, telegramDownloadSession: plan.telegramDownloadSession,
                                      telegramMusic: file.path.flatMap { plan.telegramMusic[$0] })
        let request = try #require(admitted)
        let download = try #require(request.telegramMusicDownload)
        #expect(download.matches(request))
        var changed = request
        changed.replace = true
        #expect(!download.matches(changed))
        let interrupted = AppModel(isolatedRoot: root)
        let queued = try #require(interrupted.transfers.first)
        #expect(queued.state == "failed" && queued.code == "interrupted")
        #expect(interrupted.retry(queued) == nil)
        let history = String(decoding: try JSONEncoder().encode(queued), as: UTF8.self)
        #expect(!history.contains("tg1-") && !history.contains(revision) && !history.contains("Fictional chat"))
        let live = try await song.item(using: probe)
        let stage = root.appendingPathComponent("stage.wav")
        let version = try await download.stage(live, using: probe, at: stage) { _ in }
        let identity = try await download.publish(stage, version: version, using: probe)
        let offsets = await probe.offsets
        let checks = await probe.checks
        #expect(offsets == [0, 524288])
        #expect(checks == 3)
        model.transferStatus = { _ in
            EngineData(state: "completed", bytes: item.size, total: item.size, hasTotal: true, telegramDownloadIdentity: identity)
        }
        await model.refreshTransfers()
        let restored = AppModel(isolatedRoot: root)
        restored.revokeTelegramMusic(connection, peer: media.folder.peer)
        restored.telegramCache.closing.insert(connection)
        restored.connections = []
        let completed = try #require(restored.transfers.first)
        let local = try #require(DownloadDestination.completedFile(completed, root: restored.localRoot))
        #expect(local.lastPathComponent == saved)
        #expect(try Data(contentsOf: local) == payload)
        #expect(try Data(contentsOf: existing) == Data([55]))
        let localTrack = FileRef(location: .local, directory: "Music", name: saved, size: item.size)
        let player = PlaybackController(model: restored)
        player.player.isMuted = true
        defer { player.close() }
        try #require(player.start([localTrack], at: 0))
        let deadline = ContinuousClock.now + .seconds(10)
        while player.elapsed < 0.3, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        #expect(player.elapsed >= 0.3 && player.current?.location == .local && player.offlineEntryID == nil)
        #expect(DownloadDestination.completedFile(completed, root: restored.localRoot) == local)
        player.close()
        await restored.mediaHistory.waitForPersistence()
    }

    @Test func pickerCannotSubstituteASecondMessageOrAReusedLogin() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, row, _, song) = try fixture()
        model.transferStart = { _ in Issue.record("A stale confirmation reached the engine"); throw CancellationError() }
        func enqueue(_ path: String) async throws {
            try await model.startTransfer(action: "copy", name: name, source: .connection(connection), sourceDirectory: song.binding.directory,
                                          destination: .local, destinationDirectory: "", replace: false, sourcePath: path, intent: .download,
                                          telegramDownloadSession: song.binding.session, telegramMusic: song)
        }
        var other = media
        other.messageID += 1
        let sibling = try TelegramRoute.media(other).appending(to: song.binding.directory)
        await #expect(throws: EngineFailure.self) { try await enqueue(sibling) }
        model.telegramCache.invalidateBrowseSession(connection)
        await #expect(throws: EngineFailure.self) { try await enqueue(row.path) }
        #expect(model.transfers.isEmpty)
    }

    enum Change: CaseIterable, Sendable { case owner, sameOwnerNewLogin, protected, wrongTopic, revision, token, changedStage, collision, missingChat }

    @Test(arguments: Change.allCases)
    func revalidatesAfterStagingAndNeverOverwrites(_ change: Change) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, _, item, song) = try fixture()
        let probe = DownloadProbe(item, bytes: payload)
        let target = model.localRoot.appendingPathComponent(name)
        let stage = root.appendingPathComponent("stage.wav")
        let download = try TelegramMusicDownload(source: song, root: model.localRoot, path: "", name: name)
        let version = try await download.stage(item, using: probe, at: stage) { _ in }
        var changed = item
        switch change {
        case .owner: model.connections[0].user = "44"
        case .sameOwnerNewLogin: model.telegramCache.invalidateBrowseSession(connection)
        case .protected: changed.isProtected = true
        case .wrongTopic: changed.id.folder.topicID = 8
        case .revision: changed.audio?.revisionKey = "different"
        case .token: changed.audio?.rendition = TelegramAudioRendition(accountID: 42, generation: 2, revision: revision)
        case .changedStage: try Data(repeating: 5, count: payload.count).write(to: stage, options: .atomic)
        case .collision: try Data([88]).write(to: target)
        case .missingChat: model.telegramCache.chats.removeAll()
        }
        await probe.change(changed)
        let installed = try? await download.publish(stage, version: version, using: probe)
        #expect(installed == nil)
        if change == .collision { #expect(try Data(contentsOf: target) == Data([88])) }
        else { #expect(!FileManager.default.fileExists(atPath: target.path)) }
    }

    @Test(arguments: [false, true])
    func stopsAtFirstShortOrInvalidatedChunk(_ short: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, _, item, song) = try fixture()
        let probe = DownloadProbe(item, bytes: payload)
        if short { await probe.truncate() }
        let download = try TelegramMusicDownload(source: song, root: model.localRoot, path: "", name: name)
        let stage = root.appendingPathComponent("stage.wav")
        let result = try? await download.stage(item, using: probe, at: stage) { _ in
            item.audio?.rendition?.invalidate(notify: false)
        }
        let offsets = await probe.offsets
        #expect(result == nil)
        #expect(offsets == [0])
        #expect(!FileManager.default.fileExists(atPath: model.localRoot.appendingPathComponent(name).path))
    }

    @Test func damagedBytesAreNotMusicEvenWithMatchingSizeAndTitle() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, _, item, song) = try fixture()
        let probe = DownloadProbe(item, bytes: Data(repeating: 0, count: payload.count))
        let download = try TelegramMusicDownload(source: song, root: model.localRoot, path: "", name: name)
        let stage = root.appendingPathComponent("stage.wav")
        let result = try? await download.stage(item, using: probe, at: stage) { _ in }
        #expect(result == nil)
        #expect(!FileManager.default.fileExists(atPath: model.localRoot.appendingPathComponent(name).path))
    }

    @Test func olderDownloadsNeverBorrowAChatFromTheCurrentLogin() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, row, _, _) = try fixture()
        let job = TransferJob(id: "telegram-older", action: "copy", name: name, source: .connection(connection),
                              sourcePath: row.path, sourceLabel: "Private account name", destination: .local,
                              destinationDirectory: "", destinationName: name, destinationLabel: model.deviceName,
                              state: "failed", bytes: 0, message: "", code: "interrupted", newNames: [],
                              replace: false, intent: .download)
        model.transfers = [job]
        model.saveTransfers()
        let restored = AppModel(isolatedRoot: root)
        let old = try #require(restored.transfers.first)
        var calls = 0
        for account in ["42", "55"] {
            restored.connections[0].user = account
            #expect(!restored.canRetry(old))
            #expect(restored.retry(old) == nil)
            for spoken in [false, true] {
                let text = TransferText.telegramDownload(old, model: restored, spoken: spoken) { _, _ in
                    calls += 1
                    return "Private chat"
                }
                #expect(text == String(localized: "From \(String(localized: "Telegram"))"))
            }
        }
        #expect(calls == 0)
    }

    @Test func onlyNewSendsToThisExactTopicCanRefreshItsSongListing() throws {
        let place = LocationRef.connection(connection)
        let path = try TelegramRoute.folder(media.folder).component()
        var sent = TransferJob(id: "sent", action: "copy", name: name, source: .local,
                               sourcePath: name, sourceLabel: "Local", destination: place,
                               destinationDirectory: path, destinationName: name, destinationLabel: "Example",
                               state: "completed", bytes: 100, message: "", code: "", newNames: [], replace: false)
        var downloaded = sent
        downloaded.id = "downloaded"
        downloaded.destination = .local
        var differentLogin = sent
        differentLogin.id = "other-login"
        differentLogin.destination = .connection(UUID())
        var anotherTopic = sent
        anotherTopic.id = "other-topic"
        anotherTopic.destinationDirectory = try TelegramRoute.folder(TelegramFolder(peer: media.folder.peer, topicID: 19)).component()
        let unrelated = [downloaded, differentLogin, anotherTopic]
        #expect(TelegramListingRequest.completedSends(unrelated + [sent], to: place, path: path) == Set([sent.id]))
        sent.state = "waiting"
        #expect(TelegramListingRequest.completedSends(unrelated + [sent], to: place, path: path).isEmpty)
    }

    @Test func queuedNonMusicDownloadCanRetryOnlyUnderOriginalAccount() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (model, _, _, song) = try fixture()
        let location = LocationRef.connection(connection)
        let path = try TelegramRoute.media(TelegramMediaID(folder: media.folder, messageID: 44, attachment: "document:18"))
            .appending(to: song.binding.directory)
        model.transferStart = { request in
            #expect(request.telegramMusicDownload == nil)
            return EngineResponse(ok: true, data: EngineData(id: "telegram-other"))
        }
        try await model.startTransfer(action: "copy", name: "Example.txt", source: location, sourceDirectory: song.binding.directory,
                                      destination: .local, destinationDirectory: "", replace: false, sourcePath: path, intent: .download,
                                      telegramDownloadSession: song.binding.session)
        let restored = AppModel(isolatedRoot: root)
        let failed = try #require(restored.transfers.first)
        let plan = try #require(restored.retry(failed))
        #expect(plan.telegramDownloadSession == restored.telegramBrowseSession(location))
        restored.connections[0].user = "55"
        #expect(restored.retry(failed) == nil)
        for spoken in [false, true] {
            let source = TransferText.telegramDownload(failed, model: restored, spoken: spoken) { _, _ in
                Issue.record("A stale download consulted the replacement chat")
                return "Private chat"
            }
            #expect(source == TransferText.source(label: "Telegram", directory: "", chat: "Telegram", spoken: spoken))
        }
        restored.transferStart = { _ in Issue.record("A different account received the retry"); throw CancellationError() }
        await #expect(throws: EngineFailure.self) {
            try await restored.startTransfer(action: plan.action, name: plan.name, source: location, sourceDirectory: plan.sourceDirectory,
                                              destination: .local, destinationDirectory: "", replace: false, sourcePath: path, intent: .download,
                                              retrying: plan.retryJob, telegramDownloadSession: plan.telegramDownloadSession)
        }
    }
}
