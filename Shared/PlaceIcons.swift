import Foundation
import SwiftUI
import UIKit

// Connection icons (design rev. 2 §10). One slot, one shape: every source
// lands in the kind square's size.

/// Where a place's picture comes from.
enum IconSource: String, Codable, Equatable {
    case photo, symbol, site, chat
}

/// A custom symbol: a system symbol on a colour plate.
struct SymbolIcon: Codable, Equatable, Hashable {
    var symbol: String
    var hex: UInt32
}

/// What the slot draws. Chat photos and site icons arrive as data; custom
/// choices are stored per connection.
enum PlaceIcon: Equatable {
    case kind
    case photo(Data)
    case symbol(SymbolIcon)
    case site(Data)
    case chat(Data)
    case initials(String, UInt32)

    var source: IconSource? {
        switch self {
        case .kind, .initials: nil
        case .photo: .photo
        case .symbol: .symbol
        case .site: .site
        case .chat: .chat
        }
    }

    var data: Data? {
        switch self {
        case .photo(let data), .site(let data), .chat(let data): data
        default: nil
        }
    }
}

/// The choice a connection stores (design §10.4). A custom photo or symbol
/// wins; otherwise a Telegram account uses its account photo and other
/// services their site icon, once one has been fetched.
struct IconChoice: Codable, Equatable {
    /// Stable key for On My iPhone / iPad, which has no connection id.
    static let deviceID = UUID(uuidString: "00000000-0000-4000-8000-0000000000D1")!

    var photo: Data?
    var symbol: SymbolIcon?
    /// The site icon, fetched once after a successful connect.
    var site: Data?
    /// True after the one fetch attempt, including a failure (no message).
    var siteFetched: Bool = false

    /// What the slot shows, before any automatic picture is layered on.
    var custom: PlaceIcon? {
        if let photo { return .photo(photo) }
        if let symbol { return .symbol(symbol) }
        return nil
    }
}

/// The rules for the slot, kept pure so tests can state them.
enum IconPolicy {
    /// Order: custom photo, custom symbol, then the automatic picture
    /// (account photo, else chat initials, for Telegram; the site icon for
    /// everything else), else the kind square.
    static func resolved(choice: IconChoice?, automatic: PlaceIcon?, kind: PlaceKind) -> PlaceIcon {
        if let custom = choice?.custom { return custom }
        return automatic ?? .kind
    }

    /// The automatic picture for a connection row.
    static func automatic(service: Service, site: Data?, accountPhoto: Data?) -> PlaceIcon? {
        if service == .telegram { return accountPhoto.map { .chat($0) } }
        if service == .dropboxSample { return nil }
        return site.map { .site($0) }
    }

    /// The automatic picture for a Telegram chat row.
    static func chatAutomatic(photo: Data?, title: String, kind: TelegramDestination.Kind, fallback: PlaceKind) -> PlaceIcon {
        if let photo { return .chat(photo) }
        if kind == .saved { return .kind }
        return .initials(Initials.of(title), fallback.hex)
    }
}

/// A site icon is accepted only when it is small, square, opaque and at
/// least 32 px (design §10.3).
enum SiteIconRules {
    static let maxBytes = 256 * 1024
    static let minimumEdge = 32
    /// Off-white counts as a plate.
    static let plateLuminance = 0.96

    static func accepted(data: Data) -> Bool {
        guard data.count <= maxBytes, let image = UIImage(data: data), let cg = image.cgImage else { return false }
        return min(cg.width, cg.height) >= minimumEdge
    }

    /// True when any corner is transparent or white, so the picture needs
    /// the kind colour behind it.
    static func needsPlate(_ image: CGImage) -> Bool {
        let w = image.width, h = image.height
        guard w == h, w >= 120, let data = RGBA.pixels(image) else { return true }
        for (x, y) in [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)] {
            let i = (y * w + x) * 4
            let alpha = Double(data[i + 3]) / 255
            if alpha < 0.98 { return true }

        }
        return false
    }
}

enum RGBA {
    /// The image's pixels as straight RGBA, unpremultiplied.
    static func pixels(_ image: CGImage) -> [UInt8]? {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        guard let context = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        for i in stride(from: 0, to: data.count, by: 4) {
            let alpha = Double(data[i + 3]) / 255
            guard alpha > 0 else { continue }
            data[i] = UInt8(min(255, Double(data[i]) / alpha))
            data[i + 1] = UInt8(min(255, Double(data[i + 1]) / alpha))
            data[i + 2] = UInt8(min(255, Double(data[i + 2]) / alpha))
        }
        return data
    }
}

/// Two letters from a chat title (design §10.3).
enum Initials {
    static func of(_ title: String) -> String {
        let words = title.split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let letters: String
        if words.count >= 2 {
            letters = words.prefix(2).compactMap { $0.first }.map(String.init).joined()
        } else {
            letters = String(words.first?.prefix(2) ?? "")
        }
        return letters.uppercased()
    }
}

/// Custom photos are stored as JPEG, longest edge 256 px (design §10.4).
enum CustomPhoto {
    static let maxEdge = 216

    static func stored(_ data: Data) -> Data? {
        guard let image = UIImage(data: data), let cg = image.cgImage else { return nil }
        let edge = min(maxEdge, min(cg.width, cg.height))
        let fitted = CGSize(width: edge, height: edge)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: fitted, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: fitted))
            let oriented = image.size
            let scale = CGFloat(edge) / min(oriented.width, oriented.height)
            let width = oriented.width * scale, height = oriented.height * scale
            image.draw(in: CGRect(x: (CGFloat(edge) - width) / 2, y: (CGFloat(edge) - height) / 2, width: width, height: height))
        }
        return rendered.jpegData(compressionQuality: 0.85)
    }
}

