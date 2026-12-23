// Portions derived from Telisten (BSD 3-Clause, Copyright (c) 2026 Kitta Ltd).
// See LICENSE-Telisten in this package.
import Foundation
import Synchronization

/// Telegram application credentials. The host app injects these at runtime from
/// its secure build route; the package never reads them from files or defaults.
public struct TelegramAPICredentials: Sendable {
    public var apiID: Int32
    public var apiHash: String

    public init(apiID: Int32, apiHash: String) {
        self.apiID = apiID
        self.apiHash = apiHash
    }
}

/// Where a connection keeps its MTProto keys. Items are device-local
/// (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, never synchronizable).
public struct TelegramSessionStore: Sendable, Hashable {
    public var keychainService: String
    public var accessGroup: String?
    /// Wharf's connection ID. Each connection is an isolated Telegram account.
    public var connectionID: String

    public init(keychainService: String = "build.air.wharf.telegram", accessGroup: String? = nil, connectionID: String) {
        self.keychainService = keychainService
        self.accessGroup = accessGroup
        self.connectionID = connectionID
    }
}

public struct TelegramAccount: Sendable, Hashable, Codable {
    public var userID: Int64
    public var displayName: String
    public var username: String?
    public var phoneNumber: String?

    public init(userID: Int64, displayName: String, username: String? = nil, phoneNumber: String? = nil) {
        self.userID = userID
        self.displayName = displayName
        self.username = username
        self.phoneNumber = phoneNumber
    }
}

public enum TelegramLoginStep: Sendable, Equatable {
    /// A code was sent. `hint` describes where (app, SMS, call, email pattern)
    /// and `delivery` says which; `resend` is set only when Telegram offers
    /// another way to send it.
    case code(hint: String, length: Int?, delivery: TelegramCodeDelivery = .other, resend: TelegramCodeResend? = nil)
    /// Two-step verification is on; ask for the cloud password.
    case password(hint: String)
    case signedIn(TelegramAccount)
}

/// How Telegram delivers a login code.
public enum TelegramCodeDelivery: String, Sendable, Equatable {
    case app, sms, call, flashCall, missedCall, fragmentSMS, email, other
}

/// The delivery `auth.resendCode` would use next, and Telegram's wait before
/// it may be asked; nil `after` means no wait was given.
public struct TelegramCodeResend: Sendable, Equatable {
    public var next: TelegramCodeDelivery
    public var after: Int?

    public init(next: TelegramCodeDelivery, after: Int?) { self.next = next; self.after = after }
}

public enum TelegramAuthorizationState: Sendable, Equatable {
    case notConfigured
    case signedOut
    case signedIn(TelegramAccount)
}

// MARK: - Peers and folders

public struct TelegramPeer: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Codable { case user, basicGroup, channel }
    public var kind: Kind
    public var id: Int64
    public var accessHash: Int64

    public init(kind: Kind, id: Int64, accessHash: Int64 = 0) { self.kind = kind; self.id = id; self.accessHash = accessHash }
}

/// A browsable folder: a chat, or one topic of a forum supergroup.
public struct TelegramFolder: Sendable, Hashable, Codable {
    public var peer: TelegramPeer
    /// Forum topic (top message ID). `nil` for the whole chat.
    public var topicID: Int32?

    public init(peer: TelegramPeer, topicID: Int32? = nil) {
        self.peer = peer
        self.topicID = topicID
    }
}

public struct TelegramChat: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable { case savedMessages, user, bot, group, supergroup, channel }

    public var id: TelegramPeer { peer }
    public var peer: TelegramPeer
    public var kind: Kind
    public var title: String
    public var isArchived: Bool
    public var isForum: Bool
    /// `noforwards` on the chat: content may be viewed but never exported.
    public var isProtected: Bool
    /// A partial or inaccessible dialog can prevent export without proving a restriction.
    public internal(set) var protectionKnown = true
    /// Whether the account may post media here (rights, bans, default rights).
    public var canSendMedia: Bool
    public var lastMessageDate: Date?
    /// The chat's profile photo, when it has one. Fetch it with `chatPhoto`.
    public var photo: TelegramChatPhoto?
    /// For chat folders' kind rules: a user in the account's contacts, a
    /// muted chat, and one with unread messages or marked unread.
    public var isContact: Bool
    public var isMuted: Bool
    public var isUnread: Bool

    public init(peer: TelegramPeer, kind: Kind, title: String, isArchived: Bool, isForum: Bool, isProtected: Bool, canSendMedia: Bool, lastMessageDate: Date? = nil, photo: TelegramChatPhoto? = nil,
                isContact: Bool = false, isMuted: Bool = false, isUnread: Bool = false) {
        self.peer = peer
        self.kind = kind
        self.title = title
        self.isArchived = isArchived
        self.isForum = isForum
        self.isProtected = isProtected
        self.canSendMedia = canSendMedia
        self.lastMessageDate = lastMessageDate
        self.photo = photo
        self.isContact = isContact
        self.isMuted = isMuted
        self.isUnread = isUnread
    }
}

