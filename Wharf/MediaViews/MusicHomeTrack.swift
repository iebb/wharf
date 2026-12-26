import SwiftUI
import UIKit

struct MusicHomeTrack: View {
    let song: MusicHomeSong
    let shelf: Bool
    let single: Bool
    let width: CGFloat
    let focus: AccessibilityFocusState<UUID?>.Binding
    let optionsFocus: AccessibilityFocusState<UUID?>.Binding
    @Binding var playlistRequest: PlaylistTrackRequest?
    let play: () -> Void
    let remove: () -> Void
    @Environment(\.dynamicTypeSize) private var type
    @ScaledMetric(relativeTo: .callout) private var singleTitle: CGFloat = 19
    @State private var preview: MediaLibraryArtwork.Preview?

    private var stacked: Bool { type.isAccessibilitySize || width < 245 }
    private var prefix: String { song.history == nil ? "cached-music" : "history-music" }
    private var image: UIImage? {
        // Read the current snapshot even when the cache row's ID did not
        // change. A cover can arrive after that copy became playable.
        if song.history == nil { return song.thumbnail.flatMap { UIImage(data: $0) } }
        return preview?.id == song.id ? preview?.image : nil
    }

    var body: some View {
        Group {
            if shelf {
                // Overlay the menu on the reserved part of the label block,
                // never over the sleeve or inside the play button's label.
                playButton {
                    VStack(spacing: 9) {
                        sleeve(side: width, radius: single ? 16 : 12)
                        labels(inlineDuration: song.history == nil)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.trailing, 44)
                    }
                }
                .overlay(alignment: .trailing) {
                    options.frame(maxHeight: .infinity).padding(.top, width + 9)
                }
            } else {
                HStack(spacing: 0) {
                    playButton {
                        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                                             : AnyLayout(HStackLayout(spacing: 12))
                        layout {
                            sleeve(side: 52, radius: 8)
                            listLabels
                        }
                        .padding(.vertical, 9)
                    }
                    options
                }
                .frame(minHeight: 70)
            }
        }
        .accessibilityElement(children: .contain)
        .task(id: shelf) {
            guard let entry = song.history else { return }
            let result = await MediaLibraryArtwork.preview(for: entry, featured: shelf)
            if !Task.isCancelled { preview = result }
        }
    }

    private func sleeve(side: CGFloat, radius: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return shape.fill(MusicHomeColor.fill)
            .frame(width: side, height: side)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "music.note").font(.system(size: side / 3, weight: .medium))
                        .foregroundStyle(MusicHomeColor.detail)
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(MusicHomeColor.detail.opacity(0.25), lineWidth: 0.5))
            .accessibilityHidden(true)
    }

    private func labels(inlineDuration: Bool) -> some View {
        VStack(alignment: .leading, spacing: shelf ? 1 : 2) {
            Text(verbatim: song.title)
                .font(shelf && single ? .system(size: singleTitle, weight: .semibold) : .callout.weight(.semibold))
                .foregroundStyle(MusicHomeColor.text)
            if let artist = song.artist {
                Text(verbatim: artist).font(shelf && single ? .callout : .subheadline)
            }
            // Cached copies with identical metadata can differ only in length.
            if inlineDuration, let time = MediaText.duration(song.seconds) {
                Text(verbatim: time).font(.footnote.monospacedDigit())
            }
            if let distinction = song.distinction {
                Text(verbatim: distinction).font(.footnote)
            }
        }
        .foregroundStyle(MusicHomeColor.detail)
        .lineLimit(type.isAccessibilitySize ? nil : 2)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var listLabels: some View {
        ViewThatFits(in: .horizontal) {
            if !stacked, let time = MediaText.duration(song.seconds) {
                HStack(spacing: 6) {
                    labels(inlineDuration: false).fixedSize()
                    Spacer(minLength: 0)
                    Text(verbatim: time).font(.footnote.monospacedDigit())
                        .foregroundStyle(MusicHomeColor.detail).fixedSize()
                }
            }
            labels(inlineDuration: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func playButton<Content: View>(@ViewBuilder label: () -> Content) -> some View {
        Button(action: play) {
            label()
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play \(song.title)")
        .accessibilityValue(Text(verbatim: song.spokenDetail))
        .accessibilityHint(song.history == nil ? Text("Plays the cached copy offline.") : Text(""))
        .accessibilityIdentifier("\(prefix)-play-\(song.id.uuidString)")
        .accessibilityFocused(focus, equals: song.id)
        .accessibilityActions { actions }
    }

    private var options: some View {
        Menu { actions } label: {
            Image(systemName: "ellipsis").font(.body.weight(.semibold))
                .foregroundStyle(MusicHomeColor.detail)
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Options for \(song.title)")
        .accessibilityValue(Text(verbatim: song.spokenDetail))
        .accessibilityIdentifier("\(prefix)-options-\(song.id.uuidString)")
        .accessibilityFocused(optionsFocus, equals: song.id)
    }

    @ViewBuilder private var actions: some View {
        if let entry = song.history {
            if let track = LocalPlaylistTrack(history: entry) {
                PlaylistTrackActions(title: track.title) { destination in
                    playlistRequest = PlaylistTrackRequest(destination: destination, track: track)
                }
            }
            Button("Remove from History", systemImage: "minus.circle", role: .destructive, action: remove)
                .accessibilityHint("Removes this track from your history, not your files or cache.")
        } else {
            Button("Remove from Cache", systemImage: "trash", role: .destructive, action: remove)
                .accessibilityValue(Text(verbatim: song.title))
        }
    }
}

struct MusicHomeHeader: View {
    let title: LocalizedStringKey
    let batch: [MediaHistoryEntry]?
    let play: ([MediaHistoryEntry]) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                heading.fixedSize()
                Spacer(minLength: 0)
                controls
            }
            VStack(alignment: .leading, spacing: 6) {
                heading.fixedSize(horizontal: false, vertical: true)
                controls
            }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }

    private var heading: some View {
        Text(title).font(.title2.bold()).foregroundStyle(MusicHomeColor.text)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var controls: some View {
        if let batch {
            HStack(spacing: 3) {
                action("Play All", icon: "play.fill", size: 17) { play(batch) }
                action("Shuffle", icon: "shuffle", size: 19) { play(batch.shuffled()) }
            }
        }
    }

    private func action(_ title: LocalizedStringKey, icon: String, size: CGFloat,
                        perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            Image(systemName: icon).font(.system(size: size, weight: .semibold))
                .foregroundStyle(MusicHomeColor.blue)
                .frame(width: 35, height: 35)
                .background(MusicHomeColor.quiet, in: Circle())
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
    }
}
