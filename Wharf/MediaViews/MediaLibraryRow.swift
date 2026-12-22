import SwiftUI
import UIKit

/// The history store owns the seekability, near-start and completion rules.
/// Never infer a resume target from an elapsed time on its own.
struct MediaLibraryProgress: Equatable {
    let played: Double
    let remaining: Double
    let fraction: Double

    init?(resumeAt: Double?, duration: Double?) {
        guard let resumeAt, let duration, resumeAt.isFinite, duration.isFinite,
              resumeAt > 0, duration > resumeAt else { return nil }
        played = resumeAt
        remaining = duration - resumeAt
        fraction = resumeAt / duration
    }

    var playedText: Text { Text("\(PlaybackText.time(played)) played") }
    var remainingText: Text { Text("\(PlaybackText.time(remaining)) left") }
    var text: Text { Text("\(PlaybackText.time(played)) played · \(PlaybackText.time(remaining)) left") }

    var spoken: String {
        guard let elapsed = MediaText.spokenDuration(played), let left = MediaText.spokenDuration(remaining) else { return "" }
        return String(localized: "\(elapsed) played. \(left) left.")
    }
}

extension MediaHistoryEntry {
    var libraryProgress: MediaLibraryProgress? {
        guard kind == .videos else { return nil }
        return MediaLibraryProgress(resumeAt: resumeAt, duration: duration)
    }
}

