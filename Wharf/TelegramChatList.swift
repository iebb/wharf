import SwiftUI
import WharfTelegram

/// The root's filter chips. Private chats appear only in All; Archived is a
/// row of All, not a filter.
enum TelegramFilter: String, CaseIterable, Identifiable {
    case all, saved, groups, channels, bots

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: String(localized: "All")
        case .saved: String(localized: "Saved")
        case .groups: String(localized: "Groups")
        case .channels: String(localized: "Channels")
        case .bots: String(localized: "Bots")
        }
    }

    func includes(_ kind: TelegramRowKind) -> Bool {
        switch self {
        case .all: true
        case .saved: kind == .saved
        case .groups: kind == .group || kind == .forum
        case .channels: kind == .channel
        case .bots: kind == .bot
        }
    }

    func apply(_ rows: [TelegramRow]) -> [TelegramRow] { rows.filter { includes($0.kind) } }

    static func key(_ connection: UUID) -> String { "telegram.filter." + connection.uuidString }
}

/// The full-pane state of a root listing with nothing to show.
enum TelegramEmptyRoot: Equatable {
    /// Successfully loaded, and Telegram returned no chats at all.
    case noChats
    /// Chats exist, but none of the selected kind.
    case filter(TelegramFilter)

    /// Only after the listing finished successfully: while more pages may
    /// match, keep paging instead. A failed or loading listing keeps its own
    /// state. Saved Messages that didn't resolve gets no invented state.
    static func select(filter: TelegramFilter, loaded: [TelegramRow], finished: Bool, failed: Bool) -> TelegramEmptyRoot? {
        guard finished, !failed else { return nil }
        let chats = loaded.filter { $0.kind != .archived }
        if chats.isEmpty { return .noChats }
        guard filter.apply(loaded).isEmpty else { return nil }
        switch filter {
        case .groups, .channels, .bots: return .filter(filter)
        case .all, .saved: return nil
        }
    }

    var title: String {
        switch self {
        case .noChats: String(localized: "No Chats")
        case .filter(.groups): String(localized: "No Groups to Show")
        case .filter(.channels): String(localized: "No Channels to Show")
        case .filter(.bots): String(localized: "No Bots to Show")
        case .filter: String(localized: "No Chats")
        }
    }

    var message: String {
        switch self {
        case .noChats: String(localized: "Your chats will appear here when Telegram returns them.")
        case .filter: String(localized: "Switch to All to see your other chats.")
        }
    }

    var symbol: String {
        switch self {
        case .noChats: "bubble.left.and.bubble.right"
        case .filter(.channels): "megaphone"
        case .filter(.bots): "cpu"
        case .filter: "person.2"
        }
    }
}

/// What Wharf has seen of a chat's files: only from a listing that started
/// at the newest message with no search. `total` is set only once that
/// listing reached its end. `stamp` is the chat's last-message date at the
/// time; any change means new messages, so the observation is dropped.
struct TelegramFileObservation: Equatable {
    var total: Int?
    var newest: Date?
    var stamp: Date?

    /// From the contiguous listing loaded so far, newest first.
    static func from(_ files: [EngineItem], complete: Bool, stamp: Date?) -> TelegramFileObservation? {
        let newest = files.compactMap(TelegramText.date).max()
        guard complete || newest != nil else { return nil }
        return TelegramFileObservation(total: complete ? files.count : nil, newest: newest, stamp: stamp)
    }
}

/// Second line of a chat row (Camo msg3154), from Telegram-provided or
/// verified cache values only.
struct TelegramRowDetail: Equatable {
    var total: Int?
    var lastFile: Date?
    var topics = false
    var readOnly = false

    private func countText(_ count: Int) -> String {
        count == 1 ? String(localized: "1 file") : String(localized: "\(count) files")
    }

    /// The file count and date parts; "Open to browse files" when neither is known.
    func facts(now: Date = Date(), calendar: Calendar = .current) -> (count: String?, date: String?) {
        if total == 0 { return (String(localized: "No files"), nil) }
        let count = total.map(countText)
        let date = lastFile.map { String(localized: "Last file \(TelegramText.relativeDate($0, now: now, calendar: calendar))") }
        if count == nil && date == nil { return (String(localized: "Open to browse files"), nil) }
        return (count, date)
    }

