// Generalized from Telisten's TelegramMapping (BSD-3-Clause). See LICENSE-Telisten.
import CryptoKit
import Foundation
import TelegramAPI
import UniformTypeIdentifiers

extension TelegramPeer {
    var key: String { "\(kind.rawValue):\(id)" }
    var input: TL.InputPeerType {
        switch kind {
        case .user: .inputPeerUser(TL.InputPeerUser(userId: id, accessHash: accessHash))
        case .basicGroup: .inputPeerChat(TL.InputPeerChat(chatId: id))
        case .channel: .inputPeerChannel(TL.InputPeerChannel(channelId: id, accessHash: accessHash))
        }
    }
    var channel: TL.InputChannelType { .inputChannel(TL.InputChannel(channelId: id, accessHash: accessHash)) }
    func matches(_ peer: TL.PeerType) -> Bool {
        switch peer {
        case let .peerUser(p): kind == .user && id == p.userId
        case let .peerChat(p): kind == .basicGroup && id == p.chatId
        case let .peerChannel(p): kind == .channel && id == p.channelId
        }
    }
}


struct MediaReference: Sendable {
    var item: TelegramMediaItem
    var dc: Int32
    var location: TL.InputFileLocationType
    var thumbnailLocation: TL.InputFileLocationType?
    var thumbnailBytes: Data?
    var thumbnailSize: Int64?
}

struct PhotoRepresentation {
    var type: String
    var size: Int64
    var width: Int32
    var height: Int32
    var area: Int64 { Int64(width) * Int64(height) }
    var bytes: Data?
    static func parse(_ size: TL.PhotoSizeType) -> Self? {
        switch size {
        case let .photoSize(p): Self(type: p.type, size: Int64(p.size), width: p.w, height: p.h)
        case let .photoSizeProgressive(p): Self(type: p.type, size: Int64(p.sizes.max() ?? 0), width: p.w, height: p.h)
        case let .photoCachedSize(p): Self(type: p.type, size: Int64(p.bytes.count), width: p.w, height: p.h, bytes: p.bytes)
        default: nil // stripped/path thumbnails are not standalone images
        }
    }

    static func musicArtwork(in sizes: [TL.PhotoSizeType]?) -> Self? {
        sizes?.compactMap(Self.parse).filter { cover in
            // Telegram's standalone image variants use a one-letter size
            // code. In particular, the empty string addresses the song.
            guard cover.type.utf8.count == 1, let code = cover.type.utf8.first,
                  (97...122).contains(code) else { return false }
            return cover.size > 0 && cover.size <= TelegramService.musicArtworkByteLimit
                && (1...1024).contains(cover.width) && (1...1024).contains(cover.height)
        }.min {
            // Prefer artwork already in the message; otherwise take the smallest
            // advertised standalone image. Do not probe embedded track artwork.
            if ($0.bytes != nil) != ($1.bytes != nil) { return $0.bytes != nil }
            return ($0.size, $0.area, $0.type) < ($1.size, $1.area, $1.type)
        }
    }
}

