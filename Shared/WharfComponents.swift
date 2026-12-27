import SwiftUI

// Shared controls for the accessibility pass (spec §3): one of each, used by
// the app and by Save to Wharf. Colours are the WharfColor tokens.

// MARK: - §3.1 Prominent button

/// The one prominent button: a #005AC1 capsule with a white headline label in
/// both appearances (never the lighter dark-mode accent). Disabled, it keeps
/// a visible `disabledFill` with a muted label rather than fading out.
///
/// `.fill` stretches to the available width (sheets, footers, 50 pt);
/// `.intrinsic` hugs its label (empty and error states, 44 pt).
struct WharfPrimaryButtonStyle: ButtonStyle {
    enum Width { case fill, intrinsic }
    var width: Width = .fill
    var minHeight: CGFloat = 50

    func makeBody(configuration: Configuration) -> some View {
        WharfPrimaryButtonLabel(configuration: configuration, width: width, minHeight: minHeight)
    }
}

private struct WharfPrimaryButtonLabel: View {
    let configuration: ButtonStyleConfiguration
    let width: WharfPrimaryButtonStyle.Width
    let minHeight: CGFloat
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .font(.headline)
            .multilineTextAlignment(.center)
            .foregroundStyle(isEnabled ? Color.white : WharfColor.mutedForeground)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .frame(maxWidth: width == .fill ? .infinity : nil, minHeight: minHeight)
            .background(isEnabled ? WharfColor.primaryAction : WharfColor.disabledFill, in: Capsule())
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Capsule())
    }
}

extension ButtonStyle where Self == WharfPrimaryButtonStyle {
    /// Full width, 50 pt: sheet and footer actions (Copy Here, Save, Sign In…).
    static var wharfPrimary: WharfPrimaryButtonStyle { WharfPrimaryButtonStyle() }
    /// Hugs its label, 44 pt: the first action of an empty or error state.
    static var wharfPrimaryInline: WharfPrimaryButtonStyle { WharfPrimaryButtonStyle(width: .intrinsic, minHeight: 44) }
}

// MARK: - §3.2 Secondary button

extension View {
    /// The bordered accent capsule beside or under a prominent button
    /// (Edit Connection, New Folder, View Options, Send File from Files…).
    /// Works on `Button` and `Menu`.
    func wharfSecondaryButton() -> some View {
        self
            .font(.body.weight(.semibold))
            .buttonStyle(.bordered)
            .tint(WharfColor.accent)
            .controlSize(.large)
            .buttonBorderShape(.capsule)
    }
}

// MARK: - §3.3 Text action inside a row

/// A text button inside a List row: its own 44 pt hit area (so several
/// buttons in one row don't become one tap target), accent text, or the
/// error colour for a destructive role. The role stays for VoiceOver.
struct WharfRowActionStyle: ButtonStyle {
    var alignment: Alignment = .leading

    func makeBody(configuration: Configuration) -> some View {
        WharfRowActionLabel(configuration: configuration, alignment: alignment)
    }
}

private struct WharfRowActionLabel: View {
    let configuration: ButtonStyleConfiguration
    let alignment: Alignment
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        configuration.label
            .font(.body)
            .foregroundStyle(!isEnabled ? WharfColor.mutedForeground
                             : (configuration.role == .destructive ? WharfColor.error : WharfColor.accent))
            .frame(minWidth: 44, minHeight: 44, alignment: alignment)
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.5 : 1)
    }
}

extension ButtonStyle where Self == WharfRowActionStyle {
    /// Retry, Go Up, Choose Another Location, Select All, Cancel Transfer…
    static var wharfRowAction: WharfRowActionStyle { WharfRowActionStyle() }
}

// MARK: - §3.4 Empty, error and no-results state

/// The one empty/error/no-results pattern: a `ContentUnavailableView` with a
/// muted description and its actions stacked 12 pt apart (first
/// `.wharfPrimaryInline`, second `.wharfSecondaryButton()`). At accessibility
/// sizes it scrolls, so actions under a long description stay reachable.
///
/// Place it over a List with `.wharfEmptyState(when:)`, not as a row.
struct WharfEmptyState<Actions: View>: View {
    private let title: Text
    private let systemImage: String
    private let description: Text?
    private let actions: Actions
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(_ title: Text, systemImage: String, description: Text? = nil, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.systemImage = systemImage
        self.description = description
        self.actions = actions()
    }

