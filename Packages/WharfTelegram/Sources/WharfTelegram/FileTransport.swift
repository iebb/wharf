// Ranged transport adapted from Telisten (BSD-3-Clause). See LICENSE-Telisten.
import Foundation
import Network
import Synchronization
import CryptoKit
import TelegramAPI
import MTProtoClientKit

/// TCP intermediate framing only. The pinned client actor owns all MTProto
/// session processing. Never start it without an existing stored session.
final class MusicWiFiWire: TLClientTransport {
    private static let frameLimit = 4 << 20
    private let socket: NWConnection
    private let client: MTProtoClientConnection
    private let scope: MusicWiFiScope
    private let route = Mutex<NWPath?>(nil)

    init(address: IPv4Address, port: NWEndpoint.Port, scope: MusicWiFiScope,
         configuration: MTProtoClientConfiguration) throws {
        guard configuration.resumeSession != nil else { throw TelegramError.network }
        self.scope = scope
        client = MTProtoClientConnection(configuration: configuration)
        socket = TelegramMusicWiFi.connection(to: .hostPort(host: .ipv4(address), port: port))
        socket.pathUpdateHandler = { [weak self] path in
            guard let self, !self.accepts(path) else { return }
            self.scope.cancel()
        }
        socket.viabilityUpdateHandler = { [weak self] viable in
            if !viable { self?.scope.cancel() }
        }
        socket.stateUpdateHandler = { [weak self] state in self?.changed(state) }
    }

    private func accepts(_ path: NWPath?, starting: Bool = false) -> Bool {
        guard let path, scope.active else { return false }
        var ultra = false
        if #available(iOS 26, macOS 26, *) { ultra = path.isUltraConstrained }
        guard TelegramMusicWiFi.allows(status: path.status, wifi: path.usesInterfaceType(.wifi),
                                       cellular: path.usesInterfaceType(.cellular), expensive: path.isExpensive,
                                       constrained: path.isConstrained, ultraConstrained: ultra) else { return false }
        return route.withLock { first in
            if let first { return !starting && first == path }
            if starting { first = path }
            return true
        }
    }

    private var usable: Bool { socket.state == .ready && accepts(socket.currentPath) }

    func open() async throws {
        try Task.checkCancellation()
        guard scope.acceptingRequests else { throw TelegramError.network }
        socket.start(queue: DispatchQueue(label: "WharfTelegram.MusicWiFi", qos: .utility))
        try await client.waitUntilReady(timeout: .seconds(15))
    }

    private func changed(_ state: NWConnection.State) {
        switch state {
        case .setup, .preparing:
            if route.withLock({ $0 != nil }) { scope.cancel() }
        case .ready:
            guard accepts(socket.currentPath, starting: true) else { return scope.cancel() }
            write(Data(repeating: 0xee, count: 4))
            Task { [self] in
                guard usable else { return scope.cancel() }
                await client.channelActive(write: { [weak self] payload in self?.writeFrame(payload) },
                                           close: { [weak self] in self?.scope.cancel() })
                receive()
            }
        case .waiting, .failed, .cancelled: scope.cancel()
        @unknown default: scope.cancel()
        }
    }

    func send(_ body: Data) async throws -> Data {
        try Task.checkCancellation()
        guard scope.acceptingRequests, usable else { throw TelegramError.network }
        // The library may re-arm its request timeout during salt recovery.
        // Keep an absolute bound, including that protocol-level processing.
        let deadline = Task { [scope] in
            try await Task.sleep(for: .seconds(35))
            scope.cancel()
        }
        defer { deadline.cancel() }
        // Deliver already received replies even on cancellation: the service
        // fences positive restrictions for the matching login before failing.
        return try await client.invoke(body)
    }

    private func writeFrame(_ payload: Data) {
        guard (4...Self.frameLimit).contains(payload.count) else { return scope.cancel() }
        var frame = withUnsafeBytes(of: UInt32(payload.count).littleEndian) { Data($0) }
        frame.append(payload)
        write(frame)
    }

