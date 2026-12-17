import SwiftUI
import UIKit

/// Read-only, existing thumbnails only. Neither a cache miss nor a small
/// picture may trigger the folder loader, file access or a new frame request.
enum MediaLibraryArtwork {
    struct Preview: Sendable {
        let id: UUID
        let image: UIImage?
    }

    static func key(file: FileRef, library: MediaLibrary) -> String? {
        guard file.location == .local, file.handle == nil,
              let size = file.size, size > 0, let modified = file.modTime, !modified.isEmpty else { return nil }
        if library == .music { return file.musicCacheKey }
        // Legacy folder-relative video keys are ambiguous across folders.
        // Only accept an exact, directory-qualified local match.
        guard !file.directory.isEmpty else { return nil }
        return MediaDetailsCache.key(location: file.location, path: file.path, size: size, modTime: modified)
    }

    @concurrent
    static func encodeSleeve(_ image: UIImage) async -> Data? {
        guard let source = image.cgImage, max(source.width, source.height) <= MusicArtwork.playerPixels,
              !Task.isCancelled, let data = ThumbnailRendering.jpeg(source, orientation: nil),
              data.count <= MusicArtwork.inputLimit else { return nil }
        return data
    }

    @concurrent
    static func saveSleeve(_ data: Data, key: String, generation: UUID, cache: MediaDetailsCache = .shared) async {
        cache.storeMusic(MediaRecord(details: MediaDetails(), thumbnail: data), for: key) {
            !Task.isCancelled && generation == cache.musicGeneration
        }
    }

    @concurrent
    static func preview(for entry: MediaHistoryEntry, featured: Bool, cache: MediaDetailsCache = .shared) async -> Preview {
        let library: MediaLibrary = entry.kind == .music ? .music : .videos
        let pixels = library == .music ? (featured ? 516 : 156) : (featured ? 1536 : 456)
        let lookup = library == .music ? entry.sleeveKey : key(file: entry.file, library: library)
        guard !Task.isCancelled, let lookup, let generation = cache.musicGeneration,
              let data = cache.record(for: lookup, touch: false)?.thumbnail,
              !Task.isCancelled, let bounded = MusicArtwork.thumbnail(data, pixels: pixels),
              generation == cache.musicGeneration else {
            return Preview(id: entry.id, image: nil)
        }
        return Preview(id: entry.id, image: UIImage(data: bounded)?.preparingForDisplay())
    }
}

struct MediaLibraryFilmTile: View {
    let image: UIImage?
    let progress: MediaLibraryProgress?
    let width: CGFloat
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        VStack(spacing: 4) {
            MediaColor.placeholder
                .aspectRatio(CGFloat(16) / 9, contentMode: .fit)
                .overlay {
                    if let image, image.size.width * image.scale >= width, image.size.height * image.scale >= width * 9 / 16 {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else if progress == nil {
                        Image(systemName: "film.fill").font(.system(size: 22)).foregroundStyle(WharfColor.mutedForeground)
                    }
                }
                .overlay {
                    if progress != nil {
                        // The thumbnail and title are one native resume button.
                        // This cue is decorative; Start Over remains a sibling.
                        Image(systemName: "play.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 32, height: 32)
                            .background(.black.opacity(reduceTransparency || contrast == .increased ? 1 : 0.65), in: Circle())
                            .allowsHitTesting(false)
                    }
                }
                .clipShape(shape)
                .imageEdge(shape)
            if let progress {
                MediaLibraryProgressBar(progress: progress, onImage: false)
            }
        }
        .frame(width: width)
        .accessibilityHidden(true)
    }
}

struct MediaLibraryPoster: View {
    let image: UIImage
    let progress: MediaLibraryProgress
    let wide: Bool
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var type
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let below = type >= .xLarge || contrast == .increased
        VStack(alignment: .leading, spacing: 8) {
            Color.black
                .aspectRatio(CGFloat(16) / 9, contentMode: .fit)
                .overlay { Image(uiImage: image).resizable().scaledToFill() }
                .overlay {
                    Image(systemName: "play.fill")
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 62, height: 62)
                        .background(.black.opacity(reduceTransparency || contrast == .increased ? 1 : 0.6), in: Circle())
                }
                .overlay(alignment: .bottom) {
                    VStack(spacing: 0) {
                        if !below { times.foregroundStyle(.white).padding(.vertical, 9) }
                        MediaLibraryProgressBar(progress: progress, onImage: true)
                    }
                    .background(.black.opacity(reduceTransparency ? 1 : 0.74))
                }
                .clipShape(RoundedRectangle(cornerRadius: wide ? 14 : 0, style: .continuous))
            if below { times.foregroundStyle(WharfColor.mutedForeground) }
        }
        .accessibilityHidden(true)
    }

    private var times: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            progress.playedText
            Spacer(minLength: 0)
            progress.remainingText
        }
        .padding(.horizontal, 20)
        .font(.footnote.weight(.semibold).monospacedDigit())
    }
}

private struct MediaLibraryProgressBar: View {
    let progress: MediaLibraryProgress
    let onImage: Bool

    var body: some View {
        Rectangle().fill(onImage ? Color.white.opacity(0.44) : Color(.tertiarySystemFill))
            .overlay {
                Rectangle().fill(onImage ? .white : WharfColor.accent)
                    .scaleEffect(x: progress.fraction, y: 1, anchor: .leading)
            }
            .frame(height: 3)
            .accessibilityHidden(true)
    }
}
