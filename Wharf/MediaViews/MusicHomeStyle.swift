import SwiftUI

enum MusicHomeColor {
    static let background = WharfColor.dynamic(light: 0xFFFFFF, dark: 0x000000)
    static let text = WharfColor.dynamic(light: 0x111114, dark: 0xFFFFFF)
    static let detail = Color(WharfColor.dynamicUIColor(light: 0x62646B, dark: 0xB1B2BB,
                                                       increasedLight: 0x34343A, increasedDark: 0xE5E5EA))
    static let fill = WharfColor.dynamic(light: 0xF2F2F6, dark: 0x1C1C1E)
    static let blue = WharfColor.dynamic(light: 0x005AC1, dark: 0x78B5FF)
    static let action = WharfColor.dynamic(light: 0x005AC1, dark: 0x115FC4)
    static let quiet = WharfColor.dynamic(light: 0xE9F1FE, dark: 0x172941)
}

struct MusicHomeRule: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        let line = WharfColor.dynamic(light: 0x292B36, dark: 0xEBEBF5).opacity(scheme == .dark ? 0.21 : 0.12)
        Rectangle().fill(opaque || contrast == .increased ? Color(.separator) : line)
            .frame(height: contrast == .increased ? 1 : 0.5)
            .accessibilityHidden(true)
    }
}

struct MusicHomeBackground: View {
    let layout: MusicHomeLayout
    let firstVisit: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        MusicHomeColor.background.overlay {
            if !opaque && contrast != .increased && (firstVisit || layout == .recordShelf) {
                GeometryReader { bounds in
                    let wave = layout == .trackList
                    let tint = WharfColor.dynamic(light: 0x659BF0, dark: 0x195AC0)
                    let peak = (scheme == .dark ? 0.23 : 0.14) * (firstVisit ? 1.0 : 0.72)
                    EllipticalGradient(colors: [tint.opacity(peak), tint.opacity(0)], endRadiusFraction: 0.5)
                        .frame(width: 1.8 * bounds.size.width, height: 0.66 * bounds.size.height)
                        .position(x: bounds.size.width * (wave ? 0.56 : 0.44),
                                  y: bounds.size.height * (firstVisit ? (wave ? 0.54 : 0.33) : 0.025))
                }
                .clipped()
            }
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

struct MusicHomeShortcut: View {
    enum Style { case row, card, compact }
    let title: LocalizedStringKey
    let icon: String
    let style: Style
    let busy: Bool

    var body: some View {
        Group {
            switch style {
            case .row:
                HStack(spacing: 14) {
                    symbol
                    Text(title).font(.body.weight(.medium))
                    Spacer(minLength: 0)
                    chevron
                }
                .padding(.vertical, 6)
                .frame(minHeight: 53)
                .overlay(alignment: .bottom) { MusicHomeRule().padding(.leading, 40) }
            case .card:
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        symbol
                        Spacer(minLength: 0)
                        chevron
                    }
                    Text(title).font(.callout.weight(.semibold))
                }
                .padding(14)
                .frame(maxWidth: .infinity, minHeight: 78, alignment: .leading)
                .background(MusicHomeColor.fill, in: RoundedRectangle(cornerRadius: 19))
            case .compact:
                HStack(spacing: 6) {
                    if busy { ProgressView() } else { symbol }
                    Text(title).font(.subheadline.weight(.semibold))
                }
                .padding(8)
                .frame(maxWidth: .infinity, minHeight: 51)
                .background(MusicHomeColor.fill, in: RoundedRectangle(cornerRadius: 16))
            }
        }
        .foregroundStyle(MusicHomeColor.text)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .contentShape(Rectangle())
    }

    private var symbol: some View {
        Image(systemName: icon).font(.system(size: style == .compact ? 21 : 24))
            .frame(width: style == .compact ? 21 : 26)
            .foregroundStyle(MusicHomeColor.blue).accessibilityHidden(true)
    }

    @ViewBuilder private var chevron: some View {
        if busy { ProgressView() }
        else {
            Image(systemName: "chevron.forward").font(.footnote.weight(.semibold))
                .foregroundStyle(MusicHomeColor.detail).accessibilityHidden(true)
        }
    }
}

struct MusicHomeWelcome: View {
    let layout: MusicHomeLayout
    let height: CGFloat
    let browse: () -> Void
    @EnvironmentObject private var model: AppModel
    @ScaledMetric(relativeTo: .body) private var messageSize: CGFloat = 18

    static func historyGuidance(device: String) -> LocalizedStringResource {
        "Play a song from \(device) to see it here."
    }

    var body: some View {
        VStack(spacing: 0) {
            if layout == .trackList {
                Image("MusicWave").resizable().aspectRatio(804.0 / 320.0, contentMode: .fit)
                    .padding(.top, 29)
                    .padding(.bottom, 10)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            } else {
                Image("MusicRecord").resizable().aspectRatio(900.0 / 630.0, contentMode: .fit)
                    .frame(maxWidth: height < 440 ? 192 : 289)
                    .shadow(color: Color(WharfColor.hex(0x041531)).opacity(0.15), radius: 18, y: 15)
                    .padding(.horizontal, 20)
                    .padding(.top, height < 555 ? 20 : 56)
                    .padding(.bottom, height < 555 ? 20 : 26)
                    .accessibilityHidden(true)
                    .allowsHitTesting(false)
            }
            Text(Self.historyGuidance(device: model.deviceName))
                .font(.system(size: messageSize, weight: .medium))
                .foregroundStyle(MusicHomeColor.text)
                .padding(.horizontal, 20)
            Button(action: browse) {
                HStack(spacing: 9) {
                    Image(systemName: "folder").font(.system(size: 21))
                    Text("Browse Folders").font(.headline)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 25).padding(.vertical, 10)
                .frame(minHeight: 50)
                .background(MusicHomeColor.action, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text(MediaLibrary.music.browseHint))
            .accessibilityIdentifier("music-browse")
            .padding(.horizontal, 20)
            .padding(.top, 19)
        }
        .fixedSize(horizontal: false, vertical: true)
        .multilineTextAlignment(.center)
    }
}

/// Subscribe here rather than invalidating the collection on clock ticks.
struct MusicHomePlayer: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var viewer: ViewerCenter
    @Environment(\.accessibilityReduceTransparency) private var opaque
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        if playback.isActive && viewer.surface == nil {
            MiniPlayerBar()
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .background {
                    let base = MusicHomeColor.background
                    if opaque || contrast == .increased {
                        base.ignoresSafeArea(edges: .bottom)
                    } else {
                        LinearGradient(colors: [base.opacity(0), base], startPoint: .top, endPoint: .bottom)
                            .ignoresSafeArea(edges: .bottom)
                            .allowsHitTesting(false)
                    }
                }
        }
    }
}
