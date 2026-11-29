// Ranged transport adapted from Telisten (BSD-3-Clause). See LICENSE-Telisten.
import Foundation
import CryptoKit
import TelegramAPI
import MTProtoClientKit

extension TelegramService {
    /// Reads only requested bytes. Arbitrary byte ranges are aligned internally
    /// to 512 KiB upload.getFile blocks; no plaintext full-file cache is made.
    public func read(_ id: TelegramMediaID, offset: Int64, length: Int, purpose: TelegramReadPurpose,
                     expectedAudioRevision: String? = nil) async throws -> Data {
        try await perform {
            guard offset >= 0, length >= 0, length <= 64 * 1024 * 1024 else { throw TelegramError.mediaUnavailable }
            var reference: MediaReference
            if purpose == .export {
                // Recheck current chat/message restrictions before an export.
                _ = try await self.refreshChat(id.folder.peer)
                reference = try await self.refreshReference(id)
            } else { reference = try await self.cachedReference(id) }
            try Self.checkAudioRevision(reference.item, expected: expectedAudioRevision)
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
                do { bytes = try await self.fileChunk(reference.location, dc: reference.dc, offset: aligned) }
                catch let error as MTProtoRPCError where Self.expiredReference(error.message) && !refreshed {
                    reference = try await self.refreshReference(id)
                    try Self.checkAudioRevision(reference.item, expected: expectedAudioRevision)
                    guard purpose != .export || !reference.item.isProtected else { throw TelegramError.protectedContent }
                    refreshed = true
                    continue
                }
                try self.check(epoch)
                let start = Int(position - aligned)
                // Fewer bytes than the file has is a failed read, not a missing file.
                guard bytes.count > start else { throw TelegramError.telegram("FILE_READ_INCOMPLETE") }
                let amount = min(bytes.count - start, Int(end - position))
                output.append(bytes.subdata(in: start..<(start + amount)))
                position += Int64(amount)
            }
            return output
        }
    }

    static func checkAudioRevision(_ item: TelegramMediaItem, expected: String?) throws {
        guard expected == nil || item.audio?.revisionKey == expected else {
            throw TelegramError.telegram("FILE_REVISION_CHANGED")
        }
    }

    func cachedReference(_ id: TelegramMediaID) async throws -> MediaReference {
        if let cached = mediaCache[id] { return cached }
        return try await refreshReference(id)
    }

    static func expiredReference(_ value: String) -> Bool {
        value.hasPrefix("FILE_REFERENCE_") || (value.hasPrefix("FILE_REFERENCE") && value.hasSuffix("_EXPIRED"))
    }

    func fileChunk(_ location: TL.InputFileLocationType, dc: Int32, offset: Int64) async throws -> Data {
        var activeDC = dc
        var migrations = 0
        for attempt in 0..<4 {
            try Task.checkCancellation()
            do {
                let api = try await fileConnection(activeDC)
                return try await Self.getFile(location, using: api, offset: offset, limit: 524_288)
            } catch let e as MTProtoRPCError {
                if let migration = Self.migration(e.message), migrations < 2 { activeDC = migration; migrations += 1; continue }
                throw e // No retry on flood, permission, or reference errors.
            } catch let e as MTProtoClientError {
                guard attempt < 3, e == .connectionClosed || e == .notConnected || e == .timeout else { throw e }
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
    public func musicArtwork(_ id: TelegramMediaID, matching key: String, account: Int64, allowsRemote: Bool) async throws -> Data? {
        guard state.account?.userID == account else { return nil }
        let epoch = generation
        return try await loadMusicArtwork(id, matching: key, allowsRemote: allowsRemote) { location, dc, limit in
            try await self.fetchMusicArtwork(location, dc: dc, limit: limit, id: id, key: key, epoch: epoch)
        }
    }

    private func fetchMusicArtwork(_ location: TL.InputFileLocationType, dc: Int32, limit: Int32,
                                   id: TelegramMediaID, key: String, epoch: UInt64) async throws -> Data {
        let api = try await fileConnection(dc)
        try check(epoch)
        guard mediaCache[id]?.item.audio?.artworkKey == key else { throw CancellationError() }
        return try await Self.getFile(location, using: api, offset: 0, limit: limit)
    }

    // The injected one-shot transport only sees the selected cover, never the song location.
    func loadMusicArtwork(_ id: TelegramMediaID, matching key: String, allowsRemote: Bool,
                          fetch: @Sendable (TL.InputFileLocationType, Int32, Int32) async throws -> Data) async throws -> Data? {
        try await perform {
            let epoch = self.generation
            try self.check(epoch)
            guard let reference = self.mediaCache[id], reference.item.kind == .audio,
                  reference.item.audio?.artworkKey == key, let size = reference.thumbnailSize,
                  size > 0, size <= Self.musicArtworkByteLimit else { return nil }
            if let bytes = reference.thumbnailBytes { return bytes.count == size ? bytes : nil }
            guard allowsRemote, case let .inputDocumentFileLocation(cover)? = reference.thumbnailLocation,
                  !cover.thumbSize.isEmpty else { return nil }
            // Non-precise getFile limits must divide 1 MiB and be a multiple of 4 KiB.
            var limit: Int32 = 4096
            while limit < size { limit *= 2 }
            let bytes = try await fetch(.inputDocumentFileLocation(cover), reference.dc, limit)
            try self.check(epoch)
            guard self.mediaCache[id]?.item.audio?.artworkKey == key,
                  bytes.count >= size, bytes.count <= limit else { return nil }
            return Data(bytes.prefix(Int(size)))
        }
    }

    public func thumbnail(_ id: TelegramMediaID) async throws -> Data? {
        try await perform {
            var reference = try await self.cachedReference(id)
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
                    reference = try await self.refreshReference(id)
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

    /// Multipart upload is sequential and bounded to one 512 KiB part in memory.
    /// Cancellation before sendMedia never posts a message. Once sendMedia is
    /// in flight its outcome may be unknown, and no automatic resend is made.
    public func upload(_ fileURL: URL, fileName: String, mimeType: String, to folder: TelegramFolder,
                       progress: @Sendable (TelegramUploadProgress) -> Void) async throws -> TelegramMediaItem {
        var dispatched = false
        var rejected = false
        do {
        return try await perform(checkAfter: false) {
            let epoch = self.generation
            let chat = try await self.refreshChat(folder.peer)
            guard chat.canSendMedia else { throw TelegramError.sendMediaForbidden }
            if let topic = folder.topicID {
                let api = try await self.primary()
                let result = try await api.messages.getForumTopicsByID(peer: self.input(folder.peer), topics: [topic])
                try self.check(epoch)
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
            var api = try await self.primary()
            for part in 0..<partCount {
                try self.check(epoch)
                let amount = Int(min(partSize, total - sent))
                guard let bytes = try file.read(upToCount: amount), bytes.count == amount else { throw TelegramError.mediaUnavailable }
                if !big { checksum.update(data: bytes) }
                var saved = false
                for attempt in 0..<3 {
                    do {
                        saved = big ? try await api.upload.saveBigFilePart(fileId: fileID, filePart: part, fileTotalParts: partCount, bytes: bytes)
                            : try await api.upload.saveFilePart(fileId: fileID, filePart: part, bytes: bytes)
                        break
                    } catch let e as MTProtoClientError where attempt < 2 && (e == .timeout || e == .connectionClosed || e == .notConnected) {
                        // Parts are idempotent by file ID + part number.
                        await self.invalidateConnection(self.state.primaryDC)
                        api = try await self.primary()
                    }
                }
                try self.check(epoch)
                guard saved else { throw TelegramError.network }
                sent += Int64(amount)
                progress(TelegramUploadProgress(sentBytes: sent, totalBytes: total))
            }
            try self.check(epoch)
            let inputFile: TL.InputFileType
            if big { inputFile = .inputFileBig(TL.InputFileBig(id: fileID, parts: partCount, name: name)) }
            else { inputFile = .inputFile(TL.InputFile(id: fileID, parts: partCount, name: name, md5Checksum: checksum.finalize().map { String(format: "%02x", $0) }.joined())) }
            let media = TL.InputMediaType.inputMediaUploadedDocument(TL.InputMediaUploadedDocument(forceFile: true, file: inputFile,
                mimeType: mimeType.isEmpty ? "application/octet-stream" : mimeType,
                attributes: [.documentAttributeFilename(TL.DocumentAttributeFilename(fileName: name))]))
            let reply: TL.InputReplyToType? = folder.topicID.map { .inputReplyToMessage(TL.InputReplyToMessage(replyToMsgId: $0, topMsgId: $0)) }
            let updates: TL.UpdatesType
            dispatched = true
            do { updates = try await api.messages.sendMedia(peer: self.input(folder.peer), replyTo: reply, media: media, message: "", randomId: randomID) }
            catch {
                // RPC refusals are definite. A transport failure, cancellation
                // or server timeout after dispatch has an unknown outcome.
                if let rpc = error as? MTProtoRPCError, rpc.code < 500, rpc.message != "TIMEOUT" {
                    rejected = true
                    throw error
                }
                throw TelegramError.sendUnconfirmed
            }
            // Telegram may return the new message directly or its mapped ID.
            func confirmed(_ messageID: Int32, date: Int32) -> TelegramMediaItem {
                TelegramMediaItem(id: TelegramMediaID(folder: folder, messageID: messageID), kind: .document,
                    fileName: name, originalName: name, size: total, mimeType: mimeType.isEmpty ? "application/octet-stream" : mimeType,
                    date: Date(timeIntervalSince1970: TimeInterval(date)), hasThumbnail: false, isProtected: chat.isProtected)
            }
            let raws: [TL.UpdateType]
            var confirmationDate = Int32(Date().timeIntervalSince1970)
            switch updates {
            case let .updates(v):
                raws = v.updates; confirmationDate = v.date
                if self.generation == epoch { self.cachePeers(chats: v.chats, users: v.users) }
            case let .updatesCombined(v):
                raws = v.updates; confirmationDate = v.date
                if self.generation == epoch { self.cachePeers(chats: v.chats, users: v.users) }
            case let .updateShort(v): raws = [v.update]
            case let .updateShortSentMessage(v): return confirmed(v.id, date: v.date)
            default: throw TelegramError.sendUnconfirmed
            }
            for update in raws {
                let raw: TL.MessageType?
                switch update {
                case let .updateNewMessage(v): raw = v.message
                case let .updateNewChannelMessage(v): raw = v.message
                default: raw = nil
                }
                if let raw, case let .message(message) = raw, folder.peer.matches(message.peerId),
                   let reference = Self.mapMedia(message, folder: folder, protected: chat.isProtected) { return self.generation == epoch ? self.remember(reference) : reference.item }
            }
            for update in raws {
                if case let .updateMessageID(v) = update, v.randomId == randomID {
                    return confirmed(v.id, date: confirmationDate)
                }
            }
            throw TelegramError.sendUnconfirmed
        }
        } catch {
            if !dispatched {
                if error is CancellationError { throw TelegramUploadFailure.cancelledBeforeDispatch }
                throw TelegramUploadFailure.notDispatched(TelegramError.map(error) as? TelegramError ?? .network)
            }
            if rejected { throw TelegramUploadFailure.rejected(TelegramError.map(error) as? TelegramError ?? .network) }
            throw TelegramUploadFailure.unconfirmed
        }
    }
}