    private func write(_ data: Data) {
        guard usable else { return scope.cancel() }
        socket.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil { self?.scope.cancel() }
        })
    }

    /// One exact read at a time: first the length, then the payload. Do not
    /// read ahead or dispatch the next frame until the actor consumes this one.
    private func receive(bodyLength: Int? = nil) {
        guard usable else { return scope.cancel() }
        let count = bodyLength ?? 4
        socket.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] bytes, _, eof, error in
            guard let self else { return }
            guard error == nil, !eof, let bytes, bytes.count == count, self.usable else { return self.scope.cancel() }
            if bodyLength == nil {
                let word = bytes.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
                let length = Int(UInt32(littleEndian: word) & 0x7fff_ffff)
                guard (4...Self.frameLimit).contains(length), length.isMultiple(of: 4) else { return self.scope.cancel() }
                self.receive(bodyLength: length)
            } else {
                Task { [self] in
                    await client.handleInbound(bytes)
                    receive()
                }
            }
        }
    }

    func abort() {
        socket.forceCancel()
        // waitUntilReady and invoke park continuations, not cancellable tasks.
        Task { [client] in await client.channelInactive() }
    }

    func prepareDisconnect() async {
        if usable { await client.prepareDisconnect() }
    }

    func disconnect() async {
        socket.cancel()
        await client.channelInactive()
    }
}

extension TelegramService {
    /// Metadata-only check for a deliberate save, including the final check
    /// after staging. Never acquire a new lease on behalf of a stale listing.
    public func musicExportItem(_ id: TelegramMediaID, expectedAccountID: Int64, expectedAudioRevision: String,
                                renditionID: UUID) async throws -> TelegramMediaItem {
        guard let token = musicRenditions[musicKey(id)]?.value, token.id == renditionID else {
            throw TelegramError.mediaUnavailable
        }
        return try await performRead(accountID: expectedAccountID, media: id) { owner in
            try await self.musicExportReference(id, owner: owner, expected: expectedAudioRevision, token: token).item
        }
    }

    private func musicExportReference(_ id: TelegramMediaID, owner: UploadOwner?, expected: String?,
                                      token: TelegramAudioRendition) async throws -> MediaReference {
        try checkRendition(token, for: id)
        guard token.canExport, let owner, owner.accountID == token.accountID, token.revision == expected, !token.revision.isEmpty,
              id.messageID > 0, id.folder.peer.id > 0, id.attachment.hasPrefix("document:") else { throw TelegramError.mediaUnavailable }
        let chat = try await refreshChat(id.folder.peer, uploadOwner: owner, musicExport: true)
        try checkRendition(token, for: id)
        guard !chat.isProtected else { throw TelegramError.protectedContent }
        guard id.folder.topicID == nil || chat.isForum else { throw TelegramError.mediaUnavailable }
        let reference = try await refreshReference(id, owner: owner, musicExport: true)
        guard !reference.item.isProtected else { throw TelegramError.protectedContent }
        try checkRendition(token, for: id)
        try Self.checkAudioRevision(reference.item, expected: expected, rendition: token)
        guard reference.item.id == id, reference.item.size > 0 else { throw TelegramError.mediaUnavailable }
        return reference
    }

