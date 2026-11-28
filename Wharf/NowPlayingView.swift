import SwiftUI

/// Adapted from Telisten 78b7506 LyricsPanel (Copyright (c) 2026 Kitta
/// Ltd, BSD-3-Clause; full license in LyricsService.swift).
/// Embedded in Wharf's existing NowPlayingView, preserving its transport.
struct LyricsPanel: View {
    @ObservedObject var lyrics: LyricsCoordinator
    @EnvironmentObject private var playback: PlaybackController
    @ObservedObject private var preferences = LyricsPreferences.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var following = true
    @State private var userScrolling = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Lyrics").font(.headline)
            switch lyrics.state {
            case .idle:
                Text("Lyrics will appear when the song is ready.").foregroundStyle(.secondary)
            case .loading:
                ProgressView("Finding lyrics…").frame(maxWidth: .infinity, minHeight: 80)
            case .loaded(let value):
                lyricsScroll(value)
            case .instrumental:
                status("Instrumental", symbol: "music.note", detail: "This recording has no lyrics.")
            case .unavailable:
                status("No lyrics found", symbol: "quote.bubble", detail: preferences.lookUpOnline
                       ? "Lyrics may be unavailable for this song. Online lookup needs a title in the song’s metadata."
                       : "No lyrics were found in the song file or a matching lyrics file in the same folder. Online lookup is off.")
            case .failed:
                status("Lyrics unavailable", symbol: "wifi.exclamationmark", detail: "The lyrics server couldn’t be reached. Try again later.")
                Button("Try Again") { lyrics.retry() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: lyrics.state) { _, _ in
            following = true
            userScrolling = false
        }
    }

    private func status(_ title: LocalizedStringKey, symbol: String, detail: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: symbol).font(.subheadline.weight(.semibold))
            Text(detail).font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private func lyricsScroll(_ value: TrackLyrics) -> some View {
        let activeID = value.activeLine(at: playback.elapsed)?.id
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: value.isSynced ? 18 : 10) {
                    Color.clear.frame(height: 0).id(-1).accessibilityHidden(true)
                    ForEach(value.lines) { line in
                        let isActive = activeID == line.id && !line.text.isEmpty
                        lyricLine(line)
                            .font(value.isSynced ? .title3.weight(isActive ? .bold : .medium) : .body)
                            .foregroundStyle(!value.isSynced || isActive ? Color.primary : Color.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityAddTraits(isActive ? [.isSelected] : [])
                            .id(line.id)
                    }
                    Text("Lyrics · \(value.source)").font(.caption).foregroundStyle(.secondary).padding(.top, 12)
                }
                .padding(16)
            }
            .frame(maxHeight: .infinity)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            .onChange(of: activeID, initial: true) { _, id in
                guard value.isSynced, following, !userScrolling, !voiceOver else { return }
                scroll(proxy, to: id)
            }
            .onScrollPhaseChange { oldPhase, phase in
                guard value.isSynced else { return }
                if phase == .interacting {
                    following = false
                    userScrolling = true
                } else if phase == .tracking {
                    userScrolling = true
                } else if phase == .idle {
                    userScrolling = false
                    // A tap/hold with no drag may have crossed a line boundary.
                    if oldPhase == .tracking && following && !voiceOver { scroll(proxy, to: activeID) }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if value.isSynced && (!following || voiceOver) {
                    Button("Back to Now", systemImage: "arrow.down.to.line") {
                        following = true
                        scroll(proxy, to: activeID, animated: !voiceOver)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(8)
                }
            }
        }
    }

    private func scroll(_ proxy: ScrollViewProxy, to id: Int?, animated: Bool = true) {
        withAnimation(animated && !reduceMotion ? .easeInOut(duration: 0.28) : nil) {
            proxy.scrollTo(id ?? -1, anchor: id == nil ? .top : .center)
        }
    }

    @ViewBuilder private func lyricLine(_ line: LyricLine) -> some View {
        if line.text.isEmpty {
            Color.clear.frame(height: 12).accessibilityHidden(true)
        } else if let time = line.time, playback.seekable, playback.phase == .ready {
            Button { playback.seek(to: time, exact: true); following = !voiceOver } label: {
                Text(verbatim: line.text)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Seek to \(PlaybackText.time(time))")
        } else {
            Text(verbatim: line.text).textSelection(.enabled)
        }
    }
}

/// Present from Now Playing's More > Lyrics command.
struct LyricsSheet: View {
    @ObservedObject var lyrics: LyricsCoordinator
    @EnvironmentObject private var playback: PlaybackController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            // The panel scrolls the lyrics itself; no scroll view around it.
            VStack(alignment: .leading, spacing: 16) {
                Text(playback.title).font(.title2.weight(.semibold)).lineLimit(2)
                LyricsPanel(lyrics: lyrics).id(playback.current?.id)
            }
            .padding(20)
            .frame(maxHeight: .infinity, alignment: .top)
            .navigationTitle("Lyrics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.large])
        // Lyrics belong to the playing audio; close when it stops or the queue reaches a video.
        .onChange(of: playback.isActive && !playback.hasVideo) { _, available in
            if !available { dismiss() }
        }
    }
}
