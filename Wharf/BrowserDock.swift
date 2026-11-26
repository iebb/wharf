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
                .glassEffect(.regular, in: .capsule)
                Button { searching = false; showTransfers = true } label: {
                    Image(systemName: "arrow.up.arrow.down").font(.body).frame(width: 48, height: 48)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Transfers")
                .accessibilityValue("\(model.activeTransferCount) active")
                .glassEffect(.regular, in: .circle)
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
                    .init(color: Color(.systemBackground).opacity(0), location: 0),
                    .init(color: Color(.systemBackground).opacity(0.96), location: 20 / max(20, geometry.size.height + 20)),
                    .init(color: Color(.systemBackground).opacity(0.96), location: 1)
                ], startPoint: .top, endPoint: .bottom)
                .padding(.top, -20)
                .ignoresSafeArea(edges: .bottom)
            }
        }
    }
}

extension BrowserDock where Actions == EmptyView {
    init(query: Binding<String>, prompt: String, showTransfers: Binding<Bool>) {
        self._query = query
        self.prompt = prompt
        self._showTransfers = showTransfers
        self.actions = { EmptyView() }
    }
}