    /// Reads only requested bytes. Arbitrary byte ranges are aligned internally
    /// to 512 KiB upload.getFile blocks; no plaintext full-file cache is made.
    public func read(_ id: TelegramMediaID, offset: Int64, length: Int, purpose: TelegramReadPurpose,
                     expectedAccountID: Int64? = nil, expectedAudioRevision: String? = nil,
                     rendition: TelegramAudioRendition? = nil) async throws -> Data {
        try await performRead(accountID: expectedAccountID ?? rendition?.accountID, media: id) { owner in
            if TelegramMusicWiFi.isActive {
                guard purpose == .export, expectedAccountID != nil, rendition?.canExport == true else {
                    throw TelegramError.mediaUnavailable
                }
            }
            try self.checkRendition(rendition, for: id)
            guard offset >= 0, length >= 0, length <= 64 * 1024 * 1024 else { throw TelegramError.mediaUnavailable }
            var reference: MediaReference
            if purpose == .export, let rendition {
                reference = try await self.musicExportReference(id, owner: owner, expected: expectedAudioRevision, token: rendition)
            } else if purpose == .export {
                // Recheck current chat/message restrictions before an export.
                _ = try await self.refreshChat(id.folder.peer, uploadOwner: owner)
                reference = try await self.refreshReference(id, owner: owner)
            } else { reference = try await self.cachedReference(id, owner: owner) }
            try self.checkRendition(rendition, for: id)
            try Self.checkAudioRevision(reference.item, expected: expectedAudioRevision, rendition: rendition)
            guard purpose != .export || !reference.item.isProtected else { throw TelegramError.protectedContent }
            guard offset < reference.item.size, length > 0 else { return Data() }
            let end = offset + min(Int64(length), reference.item.size - offset)
            var position = offset
            var output = Data()
            output.reserveCapacity(Int(end - offset))
            let epoch = self.generation
            var refreshed = false
            while position < end {
                try self.check(epoch)
                let aligned = position / 524_288 * 524_288
                let bytes: Data
                do {
                    bytes = try await self.fileChunk(reference.location, dc: reference.dc, offset: aligned,
                                                     owner: owner, rendition: rendition)
                } catch let error as MTProtoRPCError where !TelegramMusicWiFi.isActive && Self.expiredReference(error.message) && !refreshed {
                    try self.checkRendition(rendition, for: id)
                    if purpose == .export, let rendition {
                        reference = try await self.musicExportReference(id, owner: owner, expected: expectedAudioRevision, token: rendition)
                    } else {
                        reference = try await self.refreshReference(reference.item.id, owner: owner)
                    }
                    try self.checkRendition(rendition, for: id)
                    try Self.checkAudioRevision(reference.item, expected: expectedAudioRevision, rendition: rendition)
                    guard purpose != .export || !reference.item.isProtected else { throw TelegramError.protectedContent }
                    refreshed = true
                    continue
                }
                try self.check(epoch)
                try self.checkRendition(rendition, for: id)
                let start = Int(position - aligned)
                // Fewer bytes than the file has is a failed read, not a missing file.
                guard bytes.count > start, !TelegramMusicWiFi.isActive || bytes.count >= min(524_288, Int(end - aligned)) else {
                    throw TelegramError.telegram("FILE_READ_INCOMPLETE")
                }
                let amount = min(bytes.count - start, Int(end - position))
                output.append(bytes.subdata(in: start..<(start + amount)))
                position += Int64(amount)
            }
            return output
        }
    }

    static func checkAudioRevision(_ item: TelegramMediaItem, expected: String?, rendition: TelegramAudioRendition? = nil) throws {
        if let rendition, item.audio?.rendition !== rendition { throw CancellationError() }
        guard expected == nil || item.audio?.revisionKey == expected else {
            throw TelegramError.telegram("FILE_REVISION_CHANGED")
        }
    }

    private func checkRendition(_ token: TelegramAudioRendition?, for id: TelegramMediaID) throws {
        guard let token else { return }
        guard token.isCurrent, state.account?.userID == token.accountID, generation == token.generation,
              musicRenditions[musicKey(id)]?.value === token else { throw CancellationError() }
    }

    func cachedReference(_ id: TelegramMediaID, owner: UploadOwner? = nil) async throws -> MediaReference {
        if let cached = mediaCache[id] { return cached }
        return try await refreshReference(id, owner: owner)
    }

    static func expiredReference(_ value: String) -> Bool {
        value.hasPrefix("FILE_REFERENCE_") || (value.hasPrefix("FILE_REFERENCE") && value.hasSuffix("_EXPIRED"))
    }

    func fileChunk(_ location: TL.InputFileLocationType, dc: Int32, offset: Int64,
                   owner: UploadOwner? = nil, rendition: TelegramAudioRendition? = nil) async throws -> Data {
        if TelegramMusicWiFi.isActive {
            // One attempt on the document's own DC. No migration, reconnect,
            // or invalidation of the ordinary playback channel on failure.
            guard let owner, let rendition, rendition.isCurrent, rendition.canExport else { throw CancellationError() }
            let api = try await fileConnection(dc, owner: owner)
            try checkUpload(owner)
            guard rendition.isCurrent else { throw CancellationError() }
            return try await Self.getFile(location, using: api, offset: offset, limit: 524_288)
        }
        var activeDC = dc
        var migrations = 0
        for attempt in 0..<4 {
            try Task.checkCancellation()
            do {
                guard rendition?.isCurrent != false else { throw CancellationError() }
                let api = try await fileConnection(activeDC, owner: owner)
                if let owner { try checkUpload(owner) }
                guard rendition?.isCurrent != false else { throw CancellationError() }
                return try await Self.getFile(location, using: api, offset: offset, limit: 524_288)
            } catch let e as MTProtoRPCError {
                if let migration = Self.migration(e.message), migrations < 2 { activeDC = migration; migrations += 1; continue }
                throw e // No retry on flood, permission, or reference errors.
            } catch let e as MTProtoClientError {
                guard attempt < 3, e == .connectionClosed || e == .notConnected || e == .timeout else { throw e }
                if let owner { try checkUpload(owner) }
                guard rendition?.isCurrent != false else { throw CancellationError() }
                await invalidateConnection(activeDC)
                try await Task.sleep(for: .milliseconds(150 * (attempt + 1)))
            }
        }
        throw TelegramError.network
    }