/// Identifies a chat's current profile photo; a new photo gets a new ID.
public struct TelegramChatPhoto: Sendable, Hashable {
    public var id: Int64
    public var dc: Int32

    public init(id: Int64, dc: Int32) { self.id = id; self.dc = dc }
}

public struct TelegramTopic: Sendable, Hashable, Identifiable {
    public var id: Int32
    public var folder: TelegramFolder
    public var title: String
    public var isClosed: Bool
    public var lastMessageDate: Date?

    public init(id: Int32, folder: TelegramFolder, title: String, isClosed: Bool, lastMessageDate: Date? = nil) {
        self.id = id
        self.folder = folder
        self.title = title
        self.isClosed = isClosed
        self.lastMessageDate = lastMessageDate
    }
}

/// Opaque continuation token. Pass the value from the previous page back.
public struct TelegramPageCursor: Sendable, Hashable, Codable {
    var offsetID: Int32
    var offsetDate: Int32
    var offsetPeer: TelegramPeer?
    var section: Int32
    var topicID: Int32? = nil

}

public struct TelegramPage<Item: Sendable>: Sendable {
    public var items: [Item]
    /// `nil` when there are no more pages.
    public var next: TelegramPageCursor?
    /// How many entries the whole list has, when Telegram says.
    public var total: Int?

    public init(items: [Item], next: TelegramPageCursor? = nil, total: Int? = nil) { self.items = items; self.next = next; self.total = total }
}

// MARK: - Media

/// A process-local lease on the message's current rendition. Identity is stable
/// through file-reference rotation, but never through an edit or a new login.
public final class TelegramAudioRendition: Sendable, Hashable {
    public static let invalidated = Notification.Name("WharfTelegramAudioRenditionInvalidated")
    public let id = UUID()
    public let accountID: Int64
    let generation: UInt64
    let revision: String
    let canExport: Bool
    private let valid = Mutex(true)

    init(accountID: Int64, generation: UInt64, revision: String, canExport: Bool = true) {
        self.accountID = accountID
        self.generation = generation
        self.revision = revision
        self.canExport = canExport
    }

    public static func == (lhs: TelegramAudioRendition, rhs: TelegramAudioRendition) -> Bool { lhs === rhs }
    public func hash(into hasher: inout Hasher) { hasher.combine(id) }
    public var isCurrent: Bool { valid.withLock { $0 } }

    /// Serialize the final exclusive filesystem operation with revocation.
    /// Do not perform reads, suspend, or re-enter this lease from `commit`.
    public func commitExportIfCurrent(_ commit: () throws -> Void) throws {
        try valid.withLock { current in
            guard current, canExport else { throw CancellationError() }
            try Task.checkCancellation()
            try commit()
        }
    }

    func invalidate(notify: Bool = true) {
        valid.withLock { $0 = false }
        if notify { NotificationCenter.default.post(name: Self.invalidated, object: nil) }
    }
}

/// Non-voice audio tags and a bounded cover hint from the message listing.
public struct TelegramAudioMetadata: Sendable, Hashable {
    public var title: String?
    public var artist: String?
    /// An opaque cover version; never a Telegram file reference or a file path.
    public var artworkKey: String?
    /// The document ID and message edit revision that own the audio and tags.
    public var revisionKey: String?
    public internal(set) var rendition: TelegramAudioRendition?

    public init(title: String? = nil, artist: String? = nil, artworkKey: String? = nil, revisionKey: String? = nil) {
        self.title = title
        self.artist = artist
        self.artworkKey = artworkKey
        self.revisionKey = revisionKey
    }
}

public struct TelegramMediaItem: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Codable { case photo, video, audio, voice, roundVideo, gif, document }

    public var id: TelegramMediaID
    public var kind: Kind
    /// Original supplied name, or deterministic UTC name for unnamed media.
    public var fileName: String
    public var originalName: String?
    public var size: Int64
    public var mimeType: String
    public var date: Date
    public var duration: TimeInterval?
    public var hasThumbnail: Bool
    public var audio: TelegramAudioMetadata?
    /// Protected chat or message: preview/stream only; `read(.export)` throws.
    public var isProtected: Bool

    public init(id: TelegramMediaID, kind: Kind, fileName: String, originalName: String? = nil, size: Int64, mimeType: String, date: Date, duration: TimeInterval? = nil, hasThumbnail: Bool, isProtected: Bool, audio: TelegramAudioMetadata? = nil) {
        self.id = id
        self.kind = kind
        self.fileName = fileName
        self.originalName = originalName
        self.size = size
        self.mimeType = mimeType
        self.date = date
        self.duration = duration
        self.hasThumbnail = hasThumbnail
        self.audio = audio
        self.isProtected = isProtected
    }
}