/// The symbol grid (design §10.6): six rows, in this order.
enum IconSymbols {
    static let all = ["folder.fill", "server.rack", "globe", "house.fill", "briefcase.fill", "music.note", "photo.fill", "film.fill", "book.fill", "star.fill"]
    static let colors: [UInt32] = [0x1E7CE8, 0x0E8A9A, 0x2F8F5B, 0xC76A0A, 0xC9342C, 0xB23A6B, 0x5856D6, 0x636366]

}

/// A connection's stored choice, on this device only.
enum PlaceIconStore {
    static func load(_ id: UUID) -> IconChoice {
        guard let data = try? Data(contentsOf: file(id)) else { return IconChoice() }
        return (try? JSONDecoder().decode(IconChoice.self, from: data)) ?? IconChoice()
    }

    static func save(_ choice: IconChoice, id: UUID) {
        guard let folder = SharedContainer.url else { return }
        var icons = folder.appendingPathComponent("icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: icons, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? icons.setResourceValues(values)
        guard let data = try? JSONEncoder().encode(choice) else { return }
        try? data.write(to: file(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func remove(_ id: UUID) { try? FileManager.default.removeItem(at: file(id)) }

    private static func file(_ id: UUID) -> URL {
        (SharedContainer.url ?? URL(fileURLWithPath: "/dev/null")).appendingPathComponent("icons/\(id.uuidString).json")
    }
}

/// One fetched chat picture, remembered so reopening doesn't fetch again.
@MainActor
enum ChatIconCache {
    private final class Box {
        var values: [String: Data] = [:]
    }
    private static let memory = Box()

    static func picture(connection: UUID, path: String) -> Data? {
        let name = key(connection, path)
        if let cached = memory.values[name] { return cached }
        let file = directory().appendingPathComponent(name)
        guard let data = try? Data(contentsOf: file) else { return nil }
        memory.values[name] = data
        return data
    }

    static func store(_ data: Data, connection: UUID, path: String) {
        let name = key(connection, path)
        memory.values[name] = data
        try? data.write(to: directory().appendingPathComponent(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    static func remove(connection: UUID) {
        let prefix = connection.uuidString + "-"
        memory.values = memory.values.filter { !$0.key.hasPrefix(prefix) }
        for name in (try? FileManager.default.contentsOfDirectory(atPath: directory().path)) ?? [] where name.hasPrefix(prefix) {
            try? FileManager.default.removeItem(at: directory().appendingPathComponent(name))
        }
    }

    private static func key(_ connection: UUID, _ path: String) -> String {
        let hash = path.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return "\(connection.uuidString)-\(String(hash, radix: 16))"
    }

    private static func directory() -> URL {
        let folder = (SharedContainer.url ?? FileManager.default.temporaryDirectory).appendingPathComponent("chat-icons", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
}

/// The one slot every place icon is drawn in (design §10.1).
struct PlaceIconView: View {
    let icon: PlaceIcon
    let kind: PlaceKind
    var size: CGFloat = 32

    var body: some View {
        let shape = IconSlot.shape(size)
        switch icon {
        case .kind:
            KindSquare(kind: kind, size: size)
        case .symbol(let symbol):
            SymbolSquare(fill: Color(WharfColor.hex(symbol.hex)), symbol: symbol.symbol, size: size)
        case .initials(let letters, let hex):
            shape.fill(Color(WharfColor.hex(hex)))
                .frame(width: size, height: size)
                .overlay {
                    Text(verbatim: letters)
                        .font(.system(size: size * 0.38, weight: .semibold))
                        .foregroundStyle(.white)
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                }
                .accessibilityHidden(true)
        case .photo(let data), .chat(let data):
            fitted(data, shape: shape, plate: nil)
        case .site(let data):
            fitted(data, shape: shape, plate: plated(data) ? Color.white : nil)
        }
    }

    private func siteEdge(_ image: UIImage) -> CGFloat {
        min(size * 0.62, CGFloat(min(image.cgImage?.width ?? 0, image.cgImage?.height ?? 0)) * 2)
    }

    private func plated(_ data: Data) -> Bool {
        guard let image = UIImage(data: data)?.cgImage else { return true }
        return SiteIconRules.needsPlate(image)
    }

    @ViewBuilder
    private func fitted(_ data: Data, shape: RoundedRectangle, plate: Color?) -> some View {
        let picture = UIImage(data: data)
        if let plate {
            shape.fill(plate)
                .frame(width: size, height: size)
                .overlay {
                    if let picture {
                        Image(uiImage: picture).resizable().aspectRatio(contentMode: .fit)
                            .frame(width: siteEdge(picture), height: siteEdge(picture))
                    }
                }
                .imageEdge(shape)
                .accessibilityHidden(true)
        } else {
            shape.fill(Color(.tertiarySystemFill))
                .frame(width: size, height: size)
                .overlay {
                    if let picture {
                        Image(uiImage: picture).resizable().aspectRatio(contentMode: .fill)
                            .frame(width: size, height: size).clipped()
                    }
                }
                .clipShape(shape)
                .imageEdge(shape)
                .accessibilityHidden(true)
        }
    }
}
