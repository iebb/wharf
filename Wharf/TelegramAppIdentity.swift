import Foundation

/// The Telegram application identity built into the app.
///
/// `Engine/generate-telegram-identity.sh` writes
/// `Wharf/Generated/TelegramAppIdentity+Embedded.swift`, which git ignores and
/// which implements `sealed` and `key` for `TelegramAppIdentity`. Without that
/// file the defaults below apply, so a clean checkout still compiles and
/// Telegram reports that it isn't configured.
protocol TelegramEmbeddedIdentity {
    /// UTF-8 `"<api_id>:<api_hash>"`, XORed with `key`.
    static var sealed: [UInt8] { get }
    static var key: [UInt8] { get }
}

extension TelegramEmbeddedIdentity {
    static var sealed: [UInt8] { [] }
    static var key: [UInt8] { [] }

    static var isPresent: Bool { !sealed.isEmpty }

    /// The unsealed identity, or nil when the build has none. Not validated.
    static func unsealed() -> (id: String, hash: String)? {
        let sealed = sealed, key = key
        guard !sealed.isEmpty, sealed.count == key.count else { return nil }
        let bytes = zip(sealed, key).map { $0 ^ $1 }
        guard let text = String(bytes: bytes, encoding: .utf8),
              let separator = text.firstIndex(of: ":") else { return nil }
        return (String(text[..<separator]), String(text[text.index(after: separator)...]))
    }
}

enum TelegramAppIdentity: TelegramEmbeddedIdentity {}
