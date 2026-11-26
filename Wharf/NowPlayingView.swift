import SwiftUI

/// Adapted from Telisten 78b7506 LyricsPanel (Copyright (c) 2026 Kitta
/// Ltd, BSD-3-Clause; full license in LyricsService.swift).
/// Embedded in Wharf's existing NowPlayingView, preserving its transport.
struct LyricsPanel: View {
    @ObservedObject var lyrics: LyricsCoordinator
    @EnvironmentObject private var playback: PlaybackController
    @ObservedObject private var preferences = LyricsPreferences.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var following = true
    @State private var resumeTask: Task<Void, Never>?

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
        .onChange(of: playback.current?.id) { _, _ in resumeFollowing() }
        .onChange(of: lyrics.state) { _, _ in resumeFollowing() }
        .onDisappear { resumeTask?.cancel(); resumeTask = nil }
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
        let activeID = value.lines.last(where: { ($0.time ?? .infinity) <= playback.elapsed })?.id
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: value.isSynced ? 18 : 10) {
                    ForEach(value.lines) { line in
                        lyricLine(line)
                            .font(value.isSynced ? .title3.weight(.semibold) : .body)
                            .foregroundStyle(!value.isSynced || activeID == line.id ? Color.primary : Color.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(line.id)
                    }
                    Text("Lyrics · \(value.source)").font(.caption).foregroundStyle(.secondary).padding(.top, 12)
                }
                .padding(16)
            }
            .frame(maxHeight: .infinity)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            .onChange(of: activeID, initial: true) { _, id in
                guard following, let id else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.28)) { proxy.scrollTo(id, anchor: .center) }
            }
            .onChange(of: following) { _, nowFollowing in
                guard nowFollowing, let activeID else { return }
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.28)) { proxy.scrollTo(activeID, anchor: .center) }
            }
            .onScrollPhaseChange { old, phase in
                guard value.isSynced else { return }
                if phase == .interacting || phase == .tracking {
                    resumeTask?.cancel()
                    following = false
                } else if phase == .idle, old != .idle, !following {
                    resumeTask?.cancel()
                    resumeTask = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(4))
                        guard !Task.isCancelled else { return }
                        following = true
                    }
                }
            }
            .overlay(alignment: .bottom) {
                if value.isSynced && !following {
                    Button("Back to Now", systemImage: "arrow.down.to.line") { resumeFollowing() }
                        .buttonStyle(.borderedProminent)
                        .padding(8)
                }
            }
        }
    }

    @ViewBuilder private func lyricLine(_ line: LyricLine) -> some View {
        if let time = line.time {
            Button { playback.seek(to: time); resumeFollowing() } label: {
                Text(line.text.isEmpty ? " " : line.text)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!playback.seekable)
            .accessibilityHint("Seek to \(PlaybackText.time(time))")
        } else {
            Text(line.text).textSelection(.enabled)
        }
    }

    private func resumeFollowing() {
        resumeTask?.cancel()
        resumeTask = nil
        following = true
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
                LyricsPanel(lyrics: lyrics)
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