    private static func getFile(_ location: TL.InputFileLocationType, using api: TLClient, offset: Int64, limit: Int32) async throws -> Data {
        let result = try await api.upload.getFile(precise: false, cdnSupported: false, location: location, offset: offset, limit: limit)
        switch result {
        case let .file(file): return file.bytes
        case .fileCdnRedirect: throw TelegramError.telegram("Unexpected CDN redirect")
        }
    }

    static let musicArtworkByteLimit: Int64 = 256 * 1024

    /// Music browsing is cache-only for message/file references. A missing or
    /// expired reference is a placeholder, not a reason to refresh the message.
    public func musicArtwork(_ id: TelegramMediaID, matching tokenID: UUID, account: Int64, allowsRemote: Bool) async throws -> Data? {
        guard !TelegramMusicWiFi.isActive, credentials != nil, account > 0, state.account?.userID == account,
              let audio = mediaCache[id]?.item.audio, let key = audio.artworkKey,
              let token = audio.rendition, token.id == tokenID, token.accountID == account else { return nil }
        return try await loadMusicArtwork(id, matching: key, allowsRemote: allowsRemote) { location, dc, limit in
            try await self.fetchMusicArtwork(location, dc: dc, limit: limit, id: id, token: token)
        }
    }

    private func fetchMusicArtwork(_ location: TL.InputFileLocationType, dc: Int32, limit: Int32,
                                   id: TelegramMediaID, token: TelegramAudioRendition) async throws -> Data {
        try checkRendition(token, for: id)
        let owner = UploadOwner(accountID: token.accountID, generation: token.generation)
        let api = try await fileConnection(dc, owner: owner)
        try checkUpload(owner)
        try checkRendition(token, for: id)
        guard mediaCache[id]?.thumbnailLocation == location else { throw CancellationError() }
        return try await Self.getFile(location, using: api, offset: 0, limit: limit)
    }

    // The injected one-shot transport only sees the selected cover, never the song location.
    func loadMusicArtwork(_ id: TelegramMediaID, matching key: String, allowsRemote: Bool,
                          fetch: @Sendable (TL.InputFileLocationType, Int32, Int32) async throws -> Data) async throws -> Data? {
        guard let token = mediaCache[id]?.item.audio?.rendition else { return nil }
        return try await performRead(accountID: token.accountID, media: id) { _ in
            try Task.checkCancellation()
            try self.checkRendition(token, for: id)
            guard let reference = self.mediaCache[id], reference.item.kind == .audio || reference.item.kind == .document,
                  reference.item.audio?.artworkKey == key, let size = reference.thumbnailSize,
                  size > 0, size <= Self.musicArtworkByteLimit else { return nil }
            if let bytes = reference.thumbnailBytes { return bytes.count == size ? bytes : nil }
            guard reference.item.kind == .audio, allowsRemote, case let .inputDocumentFileLocation(cover)? = reference.thumbnailLocation,
                  !cover.thumbSize.isEmpty, id.attachment == "document:\(cover.id)" else { return nil }
            // Non-precise getFile limits must divide 1 MiB and be a multiple of 4 KiB.
            var limit: Int32 = 4096
            while limit < size { limit *= 2 }
            let bytes = try await fetch(.inputDocumentFileLocation(cover), reference.dc, limit)
            try Task.checkCancellation()
            guard token.isCurrent, self.mediaCache[id]?.item.audio?.rendition === token,
                  self.mediaCache[id]?.item.audio?.artworkKey == key, bytes.count == size else { return nil }
            return bytes
        }
    }

