import CryptoKit
import Darwin
import Foundation
import WharfTelegram

protocol TelegramMusicDownloadService: Sendable {
    func musicExportItem(_ id: TelegramMediaID, expectedAccountID: Int64, expectedAudioRevision: String,
                         renditionID: UUID) async throws -> TelegramMediaItem
    func read(_ id: TelegramMediaID, offset: Int64, length: Int, purpose: TelegramReadPurpose,
              expectedAccountID: Int64?, expectedAudioRevision: String?, rendition: TelegramAudioRendition?) async throws -> Data
}

extension TelegramService: TelegramMusicDownloadService {}

/// A single explicit Download, never a reusable playback or retry credential.
struct TelegramMusicDownload: Sendable {
    struct Source: Sendable {
        let id: TelegramMediaID
        let size: Int64
        let owner: Int64
        let binding: TelegramMusicBinding
        private let currentLogin: @MainActor @Sendable () -> Bool
        let retireProtected: @MainActor @Sendable () -> Void

        @MainActor init(_ row: EngineItem, session: TelegramBrowseSession, directory: String, model: AppModel) throws {
            guard !row.isDir, row.hasSize, row.size > 0, let owner = session.ownerID,
                  let audio = row.audio, audio.allowsPlaylist, let binding = audio.binding,
                  let route = try TelegramRoute.decode(row.path), !route.topics, let media = route.media,
                  media.messageID > 0, media.folder.peer.id > 0, (media.folder.topicID ?? 1) > 0,
                  let doc = Int64(media.attachment.dropFirst("document:".count)), doc != 0, media.attachment == "document:\(doc)",
                  try TelegramRoute.folder(media.folder).component() == directory,
                  try route.appending(to: directory) == row.path,
                  try audio.matches(session: session, directory: directory, handle: route.component()) else {
                throw TelegramError.mediaUnavailable
            }
            id = media
            size = row.size
            self.owner = owner
            self.binding = binding
            currentLogin = { [weak model] in
                let location = LocationRef.connection(session.connection)
                return model?.telegramBrowseSession(location) == session && model?.telegramCachedChat(location, path: directory)?.isProtected == false
            }
            retireProtected = { [weak model] in
                guard let model, model.telegramBrowseSession(.connection(session.connection)) == session else { return }
                model.revokeTelegramMessage(session.connection, media: media)
            }
            try check()
        }

        @MainActor func check() throws {
            try Task.checkCancellation()
            guard currentLogin(), binding.isCurrent() else { throw TelegramError.mediaUnavailable }
        }

        func item(using service: any TelegramMusicDownloadService) async throws -> TelegramMediaItem {
            try await check()
            let item = try await service.musicExportItem(id, expectedAccountID: owner, expectedAudioRevision: binding.revision,
                                                        renditionID: binding.token)
            try await check()
            guard !item.isProtected else { throw TelegramError.protectedContent }
            guard item.id == id, item.size == size,
                  try TelegramEngineAdapter.audioMetadata(for: item, root: binding.directory, session: binding.session)?.binding == binding else {
                throw TelegramError.mediaUnavailable
            }
            return item
        }
    }

    let source: Source
    private let directory: FileHandle
    private let folder: URL
    private let name: String

