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

/// A chat as a List row (44 pt folder, name, file details line) or a Grid
/// tile (72 pt folder, up to two lines of name, up to three of details).
struct TelegramChatLabel: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let row: TelegramRow
    var location: LocationRef?
    var tile = false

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
        return detail?.text(stacked: !tile && dynamicTypeSize.isAccessibilitySize)
    }

    var body: some View {
        content
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: spokenLabel))
            .accessibilityValue(Text(verbatim: row.kind == .archived ? (secondLine ?? "") : (detail?.spoken() ?? "")))
    }

    @ViewBuilder
    private var content: some View {
        if tile {
            // Unboxed: no fill, outline or shadow. Text grows the tile.
            VStack(spacing: 0) {
                TelegramChatFolder(row: row, location: location, size: .grid)
                Text(verbatim: row.item.name)
                    .font(.body.weight(.semibold)).foregroundStyle(.primary)
                    .multilineTextAlignment(.center).lineLimit(2).truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 12)
                if let secondLine {
                    Text(verbatim: secondLine)
                        .font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).lineLimit(3).truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 4)
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 168, alignment: .top)
        } else {
            rowContent
        }
    }

    private var rowContent: some View {
        HStack(alignment: dynamicTypeSize.isAccessibilitySize ? .top : .center, spacing: 12) {
            TelegramChatFolder(row: row, location: location)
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
    }

    private var spokenLabel: String {
        var parts = [row.item.name]
        if let kind = row.kind.spokenKind { parts.append(kind) }
        if row.readOnly { parts.append(String(localized: "read only")) }
        return parts.joined(separator: ", ")
    }
}

/// A chat's folder icon with its cached photo loaded. Decorative: the row's
/// label says the kind.
struct TelegramChatFolder: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let row: TelegramRow
    var location: LocationRef?
    var size: ChatFolderIcon.Size = .list
    @State private var photo: UIImage?

    private var chat: TelegramChat? { location.flatMap { model.telegramCachedChat($0, path: row.item.path) } }

    var body: some View {
        ChatFolderIcon(kind: row.kind, photo: photo, size: size,
                       initials: TelegramAvatar.initials(row.item.name), color: TelegramAvatar.color(chat?.peer.id ?? 0))
            .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramImagesCleared)) { _ in photo = nil }
            .onReceive(NotificationCenter.default.publisher(for: .wharfTelegramSignedOut)) { _ in photo = nil }
            .task(id: chat?.photo) {
                guard let location, let chat, chat.photo != nil else { photo = nil; return }
                let image = await model.telegramChatPhoto(location, chat: chat)
                guard !Task.isCancelled else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) { photo = image }
            }
    }
}

/// Every chat-directory item as a two-tone folder with the chat photo (or
/// initials, or the Saved / Archived / topic symbol) on the front, and the
/// kind badge (chat folders rev. 1.2.1 §4). Geometry is in a 44-unit box
/// scaled to the slot.
struct ChatFolderIcon: View {
    enum Size { case list, grid }

    @Environment(\.colorScheme) private var colorScheme
    let kind: TelegramRowKind
    var photo: UIImage?
    var size: Size = .list
    var initials = ""
    var color: Color = .gray

    private var slot: CGFloat { size == .list ? 44 : 72 }
    private var ring: CGFloat { size == .list ? 1.5 : 2.5 }

    private static func rgb(_ value: UInt32) -> Color {
        Color(red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }

    /// Back and front panel colours; no text is drawn on them.
    private var colors: (back: Color, front: Color) {
        switch kind {
        case .saved: (Self.rgb(0x00489A), Self.rgb(0x005AC1))
        case .archived: (Self.rgb(0x76767C), Self.rgb(0x8E8E93))
        default: colorScheme == .dark ? (Self.rgb(0x2F74BF), Self.rgb(0x4A93E0)) : (Self.rgb(0x3E8EE0), Self.rgb(0x5AA7F5))
        }
    }

    private var symbol: String? {
        switch kind {
        case .saved: "bookmark.fill"
        case .archived: "archivebox.fill"
        case .topic: "number"
        default: nil
        }
    }

    var body: some View {
        ZStack {
            ChatFolderBack().fill(colors.back)
            ChatFolderFront().fill(colors.front)
            front.position(x: slot / 2, y: slot * 0.58)
            if let badge = kind.badgeSymbol {
                let diameter: CGFloat = size == .list ? 16 : 22
                ZStack {
                    Circle().fill(Color(.systemBackground)).frame(width: diameter + 4, height: diameter + 4)
                    Circle().fill(Self.rgb(0x8E8E93)).frame(width: diameter, height: diameter)
                    Image(systemName: badge).font(.system(size: size == .list ? 8 : 11, weight: .semibold)).foregroundStyle(.white)
                }
                .position(x: size == .list ? 44 : 66, y: size == .list ? 35 : 58)
            }
        }
        .frame(width: slot, height: slot)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var front: some View {
        if let symbol {
            Image(systemName: symbol).resizable().scaledToFit()
                .fontWeight(.semibold).foregroundStyle(.white)
                .frame(height: slot * 0.36)
        } else {
            let diameter = slot * 0.5
            ZStack {
                Circle().fill(color)
                Text(verbatim: initials)
                    .font(.system(size: size == .list ? 10 : 16, weight: .semibold)).foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.6)
                if let photo {
                    Image(uiImage: photo).resizable().scaledToFill()
                        .frame(width: diameter, height: diameter).clipShape(Circle()).transition(.opacity)
                }
            }
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(Color.white).frame(width: diameter + 2 * ring, height: diameter + 2 * ring))
        }
    }
}

/// `M3 10a3 3 0 0 1 3-3h10.2l4 4H38a3 3 0 0 1 3 3v20a3 3 0 0 1-3 3H6a3 3 0 0 1-3-3z`
private struct ChatFolderBack: Shape {
    func path(in rect: CGRect) -> Path {
        let s = rect.width / 44
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: rect.minX + x * s, y: rect.minY + y * s) }
        var path = Path()
        path.move(to: p(3, 10))
        path.addArc(tangent1End: p(3, 7), tangent2End: p(6, 7), radius: 3 * s)
        path.addLine(to: p(16.2, 7))
        path.addLine(to: p(20.2, 11))
        path.addArc(tangent1End: p(41, 11), tangent2End: p(41, 14), radius: 3 * s)
        path.addArc(tangent1End: p(41, 37), tangent2End: p(38, 37), radius: 3 * s)
        path.addArc(tangent1End: p(3, 37), tangent2End: p(3, 34), radius: 3 * s)
        path.closeSubpath()
        return path
    }
}

/// Front panel: x 3, y 14, 38 × 23, corner 3.
private struct ChatFolderFront: Shape {
    func path(in rect: CGRect) -> Path {
        let s = rect.width / 44
        return Path(roundedRect: CGRect(x: rect.minX + 3 * s, y: rect.minY + 14 * s, width: 38 * s, height: 23 * s), cornerRadius: 3 * s)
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