    /// One line joined with " · ", or at accessibility sizes the date and
    /// Read Only each start their own line.
    func text(stacked: Bool = false, now: Date = Date(), calendar: Calendar = .current) -> String {
        let facts = facts(now: now, calendar: calendar)
        let readOnlyText = readOnly ? String(localized: "Read Only") : nil
        if stacked {
            let first = [topics ? String(localized: "Topics") : nil, facts.count].compactMap { $0 }.joined(separator: " · ")
            return [first.isEmpty ? nil : first, facts.date, readOnlyText].compactMap { $0 }.joined(separator: "\n")
        }
        return [topics ? String(localized: "Topics") : nil, facts.count, facts.date, readOnlyText].compactMap { $0 }.joined(separator: " · ")
    }

    /// VoiceOver value, as sentences: "28 files. Last file Yesterday."
    func spoken(now: Date = Date(), calendar: Calendar = .current) -> String {
        let facts = facts(now: now, calendar: calendar)
        return [topics ? String(localized: "Topics") : nil, facts.count, facts.date].compactMap { $0 }.map { $0 + "." }.joined(separator: " ")
    }
}

/// Initials and colour for a chat without a photo.
enum TelegramAvatar {
    /// #C62828, #B45309, #2E7D32, #00796B, #005AC1, #4F46E5, #AD1457; each ≥ 4.6:1 with white.
    static let palette: [UInt32] = [0xC62828, 0xB45309, 0x2E7D32, 0x00796B, 0x005AC1, 0x4F46E5, 0xAD1457]

    /// Stable for a chat ID across launches and devices.
    static func colorIndex(_ id: Int64) -> Int { Int(UInt64(bitPattern: id) % UInt64(palette.count)) }

    static func color(_ id: Int64) -> Color {
        let value = palette[colorIndex(id)]
        return Color(red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }

    /// First letters of the first two words, one for a single word; one
    /// character for scripts without case.
    static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
        let letters = words.compactMap { word in word.first(where: { $0.isLetter || $0.isNumber }) }
        guard let first = letters.first else {
            return name.trimmingCharacters(in: .whitespacesAndNewlines).first.map { String($0) } ?? ""
        }
        guard first.isCased, letters.count > 1 else { return first.uppercased() }
        return letters.prefix(2).map { $0.uppercased() }.joined()
    }
}

private extension Character {
    var isCased: Bool { uppercased() != lowercased() }
}

extension TelegramText {
    /// "Today", "Yesterday", then the short date.
    static func relativeDate(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        if calendar.isDate(date, inSameDayAs: now) { return String(localized: "Today") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return String(localized: "Yesterday")
        }
        return shortDate(date, now: now, calendar: calendar)
    }
}

extension TelegramRowKind {
    /// Spoken after the name; Saved Messages and Archived say nothing more.
    var spokenKind: String? {
        switch self {
        case .chat: String(localized: "Chat")
        case .bot: String(localized: "Bot")
        case .group, .forum: String(localized: "Group")
        case .channel: String(localized: "Channel")
        case .topic: String(localized: "Topic")
        case .saved, .archived, .file: nil
        }
    }

    var badgeSymbol: String? {
        switch self {
        case .group, .forum: "person.2.fill"
        case .channel: "megaphone.fill"
        case .bot: "cpu.fill"
        default: nil
        }
    }
}

// MARK: - Views

