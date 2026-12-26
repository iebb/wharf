#if DEBUG
import Foundation
import UIKit
import WharfTelegram

/// Invented chats and chat folders for the sample Telegram connection
/// (HomeSamples), so captures never use a real account. Nothing reaches
/// Telegram. WHARF_SAMPLE_TELEGRAM=folders adds the sample folders,
/// =folders-long also a long folder name, =nofolders shows none, =media
/// adds a chat with a few invented photos and a note (`mediaChat`).
enum TelegramSamples {
    static var mode: String? { HomeSamples.mode == nil ? nil : ProcessInfo.processInfo.environment["WHARF_SAMPLE_TELEGRAM"] }
    /// Fixed, so a remembered tab survives a relaunch.
    static let connectionID = UUID(uuidString: "5A3E1E00-0000-4000-8000-00000000B005")!

    static func isSample(_ id: UUID) -> Bool { mode != nil && id == connectionID }

    private static let selfID: Int64 = 7_000_001
    private static func user(_ id: Int64, _ title: String, contact: Bool = true, bot: Bool = false, hoursAgo: Double, archived: Bool = false) -> TelegramChat {
        TelegramChat(peer: TelegramPeer(kind: .user, id: id, accessHash: id * 3), kind: bot ? .bot : .user, title: title,
                     isArchived: archived, isForum: false, isProtected: false, canSendMedia: true,
                     lastMessageDate: Date(timeIntervalSinceNow: -hoursAgo * 3600), isContact: contact)
    }
    private static func group(_ id: Int64, _ title: String, forum: Bool = false, hoursAgo: Double, archived: Bool = false) -> TelegramChat {
        TelegramChat(peer: TelegramPeer(kind: .channel, id: id, accessHash: id * 3), kind: .supergroup, title: title,
                     isArchived: archived, isForum: forum, isProtected: false, canSendMedia: true,
                     lastMessageDate: Date(timeIntervalSinceNow: -hoursAgo * 3600))
    }
    private static func channel(_ id: Int64, _ title: String, hoursAgo: Double, archived: Bool = false) -> TelegramChat {
        TelegramChat(peer: TelegramPeer(kind: .channel, id: id, accessHash: id * 3), kind: .channel, title: title,
                     isArchived: archived, isForum: false, isProtected: false, canSendMedia: false,
                     lastMessageDate: Date(timeIntervalSinceNow: -hoursAgo * 3600))
    }

    static let saved = TelegramChat(peer: TelegramPeer(kind: .user, id: selfID), kind: .savedMessages, title: "Saved Messages",
                                    isArchived: false, isForum: false, isProtected: false, canSendMedia: true,
                                    lastMessageDate: Date(timeIntervalSinceNow: -600))
    static let harbourCrew = group(101, "Harbour Crew", hoursAgo: 1)
    static let projectAtlas = group(102, "Project Atlas", hoursAgo: 2)
    static let portNews = channel(103, "Port News", hoursAgo: 3)
    static let studioBand = group(104, "Studio Band", forum: true, hoursAgo: 5)
    static let family = user(105, "Mum & Dad", hoursAgo: 7)
    static let designReview = group(106, "Design Review", hoursAgo: 9)
    static let lyricBot = user(107, "Lyric Bot", contact: false, bot: true, hoursAgo: 12)
    static let ferry = channel(108, "Ferry Timetables", hoursAgo: 20)
    static let weekendTrips = group(109, "Weekend Trips", hoursAgo: 26)
    static let readingCircle = group(110, "Reading Circle", hoursAgo: 30)
    static let nightOwls = group(111, "Night Owls", hoursAgo: 40)
    static let pixelGarden = channel(112, "Pixel Garden", hoursAgo: 52)
    static let ana = user(113, "Ana Ortiz", hoursAgo: 70)
    static let oldTown = channel(114, "Old Town Walks", hoursAgo: 90)
    static let recipes = group(115, "Recipes", hoursAgo: 120)
    static let archived = [group(120, "School Reunion 2019", hoursAgo: 900, archived: true), channel(121, "Flat Listings", hoursAgo: 1200, archived: true),
                           user(122, "Old Delivery Bot", contact: false, bot: true, hoursAgo: 2000, archived: true), group(123, "Marathon Training", hoursAgo: 3000, archived: true)]

    /// Only with WHARF_SAMPLE_TELEGRAM=media: the one sample chat with files.
    static let mediaChat = group(130, "Regatta Photos", hoursAgo: 0.1)

    /// The main list in Telegram's order, then the archive.
    static var chats: [TelegramChat] {
        let main: [TelegramChat] = [saved, harbourCrew, projectAtlas, portNews, studioBand, family, designReview, lyricBot, ferry, weekendTrips,
                                    readingCircle, nightOwls, pixelGarden, ana, oldTown, recipes]
        return (mode == "media" ? [mediaChat] : []) + main + archived
    }

    // MARK: Sample chat media (=media)

    /// An invented file sent to `mediaChat`: drawn photos and a short note,
    /// served from memory, so no file is fetched from Telegram.
    struct File {
        let name: String
        let messageID: Int32
        let minutesAgo: Double
        let data: Data
    }

