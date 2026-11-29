import SwiftUI
import UIKit

enum WharfColor {
    static let primaryAction = Color(red: 0, green: 90 / 255, blue: 193 / 255)
    /// Video surround in either appearance (#080B10).
    static let playerSurround = Color(red: 8 / 255, green: 11 / 255, blue: 16 / 255)

    /// Home and Save to Wharf (design rev. 2 §1).
    static let accent = dynamic(light: 0x005AC1, dark: 0x64A9FF)
    static let page = Color(.systemGroupedBackground)
    static let card = Color(.secondarySystemGroupedBackground)
    static let success = dynamic(light: 0x1D7A35, dark: 0x5AD27A)
    static let error = Color(.systemRed)
    /// The primary button when it can't be used: visible against the page.
    static let disabledFill = dynamic(light: 0xE3E3E8, dark: 0x2C2C2E)

    /// Readable neutral foreground for unavailable rows and unselected icon glyphs.
    static let mutedForeground = dynamic(light: 0x636366, dark: 0xAEAEB2)

    static func hex(_ value: UInt32) -> UIColor {
        UIColor(red: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? hex(dark) : hex(light) })
    }
}

/// The kind of a place, for its colour square (design rev. 2 §1).
enum PlaceKind: String, Codable, Hashable {
    case device, files, smb, sftp, webdav, s3, ftp, telegram, email, dropboxSample, oneDriveSample, googleDriveSample

    var isSampleFixture: Bool { self == .dropboxSample || self == .oneDriveSample || self == .googleDriveSample }

    init(_ service: Service) {
        switch service {
        case .smb: self = .smb
        case .sftp: self = .sftp
        case .webdav: self = .webdav
        case .s3, .s3Compatible: self = .s3
        case .ftp: self = .ftp
        case .telegram: self = .telegram
        case .email: self = .email
        case .dropboxSample: self = .dropboxSample
        case .oneDriveSample: self = .oneDriveSample
        case .googleDriveSample: self = .googleDriveSample
        }
    }

    init(_ location: LocationRef, connections: [Connection]) {
        switch location {
        case .local, .shareInbox: self = .device
        case .folder: self = .files
        case .connection(let id): self = connections.first { $0.id == id }.map { PlaceKind($0.service) } ?? .smb
        }
    }

    /// The light fill.
    var hex: UInt32 {
        switch self {
        case .device: 0x636366
        case .files: 0x1E7CE8
        case .smb: 0xC76A0A
        case .sftp: 0x2F8F5B
        case .webdav: 0x5856D6
        case .s3: 0xB23A6B
        case .ftp: 0x4F6D8F
        case .telegram: 0x0E8A9A
        case .email: 0x71517D
        case .dropboxSample, .oneDriveSample, .googleDriveSample: 0x355E87
        }
    }

    var fill: Color {
        switch self {
        case .device: WharfColor.dynamic(light: hex, dark: 0x7C7C82)
        case .email: WharfColor.dynamic(light: hex, dark: 0x805B8E)
        case .dropboxSample, .oneDriveSample, .googleDriveSample: WharfColor.dynamic(light: hex, dark: 0x42678F)
        default: Color(WharfColor.hex(hex))
        }
    }

    @MainActor
    var symbol: String {
        switch self {
        case .device: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        case .files: "folder.fill"
        case .smb: "server.rack"
        case .sftp: "terminal.fill"
        case .webdav: "globe"
        case .s3, .dropboxSample, .oneDriveSample, .googleDriveSample: "externaldrive.fill"
        case .ftp: "arrow.up.arrow.down.square.fill"
        case .telegram: "bubble.left.and.bubble.right.fill"
        case .email: "envelope.fill"
        }
    }
}

/// A solid colour square with a white symbol. Decorative: the kind is in
/// the row's text.
struct KindSquare: View {
    let kind: PlaceKind
    var size: CGFloat = 32

    var body: some View {
        SymbolSquare(fill: kind.fill, symbol: kind.symbol, size: size)
    }
}

/// The icon slot's square (design §10.1): 28, 32, 40 or 72 pt.
enum IconSlot {
    static func radius(_ size: CGFloat) -> CGFloat { size >= 72 ? 20 : (size >= 40 ? 11 : (size >= 32 ? 9 : 8)) }
    static func symbolSize(_ size: CGFloat) -> CGFloat { size >= 72 ? 40 : (size >= 40 ? 22 : (size >= 32 ? 18 : 16)) }
    static func shape(_ size: CGFloat) -> RoundedRectangle { RoundedRectangle(cornerRadius: radius(size), style: .continuous) }
}

/// Any solid square with a white symbol: a kind square or a custom symbol.
struct SymbolSquare: View {
    let fill: Color
    let symbol: String
    var size: CGFloat = 32

    var body: some View {
        IconSlot.shape(size)
            .fill(fill)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: symbol)
                    .font(.system(size: IconSlot.symbolSize(size), weight: .medium))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
}

/// The 0.5 pt inner edge on photos, plated site icons and thumbnails, so a
/// pale image doesn't melt into a white card (design §10.2).
struct ImageEdge<S: InsettableShape>: ViewModifier {
    let shape: S
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.overlay {
            shape.strokeBorder(scheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.1), lineWidth: 0.5)
        }
    }
}

extension View {
    func imageEdge<S: InsettableShape>(_ shape: S) -> some View { modifier(ImageEdge(shape: shape)) }
}

/// Card surface: flat fill, hairline inner edge, a soft shadow in light
/// mode. Increase Contrast drops the shadow for a 1 pt separator edge.
struct WharfCard: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    var radius: CGFloat = 22

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let increased = contrast == .increased
        content
            .background(WharfColor.card, in: shape)
            .overlay {
                if increased {
                    shape.strokeBorder(Color(.separator), lineWidth: 1)
                } else {
                    shape.strokeBorder(scheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.05), lineWidth: 0.5)
                }
            }
            .clipShape(shape)
            .background {
                if scheme == .light && !increased {
                    shape.fill(WharfColor.card)
                        .shadow(color: .black.opacity(0.04), radius: 1, x: 0, y: 1)
                        .shadow(color: .black.opacity(0.05), radius: 9, x: 0, y: 6)
                }
            }
    }
}

extension View {
    func wharfCard(radius: CGFloat = 22) -> some View { modifier(WharfCard(radius: radius)) }
}

/// "Locations", "Connections", "Save To": 17 pt semibold secondary.
struct CardTitle: View {
    let title: LocalizedStringKey
    var body: some View {
        Text(title)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.secondary)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The separator inside cards: from `leading` to the card's trailing edge.
struct CardSeparator: View {
    var leading: CGFloat
    var body: some View {
        Rectangle().fill(Color(.separator)).frame(height: 0.5).padding(.leading, leading)
    }
}

/// Header + (Add Folder from Files, Add Connection): 20 pt accent symbol in
/// a 44 pt target.
struct HeaderAddButton: View {
    let label: LocalizedStringKey
    var identifier: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(WharfColor.accent)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .accessibilityIdentifier(identifier)
    }
}
