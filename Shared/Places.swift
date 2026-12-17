import Foundation

// Saved places, shared by Wharf and Save to Wharf.

enum Service: String, Codable, CaseIterable, Identifiable {
    case smb, sftp, webdav, s3, s3Compatible, ftp, telegram, email, dropboxSample, oneDriveSample, googleDriveSample

    // Add services here only after their protocol checks pass.
    static let verified: [Service] = [.smb, .sftp, .webdav, .s3, .s3Compatible, .ftp, .telegram]
    var id: String { rawValue }
    var title: String {
        switch self {
        case .smb: "SMB"
        case .sftp: "SFTP"
        case .webdav: "WebDAV"
        case .s3: "Amazon S3"
        case .s3Compatible: "S3-Compatible"
        case .ftp: "FTP"
        case .telegram: "Telegram"
        case .email: "Email Attachments"
        case .dropboxSample: "Dropbox"
        case .oneDriveSample: "OneDrive Sample"
        case .googleDriveSample: "Google Drive Sample"
        }
    }
    var symbol: String {
        switch self {
        case .telegram: "bubble.left.and.bubble.right"
        case .email: "envelope"
        case .dropboxSample, .oneDriveSample, .googleDriveSample: "externaldrive.fill"
        case .sftp: "terminal"
        case .s3, .s3Compatible: "externaldrive.connected.to.line.below"
        default: "server.rack"
        }
    }

    // Telegram can still receive files via its send flow.
    var isSampleFixture: Bool { self == .dropboxSample || self == .oneDriveSample || self == .googleDriveSample }
    var isWritableDestination: Bool { self != .email && !isSampleFixture }
    var isS3: Bool { self == .s3 || self == .s3Compatible }
    var detail: String {
        switch self {
        case .smb: "Files on a shared folder."
        case .sftp: "Files on an SSH server."
        case .webdav: "Files on a WebDAV server, including Nextcloud."
        case .s3: "Files in an Amazon S3 bucket."
        case .s3Compatible: "Files in an S3-compatible store."
        case .ftp: "Files on an FTP server."
        case .telegram: "Files and media from your chats."
        case .email: "Attachments from a custom IMAP server."
        case .dropboxSample: "Browse sample files"
        case .oneDriveSample: "Browse sample files without signing in to Microsoft."
        case .googleDriveSample: "Browse sample files"
        }
    }
}

/// Add Connection's search (design §11): title or detail, sorted by title.
enum ServiceSearch {
    static func matching(_ services: [Service], query: String) -> [Service] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return services.filter { service in
            trimmed.isEmpty || service.title.localizedStandardContains(trimmed) || service.detail.localizedStandardContains(trimmed)
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }
}

struct Connection: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var service: Service
    var address: String
    var port: Int?
    var user: String
    var share: String
    var startFolder: String
    var guest: Bool
    var usesPrivateKey: Bool
    var hostKey: String
    var fingerprint: String
    var bucket: String?
    var region: String?
}

struct PickedFolder: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var bookmark: Data
}

enum LocationRef: Hashable, Codable {
    case local
    case connection(UUID)
    case folder(UUID)
    /// Files Save to Wharf left for the app to send (App Group inbox).
    case shareInbox
}

enum NameRules {
    static func problem(for name: String) -> String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.contains("/") || name.contains("\\") || name.contains("\u{0}") || name == "." || name == ".." {
            return "Enter a name this location allows."
        }
        return nil
    }

    // Conservative bound for generated components, not a restriction on
    // user-selected source names. Never cut a grapheme or the counter.
    static func fitted(_ name: String, counter: Int? = nil) -> String {
        let limit = 255
        if counter == nil, name.utf8.count <= limit { return name }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        let serial = counter.map { " \($0)" } ?? ""
        let suffix = serial + (ext.isEmpty ? "" : "." + ext)
        if stem.utf8.count + suffix.utf8.count <= limit { return stem + suffix }
        // A pathological extension or single oversized grapheme still has
        // to leave a nonempty stem, and a counter to guarantee uniqueness.
        let tail = suffix.utf8.count < limit ? suffix : serial
        let available = limit - tail.utf8.count
        if stem.utf8.count <= available { return stem + tail }
        var end = ""
        for character in stem.reversed() {
            let piece = String(character)
            guard end.utf8.count + piece.utf8.count <= min(40, available / 3) else { break }
            end = piece + end
        }
        var start = ""
        for character in stem {
            let piece = String(character)
            guard start.utf8.count + piece.utf8.count + end.utf8.count <= available else { break }
            start += piece
        }
        return (start.isEmpty && end.isEmpty ? "_" : start + end) + tail
    }

    static func keepBothName(original: String, existing: Set<String>, key: (String) -> String = { $0 }) -> String {
        var counter = 2
        while true {
            let candidate = fitted(original, counter: counter)
            if !existing.contains(key(candidate)) { return candidate }
            counter += 1
        }
    }
}