    init(_ title: LocalizedStringKey, systemImage: String, description: Text? = nil, @ViewBuilder actions: () -> Actions) {
        self.init(Text(title), systemImage: systemImage, description: description, actions: actions)
    }

    /// A title that is already localized (a failure's title, say).
    /// Disfavored, as on `Text`, so a string literal title is a
    /// localization key, not verbatim text.
    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, systemImage: String, description: Text? = nil, @ViewBuilder actions: () -> Actions) {
        self.init(Text(title), systemImage: systemImage, description: description, actions: actions)
    }

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            ScrollView { content }
                .scrollBounceBehavior(.basedOnSize)
        } else {
            content
        }
    }

    private var content: some View {
        ContentUnavailableView {
            Label { title } icon: { Image(systemName: systemImage) }
        } description: {
            if let description { description.foregroundStyle(WharfColor.mutedForeground) }
        } actions: {
            VStack(spacing: 12) { actions }
        }
    }
}

extension WharfEmptyState where Actions == EmptyView {
    init(_ title: LocalizedStringKey, systemImage: String, description: Text? = nil) {
        self.init(Text(title), systemImage: systemImage, description: description) { EmptyView() }
    }

    @_disfavoredOverload
    init<S: StringProtocol>(_ title: S, systemImage: String, description: Text? = nil) {
        self.init(Text(title), systemImage: systemImage, description: description) { EmptyView() }
    }
}

extension View {
    /// Shows `state` centred over this List (no row, no separators) while
    /// `condition` holds.
    ///
    /// Pass `listIsEmpty` when the List then has no rows: the empty List is
    /// hidden from accessibility while the state shows. Left in the tree, an
    /// empty List under the state cut the iPad sidebar's rows below the
    /// state's title out of the accessibility tree.
    func wharfEmptyState<Content: View>(when condition: Bool, listIsEmpty: Bool = false,
                                        @ViewBuilder _ state: () -> Content) -> some View {
        accessibilityHidden(condition && listIsEmpty)
            .overlay {
                if condition { state() }
            }
    }
}

/// An error shown above items that are still listed (`failure != nil` with
/// stale items): one row, not the overlay. Put Try Again in `actions` with
/// `.wharfRowAction`.
struct WharfInlineErrorRow<Actions: View>: View {
    let title: Text
    let message: Text?
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(WharfColor.error)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                title.font(.headline)
                if let message { message.font(.subheadline).foregroundStyle(WharfColor.mutedForeground) }
                actions()
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - §3.5 Section header

/// Headline, muted, not upper-cased, a VoiceOver heading. For headers that
/// group controls (Locations, Connections, Save To). Headers that are data
/// (months, albums) stay primary.
struct WharfSectionHeader: View {
    private let title: Text

    init(_ title: LocalizedStringKey) { self.title = Text(title) }
    init(verbatim title: String) { self.title = Text(verbatim: title) }
    init(_ title: Text) { self.title = title }