enum MediaNaming {
    static func name(original: String?, kind: TelegramMediaItem.Kind, date: Int32, messageID: Int32, mime: String, attachment: String = "media") -> String {
        if let original, !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return original }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let label: String
        switch kind {
        case .photo: label = "Photo"
        case .video: label = "Video"
        case .audio: label = "Audio"
        case .voice: label = "Voice Message"
        case .roundVideo: label = "Video Message"
        case .gif: label = "Animation"
        case .document: label = "File"
        }
        let ext = extensionForMIME(mime)
        let suffix = attachment == "media" ? "" : " - \(attachment)"
        return "\(ext == nil ? "File" : label) \(formatter.string(from: Date(timeIntervalSince1970: TimeInterval(date))))Z - \(messageID)\(suffix)" + (ext.map { ".\($0)" } ?? "")
    }
    static func extensionForMIME(_ mime: String) -> String? {
        switch mime.lowercased() {
        case "image/jpeg": return "jpg"
        case "audio/ogg", "application/ogg": return "ogg"
        case "video/mp4": return "mp4"
        case "audio/mpeg": return "mp3"
        case "audio/mp4", "audio/x-m4a": return "m4a"
        case "audio/flac", "audio/x-flac": return "flac"
        case "application/octet-stream", "": return nil
        default:
            guard let type = UTType(mimeType: mime), !type.isDynamic else { return nil }
            return type.preferredFilenameExtension
        }
    }
    // An ordinary audio file sent as a document may have no audio attribute.
    // Keep its document kind, filename, filters and transport unchanged.
    static func isAudioDocument(original: String?, mime: String) -> Bool {
        let ext = original.map { ($0 as NSString).pathExtension } ?? extensionForMIME(mime) ?? ""
        switch ext.lowercased() {
        case "mp3", "m4a", "m4b", "aac", "alac", "wav", "aif", "aiff", "aifc", "caf", "flac", "opus", "ogg", "oga", "wma", "ape": return true
        default: return !ext.isEmpty && UTType(filenameExtension: ext)?.conforms(to: .audio) == true
        }
    }

    static func disambiguate(_ name: String, messageID: Int32) -> String {
        let url = URL(fileURLWithPath: name)
        let ext = url.pathExtension
        let stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        return "\(stem) - \(messageID)" + (ext.isEmpty ? "" : ".\(ext)")
    }
}

extension TelegramMediaFilter {
    var input: TL.MessagesFilterType {
        switch self {
        case .all: .inputMessagesFilterEmpty(TL.InputMessagesFilterEmpty())
        case .photosAndVideos: .inputMessagesFilterPhotoVideo(TL.InputMessagesFilterPhotoVideo())
        case .audio: .inputMessagesFilterMusic(TL.InputMessagesFilterMusic())
        case .voiceAndRound: .inputMessagesFilterRoundVoice(TL.InputMessagesFilterRoundVoice())
        case .documents: .inputMessagesFilterDocument(TL.InputMessagesFilterDocument())
        case .gifs: .inputMessagesFilterGif(TL.InputMessagesFilterGif())
        }
    }
    func accepts(_ kind: TelegramMediaItem.Kind) -> Bool {
        switch self {
        case .all: true
        case .photosAndVideos: kind == .photo || kind == .video
        case .audio: kind == .audio
        case .voiceAndRound: kind == .voice || kind == .roundVideo
        case .documents: kind == .document
        case .gifs: kind == .gif
        }
    }
}

