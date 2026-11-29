import Foundation
import MTProtoClientKit

extension TelegramError {
    static func map(_ error: Error) -> Error {
        if error is CancellationError || error is TelegramError { return error }
        if let rpc = error as? MTProtoRPCError {
            if let seconds = waitSeconds(rpc.message) { return TelegramError.floodWait(seconds: seconds) }
            switch rpc.message {
            case "PHONE_NUMBER_INVALID": return TelegramError.invalidPhoneNumber
            case "PHONE_CODE_INVALID", "PHONE_CODE_EMPTY": return TelegramError.invalidCode
            case "PHONE_CODE_EXPIRED", "PHONE_CODE_HASH_EMPTY": return TelegramError.codeExpired
            case "SEND_CODE_UNAVAILABLE": return TelegramError.resendUnavailable
            case "PASSWORD_HASH_INVALID", "SRP_PASSWORD_CHANGED": return TelegramError.invalidPassword
            case "API_ID_INVALID", "API_ID_PUBLISHED_FLOOD": return TelegramError.invalidCredentials
            case "AUTH_KEY_UNREGISTERED", "AUTH_KEY_INVALID", "SESSION_REVOKED", "SESSION_EXPIRED", "USER_DEACTIVATED", "USER_DEACTIVATED_BAN": return TelegramError.notSignedIn
            case "CHAT_WRITE_FORBIDDEN", "CHAT_SEND_MEDIA_FORBIDDEN", "CHAT_SEND_DOCS_FORBIDDEN", "USER_BANNED_IN_CHANNEL", "TOPIC_CLOSED", "CHAT_ADMIN_REQUIRED": return TelegramError.sendMediaForbidden
            case "CHAT_FORWARDS_RESTRICTED": return TelegramError.protectedContent
            case "FILE_PARTS_INVALID", "FILE_PART_TOO_BIG", "FILE_TOO_BIG", "FILE_PARTS_TOO_BIG": return TelegramError.fileTooLarge
            case "MESSAGE_ID_INVALID", "CHANNEL_PRIVATE", "FILE_ID_INVALID", "FILE_REFERENCE_EXPIRED", "FILE_REFERENCE_EMPTY": return TelegramError.mediaUnavailable
            case "TIMEOUT": return TelegramError.timeout
            default: return TelegramError.telegram(rpc.message)
            }
        }
        if let e = error as? MTProtoClientError {
            switch e {
            case .timeout: return TelegramError.timeout
            case .protocolError(-404): return TelegramError.notSignedIn
            default: return TelegramError.network
            }
        }
        if let e = error as? URLError { return e.code == .timedOut ? TelegramError.timeout : TelegramError.network }
        return TelegramError.network
    }
    static func waitSeconds(_ message: String) -> Int? {
        for prefix in ["FLOOD_WAIT_", "FLOOD_PREMIUM_WAIT_", "SLOWMODE_WAIT_", "FLOOD_TEST_PHONE_WAIT_"] where message.hasPrefix(prefix) {
            return Int(message.dropFirst(prefix.count))
        }
        return nil
    }
}
