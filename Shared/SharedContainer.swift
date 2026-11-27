import Foundation

/// The App Group container Wharf shares with Save to Wharf: On My iPhone's
/// files, a snapshot of saved places (no secrets), the share sheet's recent
/// destinations and the inbox of sends handed to the app.
enum SharedContainer {
    /// "group.ad.neko.wharf" from Info.plist.
    static var groupID: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "WharfAppGroup") as? String,
              !value.isEmpty, !value.contains("$(") else { return nil }
        return value
    }

    static var url: URL? {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["WHARF_SHARED_CONTAINER"] { return URL(fileURLWithPath: override, isDirectory: true) }
        #endif
        guard let groupID else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID)
    }

    /// On My iPhone in the shared container, so Save to Wharf can write there.
    static var localRoot: URL? { url?.appendingPathComponent("Wharf", isDirectory: true) }

    /// Files staged for the app to send, one folder per hand-off.
    static var inbox: URL? {
        guard let url else { return nil }
        let inbox = url.appendingPathComponent("ShareInbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
        return inbox
    }

    /// The app's On My iPhone folder. Moves the files from the app's own
    /// Documents/Wharf on first use; keeps that folder if the move fails or
    /// the build has no App Group.
    static func appLocalRoot(legacy: URL, fileManager: FileManager = .default) -> URL {
        guard let target = localRoot else { return legacy }
        return migrate(legacy: legacy, to: target, fileManager: fileManager)
    }

    static func migrate(legacy: URL, to target: URL, fileManager: FileManager = .default) -> URL {
        let legacyExists = fileManager.fileExists(atPath: legacy.path)
        if !fileManager.fileExists(atPath: target.path) {
            do {
                try fileManager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if legacyExists { try fileManager.moveItem(at: legacy, to: target) }
                else { try fileManager.createDirectory(at: target, withIntermediateDirectories: true) }
                return target
            } catch {
                return legacyExists ? legacy : target
            }
        }
        guard legacyExists else { return target }
        // Both exist (an earlier move was interrupted): move what doesn't clash.
        let children = (try? fileManager.contentsOfDirectory(atPath: legacy.path)) ?? []
        var kept = false
        for name in children {
            let destination = target.appendingPathComponent(name)
            if fileManager.fileExists(atPath: destination.path) { kept = true; continue }
            do { try fileManager.moveItem(at: legacy.appendingPathComponent(name), to: destination) } catch { kept = true }
        }
        // Anything that couldn't move keeps the old folder in use, so no file disappears.
        if kept { return legacy }
        try? fileManager.removeItem(at: legacy)
        return target
    }

    static func read<T: Decodable>(_ type: T.Type, name: String) -> T? {
        guard let url = url?.appendingPathComponent(name), let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    static func write<T: Encodable>(_ value: T, name: String) {
        guard let url = url?.appendingPathComponent(name), let data = try? JSONEncoder().encode(value) else { return }
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// What Save to Wharf may show of the app's places. Written by the app; no
/// passwords, keys or Telegram messages.
struct SharedPlaces: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var connection: Connection
        /// Needs the app first: a secret the extension can't read, or an
        /// SFTP server identity not yet trusted.
        var needsApp: Bool
    }

    var connections: [Entry] = []
    var folders: [PickedFolder] = []
    /// Telegram chats the app has listed, by connection ID. Title, kind and
    /// posting right only: never message text, previews or unread counts.
    var telegram: [UUID: [TelegramDestination]] = [:]

    static let fileName = "share-places.json"
    static func load() -> SharedPlaces { SharedContainer.read(SharedPlaces.self, name: fileName) ?? SharedPlaces() }
    func save() { SharedContainer.write(self, name: Self.fileName) }
}

/// A chat or topic Save to Wharf can offer. `path` is the app's opaque
/// Telegram route; forums list their topics under `parent`.
struct TelegramDestination: Codable, Hashable, Identifiable {
    enum Kind: String, Codable { case saved, chat, bot, group, forum, channel, topic }
    var path: String
    var title: String
    var kind: Kind
    var canSend: Bool?
    var parent: String?
    var id: String { path }
}