/// Home and picker detail lines (design rev. 2 §3).
enum PlaceText {
    /// "{Service} · {host}"; Telegram shows the account's display name.
    /// Never a URL: no scheme, user, port or path.
    static func connectionDetail(_ connection: Connection) -> String {
        if connection.service == .telegram { return connection.address }
        if connection.service == .dropboxSample { return String(localized: "Dropbox Sample") }
        if connection.service == .oneDriveSample { return String(localized: "OneDrive Sample") }
        if connection.service == .googleDriveSample { return String(localized: "Google Drive Sample") }
        let host = host(from: connection.address)
        if !host.isEmpty { return "\(connection.service.title) · \(host)" }
        // Amazon S3 keeps no address; its bucket names the place.
        if let bucket = connection.bucket, !bucket.isEmpty { return "\(connection.service.title) · \(bucket)" }
        return connection.service.title
    }

    /// The host of an address as typed: "https://me@dav.example.com:8443/dav"
    /// → "dav.example.com"; "[fe80::1]:22" → "fe80::1".
    static func host(from address: String) -> String {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return "" }
        if let range = text.range(of: "://") {
            if let components = URLComponents(string: text), let host = components.host, !host.isEmpty {
                return host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            }
            text = String(text[range.upperBound...])
        }
        if let slash = text.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) { text = String(text[..<slash]) }
        if let at = text.lastIndex(of: "@") { text = String(text[text.index(after: at)...]) }
        if text.hasPrefix("[") {
            if let close = text.firstIndex(of: "]") { return String(text[text.index(after: text.startIndex)..<close]) }
            return String(text.dropFirst())
        }
        // One colon is a port; more is a bare IPv6 address.
        if text.filter({ $0 == ":" }).count == 1, let colon = text.firstIndex(of: ":") { text = String(text[..<colon]) }
        return text
    }
}

/// Filesystem engine specs for saved server and storage connections.
enum ConnectionSpec {
    static func make(_ connection: Connection, relative: String, secret: (String) -> String? = { KeychainStore.get(account: $0) }) -> EngineSpec? {
        switch connection.service {
        case .telegram, .email, .dropboxSample, .oneDriveSample, .googleDriveSample:
            return nil
        case .sftp:
            return EngineSpec(
                kind: "sftp",
                root: relative,
                host: connection.address,
                port: String(connection.port ?? 22),
                user: connection.user,
                pass: connection.usesPrivateKey ? "" : (secret(KeychainStore.passwordAccount(connection.id)) ?? ""),
                keyPEM: connection.usesPrivateKey ? (secret(KeychainStore.keyAccount(connection.id)) ?? "") : "",
                keyPass: secret(KeychainStore.passphraseAccount(connection.id)) ?? "",
                hostKey: connection.hostKey
            )
        case .smb:
            return EngineSpec(
                kind: "smb",
                root: relative,
                host: connection.address,
                port: String(connection.port ?? 445),
                user: connection.guest ? "guest" : connection.user,
                pass: connection.guest ? "" : (secret(KeychainStore.passwordAccount(connection.id)) ?? ""),
                share: connection.share,
                guest: connection.guest
            )
        case .ftp:
            return EngineSpec(kind: "ftp", root: relative, host: connection.address, port: String(connection.port ?? 21), user: connection.user, pass: secret(KeychainStore.passwordAccount(connection.id)) ?? "")
        case .webdav:
            var spec = EngineSpec(kind: "webdav", root: relative, user: connection.user, pass: secret(KeychainStore.passwordAccount(connection.id)) ?? "")
            spec.url = connection.address
            return spec
        case .s3, .s3Compatible:
            var spec = EngineSpec(kind: "s3", root: joined(connection.bucket ?? "", relative))
            spec.endpoint = connection.service == .s3Compatible ? connection.address : ""
            spec.region = connection.region ?? ""
            spec.provider = connection.service == .s3 ? "AWS" : "Other"
            spec.accessKey = secret(KeychainStore.accessKeyAccount(connection.id)) ?? ""
            spec.secretKey = secret(KeychainStore.passwordAccount(connection.id)) ?? ""
            return spec
        }
    }

    static func joined(_ directory: String, _ name: String) -> String {
        if directory.isEmpty || directory == "." { return name }
        if name.isEmpty { return directory }
        return directory + "/" + name
    }
}
