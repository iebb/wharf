#if DEBUG
import Foundation
import WharfTelegram

/// Invented chats and chat folders for the sample Telegram connection
/// (HomeSamples), so captures never use a real account. Nothing reaches
/// Telegram. WHARF_SAMPLE_TELEGRAM=folders adds the sample folders,
/// =folders-long also a long folder name, =nofolders shows none.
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

    /// The main list in Telegram's order, then the archive.
    static var chats: [TelegramChat] {
        [saved, harbourCrew, projectAtlas, portNews, studioBand, family, designReview, lyricBot, ferry, weekendTrips,
         readingCircle, nightOwls, pixelGarden, ana, oldTown, recipes] + archived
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
