import SwiftUI
import UIKit

struct LyricActivityAction: View {
    @EnvironmentObject private var playback: PlaybackController
    // The controller reads lyrics.state for eligibility, but doesn't publish
    // its coordinator's changes (notably when lyrics load while paused).
    @ObservedObject var lyrics: LyricsCoordinator
    @ObservedObject var liveLyrics: LyricActivity
    @Binding var consent: UUID?

    var body: some View {
        if liveLyrics.showing {
            Button("Hide Lyrics Outside Wharf", systemImage: "stop.circle") {
                liveLyrics.stop()
            }
            .accessibilityHint("Ends the Live Activity without changing playback.")
            Divider()
        } else if playback.canShowLiveLyrics && !liveLyrics.unsupported {
            Button("Show Lyrics Outside Wharf", systemImage: "quote.bubble") { [id = playback.itemID] in
                liveLyrics.issue = nil
                consent = id
            }
            Divider()
        }
    }
}

/// Keep confirmation on the player, independent of the menu and any track
/// changes while the alert is up. Only the explicit confirmation can start.
struct LyricActivityPresentation: ViewModifier {
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @ObservedObject var liveLyrics: LyricActivity
    @Binding var consent: UUID?

    private var confirming: Binding<Bool> {
        Binding(get: { consent != nil }, set: { if !$0 { consent = nil } })
    }

    func body(content: Content) -> some View {
        content
            .alert("Show Lyrics Outside Wharf?", isPresented: confirming, presenting: consent) { id in
                Button("Cancel", role: .cancel) { }
                Button("Show Lyrics") { playback.startLiveLyrics(for: id) }
            } message: { _ in
                if UIDevice.current.userInterfaceIdiom == .pad {
                    Text("For this listening session, Wharf can show lyrics in a Live Activity. Other people may see them on your Lock Screen or on connected displays.")
                } else {
                    Text("For this listening session, Wharf can show lyrics in a Live Activity. Other people may see them on your Lock Screen, in the Dynamic Island or on connected displays.")
                }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if let issue = liveLyrics.issue {
                    recovery(for: issue)
                        .task(id: issue) {
                            do { try await Task.sleep(for: .seconds(voiceOver ? 30 : 10)) } catch { return }
                            if liveLyrics.issue == issue { liveLyrics.issue = nil }
                        }
                }
            }
            .onChange(of: playback.itemID) { _, newID in
                if let requested = consent, requested != newID {
                    consent = nil
                    liveLyrics.issue = .changed
                }
            }
            .onDisappear {
                consent = nil
                liveLyrics.issue = nil
            }
    }

    private func recovery(for issue: LyricActivity.Issue) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 0) {
                switch issue {
                case .off:
                    Text("Live Activities are off for Wharf. You can turn them on in Settings.")
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        Button {
                            liveLyrics.issue = nil
                            openURL(url)
                        } label: {
                            Text("Open Settings").frame(minHeight: 44).contentShape(Rectangle())
                        }
                    }
                case .unsupported: Text("Live Activities aren’t available on this device.")
                case .unavailable: Text("Live Activities aren’t available right now.")
                case .limit: Text("Too many Live Activities are running. Try again later.")
                case .startFailed: Text("Wharf couldn’t start the Live Activity.")
                case .changed: Text("The song changed.")
                case .ended: Text("The song ended. Replay it to show lyrics.")
                case .untimed: Text("These lyrics aren’t timed. You can still read them in Wharf.")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            Button { liveLyrics.issue = nil } label: {
                Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("Dismiss")
        }
        .font(.footnote)
        .frame(maxWidth: 560)
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }
}