    public func thumbnail(_ id: TelegramMediaID) async throws -> Data? {
        try await performRead(accountID: nil, media: id) { owner in
            var reference = try await self.cachedReference(id, owner: owner)
            // Songs require the exact, bounded, owner-checked music path.
            guard reference.item.kind != .audio, reference.item.audio == nil else { return nil }
            if let bytes = reference.thumbnailBytes { return bytes }
            guard var location = reference.thumbnailLocation else { return nil }
            for attempt in 0..<2 {
                do {
                    let epoch = self.generation
                    let size = reference.thumbnailSize ?? 524_288
                    guard size > 0, size <= 32 * 1024 * 1024 else { return nil }
                    var output = Data()
                    while output.count < size {
                        let bytes = try await self.fileChunk(location, dc: reference.dc, offset: Int64(output.count))
                        try self.check(epoch)
                        guard !bytes.isEmpty else { throw TelegramError.mediaUnavailable }
                        output.append(bytes.prefix(Int(min(Int64(bytes.count), size - Int64(output.count)))))
                    }
                    return output
                }
                catch let e as MTProtoRPCError where Self.expiredReference(e.message) && attempt == 0 {
                    reference = try await self.refreshReference(reference.item.id, owner: owner)
                    guard reference.item.kind != .audio, reference.item.audio == nil else { return nil }
                    if let bytes = reference.thumbnailBytes { return bytes }
                    guard let refreshed = reference.thumbnailLocation else { return nil }
                    location = refreshed
                }
            }
            return nil
        }
    }

    /// The chat's small profile photo (Telegram's smallest size, never the
    /// full photo), or nil when the chat has none or it changed meanwhile.
    public func chatPhoto(_ peer: TelegramPeer, photo: TelegramChatPhoto) async throws -> Data? {
        try await perform {
            let epoch = self.generation
            let location = Self.chatPhotoLocation(self.input(peer), photo: photo)
            var output = Data()
            // A small chat photo is one 160 px JPEG; bound the read regardless.
            while output.count < 1 << 20 {
                let bytes = try await self.fileChunk(location, dc: photo.dc, offset: Int64(output.count))
                try self.check(epoch)
                output.append(bytes)
                if bytes.count < 524_288 { break }
            }
            return output.isEmpty ? nil : output
        }
    }

    static func chatPhotoLocation(_ peer: TL.InputPeerType, photo: TelegramChatPhoto) -> TL.InputFileLocationType {
        .inputPeerPhotoFileLocation(TL.InputPeerPhotoFileLocation(big: false, peer: peer, photoId: photo.id))
    }

    // The connection can outlive a change of signed-in user, even without
    // a generation change. Pin both values through the last pre-send check.
    struct UploadOwner: Sendable {
        let accountID: Int64
        let generation: UInt64
    }

    func isCurrent(_ owner: UploadOwner) -> Bool {
        owner.accountID > 0 && state.account?.userID == owner.accountID && generation == owner.generation
    }

    func checkUpload(_ owner: UploadOwner) throws {
        try Task.checkCancellation()
        guard isCurrent(owner) else { throw TelegramUploadFailure.accountNotVerified }
    }

