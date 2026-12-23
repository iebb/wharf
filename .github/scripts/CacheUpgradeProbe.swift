// Copied into disposable Simulator build inputs only. Runs on the ordinary
// window's model, with the real stores, defaults, polling and scene lifecycle.
#if DEBUG && targetEnvironment(simulator) && WHARF_UPGRADE_CHECK
import AVFoundation
import Foundation
import UIKit
import WharfTelegram

@MainActor
enum CacheUpgradeProbe {
    private struct Mismatch: Error {
        let line: UInt8
        init(line: UInt = #line) { self.line = UInt8(clamping: line) }
    }
    private static let account = TelegramAccount(userID: 42, displayName: "Example")
    private static let folders = [TelegramDialogFilter(id: 3, title: "Example")]
    private static let song = "Tone.m4a"
    private static let limit = "offlinePlaybackCacheLimitBytes"
    private static var started = false
    static var polled = false

    static func run(_ model: AppModel) async {
        let env = ProcessInfo.processInfo.environment
        guard !started, let nonce = env["WHARF_UPGRADE_CHECK"], UUID(uuidString: nonce) != nil else { return }
        started = true
        let result = URL.cachesDirectory.appending(path: "upgrade-" + nonce)
        do {
            guard !TelegramAppIdentity.isPresent, model.publishesSharedPlaces else { throw Mismatch() }
            let seed = env["WHARF_UPGRADE_SEED"] == "1"
            if seed {
                #if WHARF_UPGRADE_SEED
                try await populate(model)
                #else
                throw Mismatch()
                #endif
            }
            // Wait for activation and the initial transfer poll, then check
            // restored objects, not just the existence of their backing files.
            for _ in 0..<100 {
                if polled && UIApplication.shared.applicationState == .active && !model.isPollingTransfers { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard polled && !model.isPollingTransfers else { throw Mismatch() }
            try await Task.sleep(for: .seconds(3))
            try await verify(model, seed: seed)
            try Data([1]).write(to: result, options: .atomic)
        } catch {
            try? Data([(error as? Mismatch)?.line ?? 0]).write(to: result, options: .atomic)
        }
    }

    #if WHARF_UPGRADE_SEED
    // Only the original install can create data. As in LocalPlaylistTests,
    // bind a fictional row without opening a chat, a socket or a provider.
    private static func populate(_ model: AppModel) async throws {
        let defaults = UserDefaults.standard
        let lists = model.localPlaylists, history = model.mediaHistory
        await lists.waitForPersistence()
        await history.waitForPersistence()
        guard model.connections.isEmpty, model.transfers.isEmpty, lists.playlists.isEmpty,
              history.entries.isEmpty, defaults.object(forKey: limit) == nil,
              model.offlinePlayback.limitBytes == 4_000_000_000 else { throw Mismatch() }
        model.offlinePlayback.setLimit(0)
        defaults.set("dark", forKey: "appearance")
        defaults.set("grid", forKey: "home.view")
        let id = UUID()
        try model.saveTelegramConnection(id: id, account: account)
        let source = LocationRef.connection(id)
        guard let login = model.telegramBrowseSession(source) else { throw Mismatch() }
        model.telegramCache.updateFolders(folders, session: login)
        defaults.set("3", forKey: TelegramFolderTabs.key(id))

        let archive = model.localRoot.appending(path: "Archive", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: false)
        try Data(UUID().uuidString.utf8).write(to: archive.appending(path: "Carryover.txt"), options: .withoutOverwriting)
        try FileManager.default.createDirectory(at: archive.appending(path: "Empty"), withIntermediateDirectories: false)
        let url = model.localRoot.appending(path: song)
        guard !DownloadDestination.entryExists(url) else { throw Mismatch() }
        try await DebugMediaFixtures.writeAudio(to: url, seconds: 5, frequency: 440, tags: [])
        guard let version = DownloadDestination.version(at: url) else { throw Mismatch() }
        let stamp = Date(timeIntervalSince1970: Double(version.modifiedSeconds)).ISO8601Format()
        let file = FileRef(location: .local, directory: "", name: song, size: version.size, modTime: stamp)
        guard let local = lists.track(for: file, version: version) else { throw Mismatch() }
        let playlist = try await lists.create(name: "Example", adding: local)
        let folder = TelegramFolder(peer: TelegramPeer(kind: .basicGroup, id: 17))
        let directory = try TelegramRoute.folder(folder).component()
        let route = TelegramRoute.media(TelegramMediaID(folder: folder, messageID: 14, attachment: "document:304"))
        let handle = try route.component()
        let binding = TelegramMusicBinding(session: login, directory: directory, handle: handle,
                                           revision: "example", token: UUID(), isCurrent: { true })
        let audio = EngineAudioMetadata(title: "Tone", artist: nil, duration: 5, artworkKey: nil,
                                        revisionKey: binding.revision, binding: binding, allowsPlaylist: true)
        let remoteFile = FileRef(location: source, directory: directory, name: song,
                                 size: version.size, handle: handle, audio: audio)
        guard let remote = lists.track(for: remoteFile) else { throw Mismatch() }
        try await lists.add(remote, to: playlist)

        // Seed a completed download and history row, not a request to transfer
        // or play anything. Both must still resolve to this exact local inode.
        let job = TransferJob(id: UUID().uuidString, action: "copy", name: song, source: source,
                              sourcePath: try route.appending(to: directory), sourceLabel: "Example",
                              destination: .local, destinationDirectory: "", destinationName: song,
                              destinationLabel: model.deviceName, state: "completed", bytes: version.size,
                              total: version.size, message: "", code: "", sourcePresent: true,
                              destinationExists: true, newNames: [], replace: false,
                              savedFileIdentity: version.identity, intent: .download)
        // A failed download from before owner tracking must be retained, but
        // the new install must never make a retry using the current login.
        var failed = job
        failed.id = UUID().uuidString
        failed.state = "failed"
        failed.code = "interrupted"
        failed.bytes = 0
        failed.destinationName = "Interrupted.m4a"
        failed.destinationExists = false
        failed.savedFileIdentity = nil
        model.transfers = [job, failed]
        model.saveTransfers()
        history.begin(file, id: file.id)
        history.loaded(id: file.id, version: version, unprotected: true, title: "Tone",
                       artist: nil, duration: 5, seekable: true)
        history.sample(id: file.id, status: .playing, elapsed: 1)
        history.end(file.id)
    }
    #endif

    private static func verify(_ model: AppModel, seed: Bool) async throws {
        let lists = model.localPlaylists, history = model.mediaHistory
        await lists.waitForPersistence()
        await history.waitForPersistence()
        let defaults = UserDefaults.standard, cache = model.offlinePlayback
        guard UIApplication.shared.applicationState == .active,
              defaults.string(forKey: "appearance") == "dark", defaults.string(forKey: "home.view") == "grid",
              (defaults.object(forKey: limit) as? NSNumber)?.int64Value == 0, cache.limitBytes == 0,
              !cache.loadFailed, !cache.hasAdmittedWriter, cache.usedBytes == 0, cache.entries.isEmpty,
              model.offlineCacheJob == nil, model.activeTransferCount == 0, !model.transfersNeedSaving else { throw Mismatch() }
        guard model.connections.count == 1, let place = model.connections.first, place.service == .telegram,
              place.address == account.displayName, let login = model.telegramBrowseSession(.connection(place.id)),
              login.ownerID == account.userID, model.telegramCache.cachedFolders(login) == folders,
              defaults.string(forKey: TelegramFolderTabs.key(place.id)) == "3" else { throw Mismatch() }
        guard model.transfers.count == 2, let job = model.transfers.first, job.source == .connection(place.id),
              let saved = DownloadDestination.completedFile(job, root: model.localRoot), saved.lastPathComponent == song else { throw Mismatch() }
        guard history.entries.count == 1, let row = history.entries.first, history.isPlayable(row), row.elapsed == 1,
              row.version == DownloadDestination.version(at: saved) else { throw Mismatch() }
        guard !lists.loadFailed, lists.playlists.count == 1, let list = lists.playlists.first, list.name == "Example",
              list.tracks.count == 2, list.tracks[0].localVersion == row.version,
              list.tracks[1].connection == place.id, !list.tracks[1].ownerChanged(in: model) else { throw Mismatch() }
        guard let interrupted = model.transfers.last, interrupted.state == "failed",
              interrupted.source == job.source, interrupted.sourcePath == job.sourcePath,
              interrupted.intent == .download, interrupted.savedFileIdentity == nil else { throw Mismatch() }
        #if !WHARF_UPGRADE_SEED
        guard !model.canRetry(interrupted), model.retry(interrupted) == nil else { throw Mismatch() }
        var lookups = 0
        for record in [job, interrupted] {
            for spoken in [false, true] {
                let source = TransferText.telegramDownload(record, model: model, spoken: spoken) { _, _ in
                    lookups += 1
                    return "Unexpected lookup"
                }
                guard source == TransferText.source(label: "Telegram", directory: "", chat: "Telegram", spoken: spoken),
                      lookups == 0 else { throw Mismatch() }
            }
        }
        #endif
        // A saved identity is not a live login. No service credentials are ever
        // provisioned, so cold restore must keep the remote reference masked.
        if !seed, list.tracks[1].isCurrent(in: model) { throw Mismatch() }
        let plan = try await lists.selection(list, startingAt: nil)
        guard plan.index == 0, plan.entries.first?.track == list.tracks[0],
              seed || plan.entries.count == 1 else { throw Mismatch() }
    }
}
#endif