struct MediaLibraryRow: View {
    let library: MediaLibrary
    let entry: MediaHistoryEntry
    let source: String?
    let featured: Bool
    let layout: MediaLibraryLayout
    let leadPreview: MediaLibraryArtwork.Preview?
    let focus: AccessibilityFocusState<UUID?>.Binding
    let optionsFocus: AccessibilityFocusState<UUID?>.Binding
    @Binding var playlistRequest: PlaylistTrackRequest?
    let play: (_ startOver: Bool) -> Void
    let remove: () -> Void

    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.displayScale) private var scale
    @State private var preview: MediaLibraryArtwork.Preview?
    private var large: Bool { type.isAccessibilitySize }
    private var title: String {
        let name = entry.file.name
        guard library == .music else { return name }
        return MusicTitle.display(metadata: entry.title == name ? nil : AudioTags.cleaned(entry.title), filename: name)
    }
    private var artist: String? { library == .music ? AudioTags.cleaned(entry.artist) : nil }
    private var progress: MediaLibraryProgress? { entry.libraryProgress }
    private var image: UIImage? {
        let current = leadPreview ?? preview
        return current?.id == entry.id ? current?.image : nil
    }
    private var poster: UIImage? {
        guard featured, !large, let image else { return nil }
        let pixels = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        return layout.fitsPoster(pixels: pixels, scale: scale) ? image : nil
    }

    var body: some View {
        Group {
            if featured, let progress {
                continueWatching(progress)
            } else {
                HStack(alignment: featured ? .bottom : (large ? .top : .center), spacing: 4) {
                    playButton {
                        if library == .music { song }
                        else { compactVideo }
                    }
                    options
                }
                .padding(.top, featured ? 20 : 0)
                .padding(.bottom, featured ? 24 : 0)
            }
        }
        .listRowInsets(EdgeInsets(top: 0, leading: layout.inset, bottom: 0, trailing: layout.inset))
        // The Playlists shortcut below Last Played owns its full-width rule.
        .listRowSeparator(.hidden, edges: library == .music && featured ? .all : .top)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) { actions }
        .task(id: entry.id) {
            guard leadPreview == nil, preview?.id != entry.id else { return }
            let result = await MediaLibraryArtwork.preview(for: entry, featured: featured)
            if !Task.isCancelled { preview = result }
        }
    }

    private func playButton<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Button { play(false) } label: {
            content()
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Keep the native button (and its activation) rather than replacing it
        // with an untyped element when simplifying the artwork and text label.
        .accessibilityLabel(accessibleTitle)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("history-\(library.rawValue)-play-\(entry.id.uuidString)")
        .accessibilityValue(Text(verbatim: spokenDetail))
        .accessibilityHint(playHint)
        .accessibilityFocused(focus, equals: entry.id)
        .accessibilityActions {
            playlistActions
            actions
        }
    }

    @ViewBuilder private var playlistActions: some View {
        if library == .music, let track = LocalPlaylistTrack(history: entry) {
            PlaylistTrackActions(title: track.title) { destination in
                playlistRequest = PlaylistTrackRequest(destination: destination, track: track)
            }
        }
    }

    private var options: some View {
        Menu {
            playlistActions
            actions
        } label: {
            Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(Text(library.options))
        .accessibilityIdentifier("history-\(library.rawValue)-options-\(entry.id.uuidString)")
        .accessibilityFocused(optionsFocus, equals: entry.id)
        .accessibilityValue(Text(verbatim: [title, source].compactMap { $0 }.joined(separator: ", ")))
    }

    @ViewBuilder
    private var actions: some View {
        if progress != nil {
            Button("Start Over", systemImage: "arrow.counterclockwise") { play(true) }
                .accessibilityHint("Plays this video from the beginning.")
        }
        Button("Remove from History", systemImage: "minus.circle", role: .destructive, action: remove)
            .accessibilityHint(removeHint)
    }

    // MARK: Music

    @ViewBuilder
    private var song: some View {
        if featured {
            let stack = large || type >= .xxLarge || layout.contentWidth < 316
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(spacing: 18))
            stack {
                MusicSleeve(image: image, side: layout.sleeve, radius: layout.wide ? 18 : 15)
                    .shadow(color: .black.opacity(0.12), radius: 12, y: 5)
                VStack(alignment: .leading, spacing: 0) {
                    Text("Last Played").font(.subheadline.weight(.medium)).foregroundStyle(WharfColor.mutedForeground)
                        .padding(.bottom, 6)
                    songLabels
                    Label("Play", systemImage: "play.fill")
                        .font(.headline).foregroundStyle(WharfColor.accent)
                        .padding(.top, 14)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        } else if large || layout.contentWidth < 280 {
            VStack(alignment: .leading, spacing: 8) {
                MusicSleeve(image: image, side: 52, radius: 9)
                songLabels
                duration
            }
            .padding(.vertical, 8)
        } else {
            TrackRow(filename: entry.file.name,
                     details: MediaDetails(duration: entry.duration, title: title, artist: artist, album: source),
                     active: nil, telegram: nil, artwork: image, grouped: false, columns: false, albumArtist: nil,
                     hasLinkedLyrics: false, nowPlaying: false, playing: false, buffering: false, selecting: false, selected: false)
        }
    }

    private var songLabels: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title).font(featured ? .title2.bold() : .body.weight(.semibold))
                .foregroundStyle(Color.primary).lineLimit(large ? nil : 2)
            if let artist { Text(verbatim: artist) }
            if let source { Text(verbatim: source) }
        }
        .lineLimit(large ? nil : 2)
        .font(featured ? .subheadline : .footnote)
        .foregroundStyle(WharfColor.mutedForeground)
    }

    // MARK: Videos

    @ViewBuilder
    private func continueWatching(_ progress: MediaLibraryProgress) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let poster {
                playButton { MediaLibraryPoster(image: poster, progress: progress, wide: layout.wide) }
                    .padding(.horizontal, layout.wide ? 0 : -layout.inset)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        videoName.fixedSize().accessibilityHidden(true)
                        Spacer(minLength: 0)
                        restartControls.fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        videoName.accessibilityHidden(true)
                        restartControls
                    }
                }
                .padding(.top, 12)
            } else {
                playButton { compactVideo }
                restartControls.frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.bottom, 12)
    }

    private var restartControls: some View {
        HStack(spacing: 8) {
            Button { play(true) } label: {
                Text("Start Over").font(.subheadline.weight(.semibold))
                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Start Over, \(title)"))
            .accessibilityIdentifier("history-videos-start-over-\(entry.id.uuidString)")
            .accessibilityValue(Text(verbatim: source ?? ""))
            .accessibilityHint("Plays this video from the beginning.")
            options
        }
    }

    private var compactVideo: some View {
        let stacked = large || type >= .xxLarge || layout.contentWidth < 290
        let stack = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        return stack {
            MediaLibraryFilmTile(image: image, progress: progress, width: layout.tile)
            VStack(alignment: .leading, spacing: 4) {
                videoName
                if let progress {
                    ViewThatFits(in: .horizontal) {
                        progress.text.fixedSize()
                        VStack(alignment: .leading, spacing: 2) {
                            progress.playedText
                            progress.remainingText
                        }
                    }
                    .font(.footnote.monospacedDigit()).foregroundStyle(WharfColor.mutedForeground)
                } else if stacked {
                    duration
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            if !stacked && progress == nil { duration }
        }
        .padding(.vertical, featured ? 4 : 12)
        .frame(minHeight: 89)
    }

    private var videoName: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: title).font(featured ? .title2.weight(.semibold) : .body)
                .lineLimit(large ? nil : 2).truncationMode(.middle)
            if let source {
                Text(verbatim: source).font(featured ? .subheadline : .footnote)
                    .foregroundStyle(WharfColor.mutedForeground)
                    .lineLimit(large ? nil : 2).truncationMode(.middle)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var duration: some View {
        if let text = MediaText.duration(entry.duration) {
            Text(verbatim: text).font(.footnote.monospacedDigit())
                .foregroundStyle(WharfColor.mutedForeground).fixedSize()
        }
    }

    private var accessibleTitle: Text {
        if library == .music { return Text("Play \(title)") }
        if progress != nil { return Text(verbatim: title) }
        return Text("\(title), video")
    }

    private var spokenDetail: String {
        let last = featured && library == .music ? String(localized: "Last Played") : nil
        let time = progress?.spoken ?? MediaText.spokenDuration(entry.duration)
        return [last, artist, source, time].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private var playHint: Text {
        if library == .music { return Text(verbatim: "") }
        return progress == nil ? Text("Plays from the beginning.") : Text("Resumes where you left off.")
    }

    private var removeHint: Text {
        if library == .music { return Text("Removes this track from your history, not your files or cache.") }
        return progress == nil ? Text("The file stays where it is.") : Text("Forgets where you stopped. The file stays where it is.")
    }
}