    /// Pin the user-selected directory before handing the request to the queue.
    /// Resolve the trusted container prefix only, not a symlink in the selection.
    init(source: Source, root: URL, path: String, name: String) throws {
        guard DownloadDestination.isComponent(name), path.isEmpty || DownloadDestination.isRelativePath(path),
              let canonical = Darwin.realpath(root.path, nil) else { throw Self.changed }
        defer { free(canonical) }
        let base = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
        let folder = path.isEmpty ? base : base.appending(path: path, directoryHint: .isDirectory)
        let fd = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Self.changed }
        self.directory = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        self.folder = folder
        self.source = source
        self.name = name
    }

    private static let changed = EngineFailure(code: "destination-changed", message: "", data: nil)
    private static let invalid = EngineFailure(code: "verification-failed", message: "", data: nil)

    private func sameFolder(_ path: String) -> Bool {
        var pinned = stat(), current = stat()
        return Darwin.fstat(directory.fileDescriptor, &pinned) == 0 && Darwin.lstat(path, &current) == 0 &&
            pinned.st_dev == current.st_dev && pinned.st_ino == current.st_ino
    }

    func matches(_ request: EngineRequest) -> Bool {
        guard let root = request.dst?.root, sameFolder(root) else { return false }
        let binding = source.binding
        return request.src?.kind == "telegram" && request.src?.user == binding.session.connection.uuidString &&
            request.telegramBrowseSession == binding.session && request.src?.root == binding.directory && request.srcPath == binding.handle &&
            request.dst?.kind == "local" && request.dstPath == name && request.replace == false
    }

    /// The normal Go copy is asynchronous: a revocation could race its final
    /// write. Verify the private stage instead, then publish that exact inode.
    func stage(_ item: TelegramMediaItem, using service: any TelegramMusicDownloadService, at file: URL,
               progress: @Sendable (Int64) async throws -> Void) async throws -> LocalTransferVersion {
        guard item.id == source.id, !item.isProtected, item.size == source.size,
              let token = item.audio?.rendition, token.id == source.binding.token, token.accountID == source.owner,
              item.audio?.revisionKey == source.binding.revision else { throw TelegramError.mediaUnavailable }
        let fd = Darwin.open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(errno == ENOSPC ? .fileWriteOutOfSpace : .fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var offset: Int64 = 0
        var digest = SHA256()
        while offset < source.size {
            try await source.check()
            let count = Int(min(Int64(TelegramRangeServer.chunkSize), source.size - offset))
            let bytes = try await service.read(source.id, offset: offset, length: count, purpose: .export,
                                               expectedAccountID: source.owner, expectedAudioRevision: source.binding.revision, rendition: token)
            try await source.check()
            guard bytes.count == count else { throw Self.invalid }
            try handle.write(contentsOf: bytes)
            digest.update(data: bytes)
            offset += Int64(count)
            try await progress(offset)
        }
        try handle.synchronize()
        try handle.close()
        // Pure local readback; neither verifier saves a cache entry or consults a provider.
        let expected = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard let version = DownloadDestination.version(at: file), version.size == source.size,
              await MusicPayload.matches(url: file, size: source.size, digest: expected),
              await MusicPayload.inspectAudio(at: file, observed: nil) != nil else {
            try Task.checkCancellation()
            throw Self.invalid
        }
        do {
            try await TelegramMusicSave.validate(file, duration: item.duration)
        } catch {
            try Task.checkCancellation()
            throw Self.invalid
        }
        try await source.check()
        return version
    }

    @MainActor func publish(_ file: URL, version: LocalTransferVersion, using service: any TelegramMusicDownloadService) async throws -> DownloadFileIdentity {
        // Check both live permissions and the exact rendition after all reads.
        let item = try await source.item(using: service)
        guard let token = item.audio?.rendition else { throw Self.invalid }
        let fd = directory.fileDescriptor
        let now = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard now >= 0 else { throw Self.changed }
        defer { Darwin.close(now) }
        var pinned = stat(), current = stat()
        guard Darwin.fstat(fd, &pinned) == 0, Darwin.fstat(now, &current) == 0,
              pinned.st_dev == current.st_dev, pinned.st_ino == current.st_ino else { throw Self.changed }
        guard version.size == source.size, DownloadDestination.version(at: file) == version else { throw Self.invalid }
        // No suspension from the final login/cancellation check to the exclusive commit.
        try source.check()
        try token.commitExportIfCurrent {
            guard renameatx_np(AT_FDCWD, file.path, fd, name, UInt32(RENAME_EXCL)) == 0 else {
                let code: String = switch errno {
                case EEXIST, EISDIR: "exists"
                case ENOSPC: "disk-full"
                case ENAMETOOLONG: "name-too-long"
                case EACCES, EPERM, EROFS: "destination-denied"
                default: "destination-changed"
                }
                throw EngineFailure(code: code, message: "", data: nil)
            }
        }
        guard let saved = DownloadDestination.version(at: folder.appending(path: name, directoryHint: .notDirectory)),
              saved.size == source.size, saved.identity.device == version.identity.device, saved.identity.inode == version.identity.inode else {
            throw EngineFailure(code: "download-unconfirmed", message: "", data: nil)
        }
        return saved.identity
    }
}
