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

    static func hex(_ value: UInt32) -> UIColor {
        UIColor(red: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255, blue: CGFloat(value & 0xFF) / 255, alpha: 1)
    }

    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(UIColor { $0.userInterfaceStyle == .dark ? hex(dark) : hex(light) })
    }
}

/// The kind of a place, for its colour square (design rev. 2 §1).
enum PlaceKind: String, Codable, Hashable {
    case device, files, smb, sftp, webdav, s3, ftp, telegram

    init(_ service: Service) {
        switch service {
        case .smb: self = .smb
        case .sftp: self = .sftp
        case .webdav: self = .webdav
        case .s3, .s3Compatible: self = .s3
        case .ftp: self = .ftp
        case .telegram: self = .telegram
        }
    }

    init(_ location: LocationRef, connections: [Connection]) {
        switch location {
        case .local, .shareInbox: self = .device
        case .folder: self = .files
        case .connection(let id): self = connections.first { $0.id == id }.map { PlaceKind($0.service) } ?? .smb
        }
    }

    var fill: Color {
        switch self {
        case .device: WharfColor.dynamic(light: 0x636366, dark: 0x7C7C82)
        case .files: Color(WharfColor.hex(0x1E7CE8))
        case .smb: Color(WharfColor.hex(0xC76A0A))
        case .sftp: Color(WharfColor.hex(0x2F8F5B))
        case .webdav: Color(WharfColor.hex(0x5856D6))
        case .s3: Color(WharfColor.hex(0xB23A6B))
        case .ftp: Color(WharfColor.hex(0x4F6D8F))
        case .telegram: Color(WharfColor.hex(0x0E8A9A))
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
        case .s3: "externaldrive.fill"
        case .ftp: "arrow.up.arrow.down.square.fill"
        case .telegram: "bubble.left.and.bubble.right.fill"
        }
    }
}

/// A solid colour square with a white symbol. Decorative: the kind is in
/// the row's text.
struct KindSquare: View {
    let kind: PlaceKind
    var size: CGFloat = 32

    private var radius: CGFloat { size >= 40 ? 11 : (size >= 32 ? 9 : 8) }
    private var symbolSize: CGFloat { size >= 40 ? 22 : (size >= 32 ? 18 : 16) }

    var body: some View {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
            .fill(kind.fill)
            .frame(width: size, height: size)
            .overlay {
                Image(systemName: kind.symbol)
                    .font(.system(size: symbolSize, weight: .medium))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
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