    /// Multipart upload is sequential and bounded to one 512 KiB part in memory.
    /// Cancellation before sendMedia never posts a message. Once sendMedia is
    /// in flight its outcome may be unknown, and no automatic resend is made.
    public func upload(_ fileURL: URL, fileName: String, mimeType: String, to folder: TelegramFolder,
                       expectedAccountID: Int64, progress: @Sendable (TelegramUploadProgress) -> Void) async throws -> TelegramMediaItem {
        guard !TelegramMusicWiFi.isActive else { throw TelegramUploadFailure.accountNotVerified }
        let owner = UploadOwner(accountID: expectedAccountID, generation: generation)
        var dispatched = false
        var rejection: MTProtoRPCError?
        do {
        return try await perform(checkAfter: false, uploadOwner: owner) {
            try self.checkUpload(owner)
            let chat = try await self.refreshChat(folder.peer, uploadOwner: owner)
            try self.checkUpload(owner)
            guard chat.canSendMedia else { throw TelegramError.sendMediaForbidden }
            if let topic = folder.topicID {
                let api = try await self.primary(uploadOwner: owner)
                try self.checkUpload(owner)
                let result = try await api.messages.getForumTopicsByID(peer: self.input(folder.peer), topics: [topic])
                try self.checkUpload(owner)
                self.cachePeers(chats: result.chats, users: result.users, messages: result.messages)
                guard result.topics.contains(where: { if case let .forumTopic(t) = $0 { return t.id == topic && !t.closed && !t.hidden }; return false }) else { throw TelegramError.sendMediaForbidden }
            }
            let file = try FileHandle(forReadingFrom: fileURL)
            defer { try? file.close() }
            let total = Int64(try file.seekToEnd())
            try file.seek(toOffset: 0)
            guard total > 0 else { throw TelegramError.telegram("FILE_EMPTY") }
            let partSize: Int64 = 524_288
            let partCount64 = (total + partSize - 1) / partSize
            guard partCount64 <= Int64(Int32.max) else { throw TelegramError.fileTooLarge }
            let partCount = Int32(partCount64)
            let big = total > 10 * 1024 * 1024
            let fileID = Int64.random(in: Int64.min...Int64.max)
            let randomID = Int64.random(in: Int64.min...Int64.max)
            let name = fileName.isEmpty ? fileURL.lastPathComponent : fileName
            var checksum = Insecure.MD5()
            var sent: Int64 = 0
            progress(TelegramUploadProgress(sentBytes: 0, totalBytes: total))
            var api = try await self.primary(uploadOwner: owner)
            for part in 0..<partCount {
                try self.checkUpload(owner)
                let amount = Int(min(partSize, total - sent))
                guard let bytes = try file.read(upToCount: amount), bytes.count == amount else { throw TelegramError.mediaUnavailable }
                if !big { checksum.update(data: bytes) }
                var saved = false
                for attempt in 0..<3 {
                    try self.checkUpload(owner)
                    do {
                        saved = big ? try await api.upload.saveBigFilePart(fileId: fileID, filePart: part, fileTotalParts: partCount, bytes: bytes)
                            : try await api.upload.saveFilePart(fileId: fileID, filePart: part, bytes: bytes)
                        break
                    } catch let e as MTProtoClientError where attempt < 2 && (e == .timeout || e == .connectionClosed || e == .notConnected) {
                        // Parts are idempotent by file ID + part number.
                        try self.checkUpload(owner)
                        await self.invalidateConnection(self.state.primaryDC)
                        try self.checkUpload(owner)
                        api = try await self.primary(uploadOwner: owner)
                    }
                }
                try self.checkUpload(owner)
                guard saved else { throw TelegramError.network }
                sent += Int64(amount)
                progress(TelegramUploadProgress(sentBytes: sent, totalBytes: total))
            }
            let inputFile: TL.InputFileType
            if big { inputFile = .inputFileBig(TL.InputFileBig(id: fileID, parts: partCount, name: name)) }
            else { inputFile = .inputFile(TL.InputFile(id: fileID, parts: partCount, name: name, md5Checksum: checksum.finalize().map { String(format: "%02x", $0) }.joined())) }
            let media = TL.InputMediaType.inputMediaUploadedDocument(TL.InputMediaUploadedDocument(forceFile: true, file: inputFile,
                mimeType: mimeType.isEmpty ? "application/octet-stream" : mimeType,
                attributes: [.documentAttributeFilename(TL.DocumentAttributeFilename(fileName: name))]))
            let reply: TL.InputReplyToType? = folder.topicID.map { .inputReplyToMessage(TL.InputReplyToMessage(replyToMsgId: $0, topMsgId: $0)) }
            let updates: TL.UpdatesType
            try self.checkUpload(owner)
            dispatched = true
            do { updates = try await api.messages.sendMedia(peer: self.input(folder.peer), replyTo: reply, media: media, message: "", randomId: randomID) }
            catch {
                // RPC refusals are definite. A transport failure, cancellation
                // or server timeout after dispatch has an unknown outcome.
                if let rpc = error as? MTProtoRPCError, rpc.code < 500, rpc.message != "TIMEOUT" {
                    rejection = rpc
                    throw error
                }
                throw TelegramError.sendUnconfirmed
            }
            if self.isCurrent(owner) {
                switch updates {
                case let .updates(v): self.cachePeers(chats: v.chats, users: v.users)
                case let .updatesCombined(v): self.cachePeers(chats: v.chats, users: v.users)
                default: break
                }
            }
            let protected = chat.isProtected || (self.isCurrent(owner) && self.chatCache[folder.peer.key]?.isProtected == true)
            switch try UploadReply.check(updates, randomID: randomID, folder: folder, name: name, size: total, protected: protected) {
            case let .message(message, reference):
                guard self.isCurrent(owner) else { return reference.item }
                self.noteProtectedMessage(message)
                return self.remember(reference)
            case let .assigned(messageID, date):
                return TelegramMediaItem(id: TelegramMediaID(folder: folder, messageID: messageID), kind: .document,
                    fileName: name, originalName: name, size: total, mimeType: mimeType.isEmpty ? "application/octet-stream" : mimeType,
                    date: Date(timeIntervalSince1970: TimeInterval(date)), hasThumbnail: false, isProtected: protected)
            }
        }
        } catch {
            if !dispatched {
                if Task.isCancelled || error is CancellationError { throw TelegramUploadFailure.cancelledBeforeDispatch }
                if let failure = error as? TelegramUploadFailure { throw failure }
                throw TelegramUploadFailure.notDispatched(TelegramError.map(error) as? TelegramError ?? .network)
            }
            if let rejection { throw TelegramUploadFailure.rejected(TelegramError.map(rejection) as? TelegramError ?? .network) }
            throw TelegramUploadFailure.unconfirmed
        }
    }