    var body: some View {
        title
            .font(.headline)
            .foregroundStyle(WharfColor.mutedForeground)
            .textCase(nil)
            .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - §3.6 Destination row

/// One row for every picker (Copy/Move/Download/Send To, Save To): a leading
/// icon, the title, an optional muted detail, and a trailing chevron.
/// Use a `PlaceIconView` at 32 pt for places, or `WharfFolderGlyph()` for
/// folders inside a place.
struct WharfDestinationRow<Icon: View>: View {
    let title: String
    var detail: String?
    var detailIsError = false
    var showsChevron = true
    @ViewBuilder let icon: () -> Icon
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let large = dynamicTypeSize.isAccessibilitySize
        let hasDetail = detail?.isEmpty == false
        HStack(spacing: 14) {
            if large {
                // At accessibility sizes the icon sits on a line above the
                // name, so the name gets the row's width and wraps between
                // words, not inside one ("Docu-/ments Only" beside the icon).
                VStack(alignment: .leading, spacing: 4) {
                    icon()
                    texts(large: true, hasDetail: hasDetail)
                }
                .padding(.vertical, 8)
            } else {
                icon()
                texts(large: false, hasDetail: hasDetail)
            }
            Spacer(minLength: 8)
            if showsChevron {
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: hasDetail ? 58 : 52)
        .contentShape(Rectangle())
    }

    private func texts(large: Bool, hasDetail: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title)
                .font(.body)
                .foregroundStyle(Color.primary)
                .lineLimit(large ? nil : 1)
                .fixedSize(horizontal: false, vertical: large)
            if let detail, hasDetail {
                Text(verbatim: detail)
                    .font(.footnote)
                    .foregroundStyle(detailIsError ? WharfColor.error : WharfColor.mutedForeground)
                    .lineLimit(large ? nil : 1)
                    .fixedSize(horizontal: false, vertical: large)
            }
        }
    }
}

/// `folder.fill` in the accent, in a 28 pt slot: folder rows in pickers.
struct WharfFolderGlyph: View {
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 28

    var body: some View {
        Image(systemName: "folder.fill")
            .font(.title3)
            .foregroundStyle(WharfColor.accent)
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

// MARK: - §3.7 Selection marks

/// On plain rows and solid tiles: an outline circle (muted) or a filled
/// checkmark (accent). Selection is spoken through `.isSelected`.
struct WharfSelectionMark: View {
    let selected: Bool

    var body: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.title3)
            .foregroundStyle(selected ? WharfColor.accent : WharfColor.mutedForeground)
            .accessibilityHidden(true)
    }
}

/// Over images and thumbnails (bottom-trailing): a 26 pt circle with a
/// 1.5 pt white ring; a white checkmark on primaryAction when selected, a
/// 25 % black fill when not.
struct WharfSelectionBadge: View {
    let selected: Bool
    @ScaledMetric(relativeTo: .title3) private var side: CGFloat = 26

    var body: some View {
        Group {
            if selected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: side))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, WharfColor.primaryAction)
            } else {
                Circle().fill(.black.opacity(0.25)).frame(width: side, height: side)
            }
        }
        .background(Circle().stroke(.white, lineWidth: 1.5))
        .accessibilityHidden(true)
    }
}

// MARK: - §3.8 Artwork / file placeholder

/// The one placeholder for missing artwork or thumbnails: systemGray6 fill,
/// a muted glyph at 42 % of the side, a 0.5 pt separator edge, continuous
/// corners (`IconSlot.radius(side)` unless a radius is given).
struct WharfArtworkPlaceholder: View {
    var systemImage = "music.note"
    let side: CGFloat
    var radius: CGFloat?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius ?? IconSlot.radius(side), style: .continuous)
        shape.fill(Color(.systemGray6))
            .overlay {
                Image(systemName: systemImage)
                    .font(.system(size: side * 0.42))
                    .foregroundStyle(WharfColor.mutedForeground)
            }
            .overlay(shape.strokeBorder(Color(.separator), lineWidth: 0.5))
            .frame(width: side, height: side)
            .accessibilityHidden(true)
    }
}

// MARK: - §3.9 Status line

/// Transfers and Share rows: the icon is tinted by state, the text stays
/// primary (only a failure reason line uses the error colour).
struct WharfStatusLabel: View {
    enum Tone { case success, failure, active, neutral }
    let title: Text
    let systemImage: String
    let tone: Tone

    init(_ title: LocalizedStringKey, systemImage: String, tone: Tone) {
        self.title = Text(title)
        self.systemImage = systemImage
        self.tone = tone
    }

    init(_ title: Text, systemImage: String, tone: Tone) {
        self.title = title
        self.systemImage = systemImage
        self.tone = tone
    }

    var body: some View {
        Label {
            title.foregroundStyle(Color.primary)
        } icon: {
            Image(systemName: systemImage).foregroundStyle(iconStyle)
        }
    }

    private var iconStyle: Color {
        switch tone {
        case .success: WharfColor.success
        case .failure: WharfColor.error
        case .active: WharfColor.accent
        case .neutral: WharfColor.mutedForeground
        }
    }
}