extension TelegramService {
    static func mapMedia(_ message: TL.Message, folder: TelegramFolder, protected: Bool) -> MediaReference? {
        // A TTL on either the message or media excludes it even before expiry.
        guard message.ttlPeriod == nil, let media = message.media else { return nil }
        let attachment: String
        var kind: TelegramMediaItem.Kind
        var original: String?
        var duration: TimeInterval?
        var audioMetadata: TelegramAudioMetadata?
        var mime: String
        var size: Int64
        var dc: Int32
        var location: TL.InputFileLocationType
        var thumbnailLocation: TL.InputFileLocationType?
        var thumbnailBytes: Data?
        var thumbnailSize: Int64?
        switch media {
        case let .messageMediaPhoto(value):
            guard value.ttlSeconds == nil, case let .photo(photo)? = value.photo,
                  let largest = photo.sizes.compactMap(PhotoRepresentation.parse).max(by: { $0.area < $1.area }), largest.size > 0 else { return nil }
            attachment = "photo:\(photo.id)"
            kind = .photo; mime = "image/jpeg"; dc = photo.dcId; size = largest.size
            func photoLocation(_ type: String) -> TL.InputFileLocationType {
                .inputPhotoFileLocation(TL.InputPhotoFileLocation(id: photo.id, accessHash: photo.accessHash, fileReference: photo.fileReference, thumbSize: type))
            }
            location = photoLocation(largest.type)
            // Photos are served as JPEG by Telegram. Prefer its smaller preview;
            // opening/exports always use the largest representation above.
            if let thumb = photo.sizes.compactMap(PhotoRepresentation.parse).filter({ $0.area <= 1280 * 1280 }).max(by: { $0.area < $1.area }) {
                thumbnailSize = thumb.size
                thumbnailBytes = thumb.bytes
                if thumb.bytes == nil { thumbnailLocation = photoLocation(thumb.type) }
            }
        case let .messageMediaDocument(value):
            guard value.ttlSeconds == nil, case let .document(doc)? = value.document else { return nil }
            attachment = "document:\(doc.id)"
            kind = .document; mime = doc.mimeType; dc = doc.dcId; size = doc.size
            var audio: TL.DocumentAttributeAudio?
            var video: TL.DocumentAttributeVideo?
            var animated = false
            for attribute in doc.attributes {
                switch attribute {
                case .documentAttributeSticker, .documentAttributeCustomEmoji: return nil
                case let .documentAttributeAudio(a): audio = a
                case let .documentAttributeVideo(v): video = v
                case .documentAttributeAnimated: animated = true
                case let .documentAttributeFilename(n): original = n.fileName.isEmpty ? nil : n.fileName
                default: break
                }
            }
            if animated { kind = .gif }
            else if let audio { kind = audio.voice ? .voice : .audio; duration = TimeInterval(audio.duration) }
            else if let video { kind = video.roundMessage ? .roundVideo : .video; duration = video.duration }
            location = .inputDocumentFileLocation(TL.InputDocumentFileLocation(id: doc.id, accessHash: doc.accessHash, fileReference: doc.fileReference, thumbSize: ""))
            let thumb: PhotoRepresentation?
            if kind == .audio || (kind == .document && MediaNaming.isAudioDocument(original: original, mime: mime)) {
                thumb = PhotoRepresentation.musicArtwork(in: doc.thumbs)
                func tag(_ value: String?) -> String? {
                    guard let value else { return nil }
                    let cleaned = value.components(separatedBy: .controlCharacters.union(.newlines))
                        .joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    return cleaned.isEmpty ? nil : cleaned
                }
                if (audio?.duration ?? 0) <= 0 { duration = nil }
                // File references rotate without an edit. Bind tags, duration
                // and the actual inline bytes even for edits in the same second.
                let coverKey = thumb.map { cover in
                    let digest = cover.bytes.map { SHA256.hash(data: $0).description } ?? ""
                    return "\(cover.type):\(cover.width)x\(cover.height):\(cover.size):\(digest)"
                }
                let title = tag(audio?.title), artist = tag(audio?.performer)
                let fields: [String] = [String(doc.id), String(doc.size), String(doc.date), String(message.date),
                              message.editDate.map(String.init) ?? "", tag(original) ?? "", tag(mime) ?? "",
                              audio.map { String($0.duration) } ?? "", title ?? "", artist ?? "", coverKey ?? "",
                              protected || message.noforwards ? "protected" : "open"]
                let revision = SHA256.hash(data: Data(fields.joined(separator: "\u{0}").utf8)).description
                // Preserve the descriptor in the revision, but a plain document
                // only exposes art already present in this message. No new RPC.
                let hasCover = kind == .audio ? thumb != nil : thumb?.bytes != nil
                audioMetadata = TelegramAudioMetadata(title: title, artist: artist, artworkKey: hasCover ? revision : nil,
                                                      revisionKey: revision)
            } else {
                thumb = doc.thumbs?.compactMap(PhotoRepresentation.parse).max(by: { $0.area < $1.area })
            }
            if let thumb {
                thumbnailSize = thumb.size
                thumbnailBytes = thumb.bytes
                if thumb.bytes == nil { thumbnailLocation = .inputDocumentFileLocation(TL.InputDocumentFileLocation(id: doc.id, accessHash: doc.accessHash, fileReference: doc.fileReference, thumbSize: thumb.type)) }
            }
        default: return nil
        }
        let id = TelegramMediaID(folder: folder, messageID: message.id, attachment: attachment)
        return MediaReference(item: TelegramMediaItem(id: id, kind: kind,
            fileName: MediaNaming.name(original: original, kind: kind, date: message.date, messageID: message.id, mime: mime),
            originalName: original, size: size, mimeType: mime, date: Date(timeIntervalSince1970: TimeInterval(message.date)),
            duration: duration, hasThumbnail: thumbnailBytes != nil || thumbnailLocation != nil,
            isProtected: protected || message.noforwards, audio: audioMetadata), dc: dc, location: location,
            thumbnailLocation: thumbnailLocation, thumbnailBytes: thumbnailBytes, thumbnailSize: thumbnailSize)
    }