/// Stable identity of a media message. File references are not stored here;
/// the service refreshes them from the message when they expire.
public struct TelegramMediaID: Sendable, Hashable, Codable {
    public var folder: TelegramFolder
    public var messageID: Int32
    /// The Telegram photo or document ID, including its type. Older routes
    /// and message-only upload confirmations use the unpinned value "media".
    public var attachment: String = "media"

    public init(folder: TelegramFolder, messageID: Int32, attachment: String = "media") { self.folder = folder; self.messageID = messageID; self.attachment = attachment }
}

public enum TelegramMediaFilter: Sendable, Hashable {
    case all, photosAndVideos, audio, voiceAndRound, documents, gifs
}

/// Why bytes are read. Export (copy, save, share, staging to another location)
/// is refused for protected content.
public enum TelegramReadPurpose: Sendable, Equatable { case preview, export }

public struct TelegramUploadProgress: Sendable {
    public var sentBytes: Int64
    public var totalBytes: Int64

    public init(sentBytes: Int64, totalBytes: Int64) {
        self.sentBytes = sentBytes
        self.totalBytes = totalBytes
    }
}

public enum TelegramError: LocalizedError, Sendable, Equatable {
    case notConfigured
    case invalidCredentials
    case notSignedIn
    case invalidPhoneNumber
    case invalidCode
    case codeExpired
    case resendUnavailable
    case invalidPassword
    case signUpRequired
    case floodWait(seconds: Int)
    case protectedContent
    case mediaUnavailable
    case sendMediaForbidden
    case sessionPersistenceFailed
    case network
    case timeout
    case fileTooLarge
    case unsupportedLoginMethod
    case sendUnconfirmed
    case telegram(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured: String(localized: "Telegram isn't set up in this build.")
        case .invalidCredentials: String(localized: "This build's Telegram app credentials were rejected.")
        case .notSignedIn: String(localized: "Your Telegram session is no longer active. Sign in to reconnect.")
        case .invalidPhoneNumber: String(localized: "Check your phone number and country code.")
        case .invalidCode: String(localized: "That code isn't correct. Try again.")
        case .codeExpired: String(localized: "That code has expired. Request a new one.")
        case .resendUnavailable: String(localized: "Telegram can't send this code another way.")
        case .invalidPassword: String(localized: "That password isn't correct. Try again.")
        case .signUpRequired: String(localized: "Create this account in Telegram first.")
        case let .floodWait(seconds): String(localized: "Telegram is limiting requests. Try again in \(seconds) seconds.")
        case .protectedContent: String(localized: "Telegram doesn't allow this file to be copied from this chat.")
        case .mediaUnavailable: String(localized: "This file is no longer available to your account.")
        case .sendMediaForbidden: String(localized: "You don't have permission to send files to this chat.")
        case .sessionPersistenceFailed: String(localized: "The Telegram session couldn't be saved in Keychain.")
        case .network: String(localized: "Can't reach Telegram.")
        case .timeout: String(localized: "Telegram didn't respond. Try again.")
        case .fileTooLarge: String(localized: "This file is larger than Telegram allows for this account.")
        case .unsupportedLoginMethod: String(localized: "Complete sign-in in Telegram, then try again.")
        case .sendUnconfirmed: String(localized: "Wharf couldn't confirm whether the file was sent. Check the chat before trying again.")
        case .telegram: String(localized: "Try again. If this keeps happening, reconnect to Telegram.")
        }
    }
}

/// Upload failures preserve whether a message could have been posted. The host
/// must never auto-retry `.unconfirmed`; a retry could post a duplicate.
public enum TelegramUploadFailure: Error, LocalizedError, Sendable, Equatable {
    case notDispatched(TelegramError)
    /// The account that confirmed the upload is not the active owner.
    case accountNotVerified
    case cancelledBeforeDispatch
    case rejected(TelegramError)
    case unconfirmed

    public var wasDispatched: Bool {
        switch self { case .notDispatched, .accountNotVerified, .cancelledBeforeDispatch: false; case .rejected, .unconfirmed: true }
    }
    public var errorDescription: String? {
        switch self {
        case let .notDispatched(cause), let .rejected(cause): cause.localizedDescription
        case .accountNotVerified: String(localized: "The Telegram account for this upload could not be verified.")
        case .cancelledBeforeDispatch: CancellationError().localizedDescription
        case .unconfirmed: TelegramError.sendUnconfirmed.localizedDescription
        }
    }
}
