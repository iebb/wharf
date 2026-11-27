import SwiftUI

/// Shared bottom dock for Locations and every folder: a 48 pt search capsule
/// beside Transfers, with the mini-player 8 pt above when it is active.
/// Install inside safeAreaInset so the last list row scrolls clear of it.
struct BrowserDock<Actions: View>: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var playback: PlaybackController
    @EnvironmentObject private var viewer: ViewerCenter
    @Binding var query: String
    var prompt: String
    @Binding var showTransfers: Bool
    /// The page colour the dock fades into: Home's grouped page, or the
    /// folders' system background.
    var background = Color(.systemBackground)
    @ViewBuilder var actions: () -> Actions
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 8) {
            actions()
            if playback.isActive && viewer.surface == nil { MiniPlayerBar() }
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField(prompt, text: $query)
                        .font(.body)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.search)
                        .focused($searching)
                        .accessibilityLabel(Text(prompt))
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary).frame(width: 44, height: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear Search")
                    }
                }
                .padding(.leading, 16)
                .padding(.trailing, query.isEmpty ? 16 : 0)
                .frame(height: 48)
                .dockSurface(Capsule())
                Button { searching = false; showTransfers = true } label: {
                    Image(systemName: "arrow.up.arrow.down").font(.body).frame(width: 48, height: 48)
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
}

extension BrowserDock where Actions == EmptyView {
    init(query: Binding<String>, prompt: String, showTransfers: Binding<Bool>, background: Color = Color(.systemBackground)) {
        self._query = query
        self.prompt = prompt
        self._showTransfers = showTransfers
        self.background = background
        self.actions = { EmptyView() }
    }
}

/// Glass, or the opaque card colour with Reduce Transparency (design rev. 2 §1).
private struct DockSurface<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content.background(WharfColor.card, in: shape).overlay(shape.stroke(Color(.separator), lineWidth: 0.5))
        } else {
            content.glassEffect(.regular, in: shape)
        }
    }
}

private extension View {
    func dockSurface<S: Shape>(_ shape: S) -> some View { modifier(DockSurface(shape: shape)) }
}