    // A message may also be listed under its topic. An attachment replacement
    // must revoke both projections, not just the new attachment's cache slot.
    func musicKey(_ id: TelegramMediaID) -> String { "\(id.folder.peer.key):\(id.messageID)" }

    func forgetMusic(_ id: TelegramMediaID) {
        musicRenditions.removeValue(forKey: musicKey(id))?.value?.invalidate()
    }

    func remember(_ reference: MediaReference) -> TelegramMediaItem {
        var reference = reference
        let item = reference.item
        let key = musicKey(item.id)
        if let previous = musicRenditions[key]?.value, previous.revision != item.audio?.revisionKey {
            forgetMusic(item.id)
        }
        if let revision = item.audio?.revisionKey, let owner = state.account?.userID, owner > 0 {
            let token = musicRenditions[key]?.value ?? TelegramAudioRendition(accountID: owner, generation: generation,
                                                                               revision: revision, canExport: !item.isProtected)
            musicRenditions[key] = MusicLease(value: token)
            reference.item.audio?.rendition = token
            if musicRenditions.count > 2000 && musicRenditions.count.isMultiple(of: 512) {
                musicRenditions = musicRenditions.filter { $0.value.value != nil }
            }
        }
        if item.originalName != nil {
            if let existing = namedItems[item.id.folder]?[item.fileName], existing.messageID != item.id.messageID {
                reference.item.fileName = MediaNaming.disambiguate(item.fileName, messageID: item.id.messageID)
            } else { namedItems[item.id.folder, default: [:]][item.fileName] = item.id }
        }
        mediaCache[item.id] = reference
        // Bound raw file-reference memory for large chats; IDs remain stable.
        if mediaCache.count > 2000, let key = mediaCache.keys.first(where: { $0 != item.id }) { mediaCache[key] = nil }
        return reference.item
    }

    static func messages(_ result: TL.Messages.MessagesType) -> (messages: [TL.MessageType], chats: [TL.ChatType], users: [TL.UserType]) {
        switch result {
        case let .messages(v): (v.messages, v.chats, v.users)
        case let .messagesSlice(v): (v.messages, v.chats, v.users)
        case let .channelMessages(v): (v.messages, v.chats, v.users)
        case .messagesNotModified: ([], [], [])
        }
    }

    static func messageID(_ value: TL.MessageType) -> Int32 {
        switch value { case let .message(m): m.id; case let .messageEmpty(m): m.id; case let .messageService(m): m.id }
    }
    static func messageDate(_ value: TL.MessageType) -> Int32 {
        switch value { case let .message(m): m.date; case let .messageService(m): m.date; default: 0 }
    }
    static func matches(_ message: TL.MessageType, peer: TelegramPeer, id: Int32) -> Bool {
        guard messageID(message) == id else { return false }
        switch message {
        case let .message(m): return peer.matches(m.peerId)
        case let .messageService(m): return peer.matches(m.peerId)
        case let .messageEmpty(m): return m.peerId.map(peer.matches) ?? false
        }
    }
}