    /// Reconcile the whole response before projecting a folder onto a message.
    /// An ID assignment cannot override contradictory raw message evidence.
    enum UploadReply {
        typealias Update = TL.UpdateType
        case assigned(Int32, date: Int32)
        case message(TL.Message, MediaReference)

        static func check(_ updates: TL.UpdatesType, randomID: Int64, folder: TelegramFolder,
                          name: String, size: Int64, protected: Bool) throws -> Self {
            let raws: [Update]
            let date: Int32
            switch updates {
            case let .updates(v): raws = v.updates; date = v.date
            case let .updatesCombined(v): raws = v.updates; date = v.date
            case let .updateShort(v): raws = [v.update]; date = v.date
            case let .updateShortSentMessage(v) where v.id > 0: return .assigned(v.id, date: v.date)
            default: throw TelegramError.sendUnconfirmed
            }
            var assigned: Int32?
            var otherAssignments = Set<Int32>()
            var raw: TL.MessageType?
            for update in raws {
                switch update {
                case let .updateMessageID(v):
                    guard v.randomId == randomID else { otherAssignments.insert(v.id); continue }
                    guard v.id > 0, assigned == nil || assigned == v.id else { throw TelegramError.sendUnconfirmed }
                    assigned = v.id
                case let .updateNewMessage(v):
                    guard raw == nil else { throw TelegramError.sendUnconfirmed }
                    raw = v.message
                case let .updateNewChannelMessage(v):
                    guard raw == nil else { throw TelegramError.sendUnconfirmed }
                    raw = v.message
                default: break
                }
            }
            if let assigned, otherAssignments.contains(assigned) { throw TelegramError.sendUnconfirmed }
            guard let raw else {
                guard let assigned else { throw TelegramError.sendUnconfirmed }
                return .assigned(assigned, date: date)
            }
            guard case let .message(message) = raw, message.id > 0, folder.peer.matches(message.peerId),
                  assigned.map({ $0 == message.id }) ?? (otherAssignments.isEmpty && message.out) else {
                throw TelegramError.sendUnconfirmed
            }
            if let topic = folder.topicID {
                guard topic > 0, case let .messageReplyHeader(reply)? = message.replyTo, reply.forumTopic,
                      reply.replyToPeerId.map({ folder.peer.matches($0) }) ?? true,
                      (reply.replyToTopId ?? reply.replyToMsgId) == topic else { throw TelegramError.sendUnconfirmed }
            } else if case let .messageReplyHeader(reply)? = message.replyTo, reply.forumTopic {
                throw TelegramError.sendUnconfirmed
            }
            guard let reference = TelegramService.mapMedia(message, folder: folder, protected: protected),
                  reference.item.size == size, let original = reference.item.originalName,
                  original.utf8.elementsEqual(name.utf8) else { throw TelegramError.sendUnconfirmed }
            return .message(message, reference)
        }
    }
}