/// Chat row: 44 pt photo or initials, name, and the file details line.
struct TelegramChatLabel: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let row: TelegramRow
    var location: LocationRef?

    private var detail: TelegramRowDetail? {
        guard row.kind != .archived else { return nil }
        let observation = location.flatMap { model.telegramObservation($0, path: row.item.path) }
        return TelegramRowDetail(total: observation?.total, lastFile: observation?.newest, topics: row.kind == .forum, readOnly: row.readOnly)
    }
    private var secondLine: String? {
        if row.kind == .archived {
            guard let location, let count = model.telegramArchivedTotal(location) else { return nil }
            return count == 1 ? String(localized: "1 chat") : String(localized: "\(count) chats")
        }
        return detail?.text(stacked: dynamicTypeSize.isAccessibilitySize)
    }

    var body: some View {
        HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 12) {
            TelegramChatAvatar(row: row, location: location)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.item.name)
                    .font(.body.weight(.semibold)).foregroundStyle(.primary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1).truncationMode(.tail)
                if let secondLine {
                    Text(verbatim: secondLine)
                        .font(.subheadline).foregroundStyle(.secondary)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1).truncationMode(.tail)
                }
            }
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            Spacer(minLength: 0)
        }
        .frame(minHeight: 60)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: spokenLabel))
        .accessibilityValue(Text(verbatim: row.kind == .archived ? (secondLine ?? "") : (detail?.spoken() ?? "")))
    }

    private var spokenLabel: String {
        var parts = [row.item.name]
        if let kind = row.kind.spokenKind { parts.append(kind) }
        if row.readOnly { parts.append(String(localized: "read only")) }
        return parts.joined(separator: ", ")
    }
}

/// Small chat photo, initials, or the Saved Messages / Archived symbol, with
/// the kind badge. All decorative: the row's label says the kind.
struct TelegramChatAvatar: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    let row: TelegramRow
    var location: LocationRef?
    @State private var photo: UIImage?

    private var chat: TelegramChat? { location.flatMap { model.telegramCachedChat($0, path: row.item.path) } }

    var body: some View {
        circle
            .frame(width: 44, height: 44)
            .overlay(alignment: .bottomTrailing) {
                if let symbol = row.kind.badgeSymbol {
                    ZStack {
                        Circle().fill(Color(.systemBackground))
                        Circle().fill(Color(red: 0x8E / 255, green: 0x8E / 255, blue: 0x93 / 255)).padding(2)
                        Image(systemName: symbol).font(.system(size: 10, weight: .semibold)).foregroundStyle(.white)
                    }
                    .frame(width: 19, height: 19)
                    .offset(x: 3, y: 3)
                }
            }
            .accessibilityHidden(true)
            .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramImagesCleared)) { _ in photo = nil }
            .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramSignedOut)) { _ in photo = nil }
            .task(id: chat?.photo) {
                guard let location, let chat, chat.photo != nil else { photo = nil; return }
                let image = await model.telegramChatPhoto(location, chat: chat)
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { photo = image }
            }
    }

    @ViewBuilder
    private var circle: some View {
        switch row.kind {
        case .saved:
            ZStack {
                Circle().fill(WharfColor.primaryAction)
                Image(systemName: "bookmark.fill").font(.system(size: 20)).foregroundStyle(.white)
            }
        case .archived, .topic:
            ZStack {
                Circle().fill(Color.accentColor.opacity(colorScheme == .dark ? 0.18 : 0.12))
                Image(systemName: row.kind == .archived ? "archivebox" : "number").font(.system(size: 20)).foregroundStyle(Color.accentColor)
            }
        default:
            ZStack {
                Circle().fill(TelegramAvatar.color(chat?.peer.id ?? 0))
                Text(verbatim: TelegramAvatar.initials(row.item.name))
                    .font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                    .minimumScaleFactor(0.6).lineLimit(1).padding(4)
                if let photo {
                    Image(uiImage: photo).resizable().scaledToFill().clipShape(Circle()).transition(.opacity)
                }
            }
        }
    }
}

/// All / Saved / Groups / Channels / Bots, pinned under the navigation bar.
struct TelegramFilterBar: View {
    @Binding var selection: TelegramFilter

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(TelegramFilter.allCases) { filter in
                    let on = filter == selection
                    Button { selection = filter } label: {
                        Text(filter.label)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(on ? Color.white : Color.primary)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 32)
                            .background(on ? WharfColor.primaryAction : Color(.tertiarySystemFill), in: Capsule())
                            // The visible capsule is 32 pt; the target is 44 pt.
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(on ? [.isSelected] : [])
                }
            }
            .padding(.horizontal, 20)
        }
        .frame(minHeight: 44)
        .background(Color(.systemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Filter")
    }
}
