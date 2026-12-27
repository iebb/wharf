import SwiftUI

/// Shared bottom dock for Locations and every folder: a search capsule (at least 48 pt)
/// beside Transfers, with the mini-player 8 pt above when it is active.
/// Install inside safeAreaInset so the last list row scrolls clear of it.
struct BrowserDock<Actions: View>: View {
    @EnvironmentObject private var model: AppModel
    @Binding var query: String
    var prompt: String
    @Binding var showTransfers: Bool
    /// The page colour the dock fades into: Home's grouped page, or the
    /// folders' system background.
    var background = Color(.systemBackground)
    /// False on Home while a split view's sidebar shows its own Find a
    /// Location field: the dock keeps only Transfers (spec §6.1).
    var showsSearch = true
    @ViewBuilder var actions: () -> Actions
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 8) {
            actions()
            DockMiniPlayer()
            HStack(spacing: 8) {
                if showsSearch { searchField } else { Spacer(minLength: 0) }
                Button { searching = false; showTransfers = true } label: {
                    // The whole 48 pt circle takes taps, whatever surface the
                    // dock draws (an opaque fill isn't hit-testable on its own).
                    Image(systemName: "arrow.left.arrow.right").font(.body).frame(width: 48, height: 48)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Transfers")
                .accessibilityValue("\(model.activeTransferCount) active")
                .dockSurface(Circle())
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .accessibilityShowsLargeContentViewer()
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 0)
        .background {
            GeometryReader { geometry in
                LinearGradient(stops: [
                    .init(color: background.opacity(0), location: 0),
                    .init(color: background.opacity(0.96), location: 20 / max(20, geometry.size.height + 20)),
                    .init(color: background.opacity(0.96), location: 1)
                ], startPoint: .top, endPoint: .bottom)
                .padding(.top, -20)
                .ignoresSafeArea(edges: .bottom)
            }
        }
    }

    private var searchField: some View {
        DockSearchField(query: $query, prompt: prompt, searching: $searching)
            // Chrome, capped like Transfers and the mini player beside it: the
            // capsule stays one short, readable line at the largest text
            // sizes on every screen with the dock, instead of growing over
            // the list. Selection actions above keep the reader's size.
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }
}

/// The dock's search capsule. Its own view, so its scaled padding follows
/// the capped text size the dock gives it.
private struct DockSearchField: View {
    @Binding var query: String
    var prompt: String
    var searching: FocusState<Bool>.Binding
    @ScaledMetric(relativeTo: .body) private var fieldPadding: CGFloat = 12

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
            TextField(text: $query, prompt: Text(prompt).foregroundStyle(WharfColor.mutedForeground)) { Text(prompt) }
                .font(.body)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused(searching)
                .accessibilityLabel(Text(prompt))
                .padding(.vertical, fieldPadding)
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Search")
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, query.isEmpty ? 16 : 0)
        .frame(minHeight: 48)
        // A tap anywhere in the 48 pt capsule, not only on the line of text,
        // starts searching, in every surface mode. Clear keeps its own taps.
        .contentShape(Capsule())
        .onTapGesture { searching.wrappedValue = true }
        .dockSurface(Capsule())
    }
}

extension BrowserDock where Actions == EmptyView {
    init(query: Binding<String>, prompt: String, showTransfers: Binding<Bool>, background: Color = Color(.systemBackground), showsSearch: Bool = true) {
        self._query = query
        self.prompt = prompt
        self._showTransfers = showTransfers
        self.background = background
        self.showsSearch = showsSearch
        self.actions = { EmptyView() }
    }
}

/// Glass, or the opaque card colour with Reduce Transparency (design rev. 2 §1)
/// or Increase Contrast (a 1 pt separator edge, as WharfCard).
struct DockSurface<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        if contrast == .increased {
            content.background(WharfColor.card, in: shape).overlay(shape.stroke(Color(.separator), lineWidth: 1))
        } else if reduceTransparency {
            content.background(WharfColor.card, in: shape).overlay(shape.stroke(Color(.separator), lineWidth: 0.5))
        } else {
            content.glassEffect(.regular, in: shape)
        }
    }
}

extension View {
    func dockSurface<S: Shape>(_ shape: S) -> some View { modifier(DockSurface(shape: shape)) }
}

/// The dock's mini player. It observes playback itself, so the dock and the
/// screen around it don't redraw on every playback tick.
private struct DockMiniPlayer: View {
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var viewer: ViewerCenter

    var body: some View {
        if playback.isActive && viewer.surface == nil { MiniPlayerBar() }
    }
}
