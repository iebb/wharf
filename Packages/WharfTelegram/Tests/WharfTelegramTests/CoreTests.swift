import Foundation
import Testing
import TelegramAPI
import MTProtoClientKit
import MTProtoCrypto
@testable import WharfTelegram

@Suite struct CoreTests {
    let peer = TelegramPeer(kind: .basicGroup, id: 7)
    @Test func namesUseUTCAndActualMIME() {
        #expect(MediaNaming.name(original: nil, kind: .photo, date: 0, messageID: 1042, mime: "image/jpeg") == "Photo 1970-01-01 00.00.00Z - 1042.jpg")
        #expect(MediaNaming.name(original: nil, kind: .voice, date: 0, messageID: 12, mime: "audio/ogg") == "Voice Message 1970-01-01 00.00.00Z - 12.ogg")
        #expect(MediaNaming.name(original: nil, kind: .document, date: 0, messageID: 13, mime: "application/x-wharf-unknown") == "File 1970-01-01 00.00.00Z - 13")
        #expect(MediaNaming.name(original: "Music.flac", kind: .audio, date: 0, messageID: 14, mime: "audio/flac") == "Music.flac")
        #expect(MediaNaming.disambiguate("Music.flac", messageID: 14) == "Music - 14.flac")
        #expect(MediaNaming.disambiguate("LICENSE", messageID: 15) == "LICENSE - 15")
    }
    func document(_ attributes: [TL.DocumentAttributeType], ttl: Int32? = nil, messageTTL: Int32? = nil, protected: Bool = false) -> TL.Message {
        let doc = TL.Document(id: 3, accessHash: 5, fileReference: Data([1]), date: 0, mimeType: "audio/ogg", size: 1234, dcId: 2, attributes: attributes)
        return TL.Message(noforwards: protected, id: 42, peerId: .peerChat(TL.PeerChat(chatId: 7)), date: 0, message: "",
            media: .messageMediaDocument(TL.MessageMediaDocument(document: .document(doc), ttlSeconds: ttl)), ttlPeriod: messageTTL)
    }
    @Test func noStickersTextOrDisappearingMedia() {
        let folder = TelegramFolder(peer: peer)
        let sticker = TL.DocumentAttributeType.documentAttributeSticker(TL.DocumentAttributeSticker(alt: "sticker", stickerset: .inputStickerSetEmpty(TL.InputStickerSetEmpty())))
        #expect(TelegramService.mapMedia(document([sticker]), folder: folder, protected: false) == nil)
        #expect(TelegramService.mapMedia(document([], ttl: 10), folder: folder, protected: false) == nil)
        #expect(TelegramService.mapMedia(document([], messageTTL: 10), folder: folder, protected: false) == nil)
        let text = TL.Message(id: 43, peerId: .peerChat(TL.PeerChat(chatId: 7)), date: 0, message: "text")
        #expect(TelegramService.mapMedia(text, folder: folder, protected: false) == nil)
    }
    @Test func voiceRoundAndProtection() throws {
        let folder = TelegramFolder(peer: peer)
        let voice = TL.DocumentAttributeType.documentAttributeAudio(TL.DocumentAttributeAudio(voice: true, duration: 8))
        let result = try #require(TelegramService.mapMedia(document([voice], protected: true), folder: folder, protected: false))
        #expect(result.item.kind == .voice)
        #expect(result.item.isProtected)
        #expect(result.item.duration == 8)
        let chatProtected = try #require(TelegramService.mapMedia(document([]), folder: folder, protected: true))
        #expect(chatProtected.item.isProtected)
        #expect(chatProtected.item.kind == .document)
        let round = TL.DocumentAttributeType.documentAttributeVideo(TL.DocumentAttributeVideo(roundMessage: true, duration: 2, w: 320, h: 320))
        #expect(TelegramService.mapMedia(document([round]), folder: folder, protected: false)?.item.kind == .roundVideo)
    }
    @Test func photosChooseLargestRepresentationAndRejectTTL() throws {
        let folder = TelegramFolder(peer: peer)
        let photo = TL.Photo(id: 1, accessHash: 2, fileReference: Data(), date: 0, sizes: [
            .photoSize(TL.PhotoSize(type: "m", w: 320, h: 200, size: 5000)),
            .photoSizeProgressive(TL.PhotoSizeProgressive(type: "w", w: 2000, h: 1200, sizes: [10000, 50000]))
        ], dcId: 4)
        var message = TL.Message(id: 2, peerId: .peerChat(TL.PeerChat(chatId: 7)), date: 0, message: "", media: .messageMediaPhoto(TL.MessageMediaPhoto(photo: .photo(photo))))
        let mapped = try #require(TelegramService.mapMedia(message, folder: folder, protected: false))
        #expect(mapped.item.size == 50000)
        #expect(mapped.item.hasThumbnail)
        if case let .inputPhotoFileLocation(v) = mapped.location { #expect(v.thumbSize == "w") } else { Issue.record("Expected photo file location") }
        message.media = .messageMediaPhoto(TL.MessageMediaPhoto(photo: .photo(photo), ttlSeconds: 1))
        #expect(TelegramService.mapMedia(message, folder: folder, protected: false) == nil)
    }
    @Test func cursorMustMatchPeerAndMessageID() throws {
        let one = TL.MessageType.message(TL.Message(id: 42, peerId: .peerChannel(TL.PeerChannel(channelId: 100)), date: 10, message: ""))
        let two = TL.MessageType.message(TL.Message(id: 42, peerId: .peerChannel(TL.PeerChannel(channelId: 200)), date: 20, message: ""))
        let target = TelegramPeer(kind: .channel, id: 200)
        let found = try #require([one, two].first(where: { TelegramService.matches($0, peer: target, id: 42) }))
        #expect(TelegramService.messageDate(found) == 20)
        let id = TelegramMediaID(folder: TelegramFolder(peer: target, topicID: 7), messageID: 42)
        #expect(try JSONDecoder().decode(TelegramMediaID.self, from: JSONEncoder().encode(id)) == id)
    }
    @Test func errorMappingPreservesWaitAndSafeCauses() {
        func mapped(_ value: String) -> TelegramError? { TelegramError.map(MTProtoRPCError(code: 400, message: value)) as? TelegramError }
        #expect(mapped("FLOOD_WAIT_381") == .floodWait(seconds: 381))
        #expect(mapped("SLOWMODE_WAIT_9") == .floodWait(seconds: 9))
        #expect(mapped("CHAT_WRITE_FORBIDDEN") == .sendMediaForbidden)
        #expect(mapped("FILE_PARTS_INVALID") == .fileTooLarge)
        #expect(mapped("AUTH_KEY_UNREGISTERED") == .notSignedIn)
        #expect(mapped("SESSION_REVOKED") == .notSignedIn)
        #expect(TelegramError.map(MTProtoClientError.timeout) as? TelegramError == .timeout)
        #expect(mapped("CHAT_FORWARDS_RESTRICTED") == .protectedContent)
        #expect(TelegramError.map(CancellationError()) is CancellationError)
    }
    @Test func rightsRespectDocumentAndMessageBans() {
        #expect(TelegramService.documentsBanned(TL.ChatBannedRights(sendDocs: true, untilDate: 0)))
        #expect(TelegramService.documentsBanned(TL.ChatBannedRights(sendMedia: true, untilDate: 0)))
        #expect(!TelegramService.documentsBanned(TL.ChatBannedRights(sendDocs: true, untilDate: 1)))
    }
    @Test func chatPhotosUseTheSmallPeerPhoto() throws {
        let user = TL.UserProfilePhotoType.userProfilePhoto(TL.UserProfilePhoto(photoId: 91, dcId: 4))
        #expect(TelegramService.photo(user) == TelegramChatPhoto(id: 91, dc: 4))
        #expect(TelegramService.photo(TL.UserProfilePhotoType?.none) == nil)
        #expect(TelegramService.photo(.userProfilePhotoEmpty(TL.UserProfilePhotoEmpty())) == nil)
        #expect(TelegramService.photo(TL.ChatPhotoType.chatPhoto(TL.ChatPhoto(photoId: 92, dcId: 2))) == TelegramChatPhoto(id: 92, dc: 2))
        #expect(TelegramService.photo(TL.ChatPhotoType.chatPhotoEmpty(TL.ChatPhotoEmpty())) == nil)
        let location = TelegramService.chatPhotoLocation(peer.input, photo: TelegramChatPhoto(id: 92, dc: 2))
        guard case let .inputPeerPhotoFileLocation(v) = location else { Issue.record("Expected peer photo location"); return }
        #expect(!v.big)
        #expect(v.photoId == 92)
    }
    @Test func SRPProofMatchesServerVerifier() throws {
        // Fixed salts and server secret make the challenge reproducible. The
        // independent library verifier checks A/M1 produced by Telisten's proof.
        let group = SRP.Group.telegram2048
        let salt1 = Data((0..<40).map(UInt8.init))
        let salt2 = Data((40..<72).map(UInt8.init))
        let password = "wharf-test-vector"
        let hash = SRP.passwordHash(password: Data(password.utf8), salt1: salt1, salt2: salt2)
        #expect(hash.map { String(format: "%02x", $0) }.joined() == "2d6dca553c9c88ba4858cf0bb04dd23417373e99dd9b43f1f849d7cc069d65ea")
        let verifier = SRP.verifier(group: group, passwordHash: hash)
        let serverSecret = Data(repeating: 0x42, count: 256)
        let b = SRP.srpB(group: group, verifier: verifier, serverSecret: serverSecret)
        let config = TL.Account.Password(currentAlgo: .passwordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow(
            TL.PasswordKdfAlgoSHA256SHA256PBKDF2HMACSHA512iter100000SHA256ModPow(salt1: salt1, salt2: salt2, g: 3, p: group.pBytes)), srpB: b, srpId: 7,
            newAlgo: .passwordKdfAlgoUnknown(TL.PasswordKdfAlgoUnknown()), newSecureAlgo: .securePasswordKdfAlgoUnknown(TL.SecurePasswordKdfAlgoUnknown()), secureRandom: Data())
        let proof = try TelegramSRP.proof(password: password, configuration: config, secret: Data(repeating: 0x23, count: 256))
        guard case let .inputCheckPasswordSRP(v) = proof else { Issue.record("Expected SRP proof"); return }
        #expect(SRP.verifyClientProof(group: group, salt1: salt1, salt2: salt2, verifier: verifier, serverSecret: serverSecret, a: v.A, m1: v.M1))
        var invalid = config
        invalid.srpB = Data(repeating: 0, count: 256)
        #expect(throws: SRPProofError.self) { try TelegramSRP.proof(password: password, configuration: invalid) }
    }
}

// Tests the actual mutation and completion boundaries without any Telegram
// requests, session secrets, or Keychain writes.
extension TelegramService {
    func staleAccountCommitIsRejected() -> Bool {
        let old = generation
        generation &+= 1
        do {
            try persistAccount(TelegramAccount(userID: 1, displayName: "Test"), epoch: old)
            return false
        } catch { return state.account == nil }
    }
    func cancelledConfirmedResult() async throws -> Bool {
        try await perform(checkAfter: false) {
            withUnsafeCurrentTask { $0?.cancel() }
            return true
        }
    }
}

@Suite struct SessionBoundaryTests {
    func service() -> TelegramService {
        TelegramService(store: TelegramSessionStore(keychainService: "build.air.wharf.tests", connectionID: UUID().uuidString))
    }
    @Test func logoutGenerationCannotRestoreAccountSnapshot() async {
        #expect(await service().staleAccountCommitIsRejected())
    }
    @Test func cancellationCannotDiscardAConfirmedSend() async throws {
        let service = service()
        let task = Task { try await service.cancelledConfirmedResult() }
        #expect(try await task.value)
    }
    @Test func adapterCanDistinguishUploadDispatchStates() {
        #expect(!TelegramUploadFailure.notDispatched(.sendMediaForbidden).wasDispatched)
        #expect(!TelegramUploadFailure.cancelledBeforeDispatch.wasDispatched)
        #expect(TelegramUploadFailure.rejected(.sendMediaForbidden).wasDispatched)
        #expect(TelegramUploadFailure.unconfirmed.wasDispatched)
    }
}

@Suite struct CodeResendTests {
    @Test func resendFollowsNextTypeAndTimeout() throws {
        let app = TL.Auth.SentCode(type: .sentCodeTypeApp(TL.Auth.SentCodeTypeApp(length: 5)), phoneCodeHash: "h",
            nextType: .codeTypeSms(TL.Auth.CodeTypeSms()), timeout: 30)
        #expect(try TelegramService.codeStep(app, maskedPhone: "…123")
            == .code(hint: "Enter the code sent to your Telegram app.", length: 5, delivery: .app, resend: TelegramCodeResend(next: .sms, after: 30)))
        let appOnly = TL.Auth.SentCode(type: .sentCodeTypeApp(TL.Auth.SentCodeTypeApp(length: 5)), phoneCodeHash: "h")
        #expect(try TelegramService.codeStep(appOnly, maskedPhone: "…123")
            == .code(hint: "Enter the code sent to your Telegram app.", length: 5, delivery: .app, resend: nil))
        let sms = TL.Auth.SentCode(type: .sentCodeTypeSms(TL.Auth.SentCodeTypeSms(length: 5)), phoneCodeHash: "h")
        #expect(try TelegramService.codeStep(sms, maskedPhone: "…123")
            == .code(hint: "Enter the code sent by text message to …123.", length: 5, delivery: .sms, resend: nil))
        let missed = TL.Auth.SentCode(type: .sentCodeTypeMissedCall(TL.Auth.SentCodeTypeMissedCall(prefix: "", length: 4)), phoneCodeHash: "h",
            nextType: .codeTypeFragmentSms(TL.Auth.CodeTypeFragmentSms()))
        #expect(try TelegramService.codeStep(missed, maskedPhone: "…123")
            == .code(hint: "Enter your Telegram sign-in code.", length: nil, resend: TelegramCodeResend(next: .fragmentSMS, after: nil)))
    }
    @Test func resendErrorsMap() {
        #expect(TelegramError.map(MTProtoRPCError(code: 400, message: "SEND_CODE_UNAVAILABLE")) as? TelegramError == .resendUnavailable)
        #expect(TelegramError.map(MTProtoRPCError(code: 400, message: "PHONE_CODE_EXPIRED")) as? TelegramError == .codeExpired)
        #expect(TelegramError.map(MTProtoRPCError(code: 420, message: "FLOOD_WAIT_45")) as? TelegramError == .floodWait(seconds: 45))
    }
}