    /// Newest first, as Telegram lists them; a few minutes apart.
    static let files: [File] = [
        File(name: "Harbour Lights.jpg", messageID: 905, minutesAgo: 2, data: photo(sky: (0.10, 0.14, 0.32), sea: (0.05, 0.22, 0.40), sun: (1.00, 0.84, 0.40))),
        File(name: "Blue Dinghy.jpg", messageID: 904, minutesAgo: 4, data: photo(sky: (0.55, 0.78, 0.95), sea: (0.10, 0.42, 0.72), sun: (1.00, 0.95, 0.70))),
        File(name: "Regatta Notes.txt", messageID: 903, minutesAgo: 6,
             data: Data("Regatta notes\n\nStart line at 10:00 by the red buoy.\nBring spare rope and sunscreen.\n".utf8)),
        File(name: "Lighthouse at Dusk.jpg", messageID: 902, minutesAgo: 8, data: photo(sky: (0.85, 0.45, 0.35), sea: (0.20, 0.25, 0.45), sun: (1.00, 0.70, 0.30))),
        File(name: "Pier Morning.jpg", messageID: 901, minutesAgo: 10, data: photo(sky: (0.80, 0.88, 0.92), sea: (0.30, 0.55, 0.60), sun: (1.00, 1.00, 0.85))),
    ]

    #if targetEnvironment(simulator)
    /// Only the isolated playlist root installs rows bound to its browse session.
    @MainActor static var songChat: (folder: TelegramFolder, rows: [TelegramRow])?
    #endif

    /// The sample chat's files as listing rows, filtered like an in-chat search.
    #if targetEnvironment(simulator)
    @MainActor
    #endif
    static func mediaRows(in folder: TelegramFolder, query: String, now: Date = Date()) throws -> [TelegramRow]? {
        #if targetEnvironment(simulator)
        if mode == "songs" {
            guard let songChat, songChat.folder == folder else { return nil }
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return songChat.rows.filter { trimmed.isEmpty || $0.item.name.localizedCaseInsensitiveContains(trimmed) }
        }
        #endif
        guard mode == "media", folder.peer == mediaChat.peer, folder.topicID == nil else { return nil }
        let chatPath = try TelegramRoute.folder(folder).appending(to: "")
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return try files.filter { trimmed.isEmpty || $0.name.localizedCaseInsensitiveContains(trimmed) }.map { file in
            let id = TelegramMediaID(folder: folder, messageID: file.messageID)
            let date = now.addingTimeInterval(-file.minutesAgo * 60)
            return TelegramRow(item: EngineItem(name: file.name, path: try TelegramRoute.media(id).appending(to: chatPath), isDir: false,
                                                size: Int64(file.data.count), hasSize: true, modTime: ISO8601DateFormatter().string(from: date)),
                               kind: .file, readOnly: true, protected: false)
        }
    }

    /// The bytes of a sample file, by its listing path; nil for anything else.
    static func data(connection id: UUID, path: String) -> Data? {
        guard isSample(id), mode == "media", let media = (try? TelegramRoute.decode(path))?.media,
              media.folder.peer == mediaChat.peer else { return nil }
        return files.first { $0.messageID == media.messageID }?.data
    }

    private typealias RGB = (Double, Double, Double)

    /// Sky, sea and a low sun: an invented, recognisably different photo.
    private static func photo(sky: RGB, sea: RGB, sun: RGB) -> Data {
        let size = CGSize(width: 480, height: 360)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            func color(_ rgb: RGB) -> UIColor { UIColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1) }
            color(sky).setFill()
            context.fill(CGRect(origin: .zero, size: size))
            color(sun).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: size.width * 0.6, y: size.height * 0.3, width: 80, height: 80))
            color(sea).setFill()
            context.fill(CGRect(x: 0, y: size.height * 0.58, width: size.width, height: size.height * 0.42))
        }
        return image.jpegData(compressionQuality: 0.85) ?? Data()
    }

    static var folders: [TelegramDialogFilter] {
        guard mode == "folders" || mode == "folders-long" else { return [] }
        var list = [
            TelegramDialogFilter(id: 2, title: "Work", pinned: [projectAtlas.peer], included: [designReview.peer, harbourCrew.peer, saved.peer]),
            TelegramDialogFilter(id: 3, title: "Music 🎵", included: [studioBand.peer, lyricBot.peer, nightOwls.peer]),
            TelegramDialogFilter(id: 4, title: "Family", included: [family.peer, weekendTrips.peer, recipes.peer]),
            TelegramDialogFilter(id: 5, title: "Reading", included: [readingCircle.peer], categories: .broadcasts),
            TelegramDialogFilter(id: 6, title: "Projects", pinned: [designReview.peer, projectAtlas.peer]),
            TelegramDialogFilter(id: 7, title: "Travel", included: [ferry.peer, weekendTrips.peer, oldTown.peer]),
            TelegramDialogFilter(id: 8, title: "Archive 2025"),
        ]
        if mode == "folders-long" {
            list.insert(TelegramDialogFilter(id: 9, title: "Neighbourhood Association Announcements and Events", included: [oldTown.peer, recipes.peer]), at: 3)
        }
        return list
    }

    /// File counts and dates as if those chats had been opened.
    static func observations(now: Date = Date()) -> [TelegramPeer: TelegramFileObservation] {
        let calendar = Calendar.current
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now)
        let lastWeek = calendar.date(byAdding: .day, value: -6, to: now)
        return [
            harbourCrew.peer: TelegramFileObservation(total: 28, newest: yesterday, stamp: harbourCrew.lastMessageDate),
            saved.peer: TelegramFileObservation(total: 112, newest: now, stamp: saved.lastMessageDate),
            ferry.peer: TelegramFileObservation(total: nil, newest: lastWeek, stamp: ferry.lastMessageDate),
            recipes.peer: TelegramFileObservation(total: 0, newest: nil, stamp: recipes.lastMessageDate),
        ]
    }
}
#endif
