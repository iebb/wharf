import SwiftUI

extension TransferPlan {
    func usesCopyDestination(sending: Bool) -> Bool {
        action == "copy" && intent != .download && !googleDrivePDF && !sending
    }

    /// Only a draft supplied by the selected row can offer this alternative.
    /// Never look up a song by display name or by the folder being browsed.
    @MainActor func copyPlaylistTrack(in model: AppModel, sending: Bool) -> LocalPlaylistTrack? {
        guard usesCopyDestination(sending: sending), additionalNames.isEmpty,
              retryJob == nil, retryDirectory == nil, retryName == nil,
              let track = playlistTrack, track.canStartPlaylistDraft(in: model),
              let file = track.draftFile(in: model), file.location == source,
              file.directory.utf8.elementsEqual(sourceDirectory.utf8), file.name.utf8.elementsEqual(name.utf8) else { return nil }
        if track.isTelegram {
            guard let path = sourcePaths[name], path == file.telegramSource else { return nil }
        } else if sourcePaths[name] != nil { return nil }
        return track
    }
}

/// The current folder is the heading, not another link in its own path.
/// A place at its top level is named by the place, never “Root”.
struct CopyDestinationPath {
    struct Folder: Identifiable, Equatable {
        let name: String
        let directory: String
        var id: String { directory }
    }

    let parents: [Folder]
    let current: Folder

    init(location: String, directory: String) {
        var parents: [Folder] = []
        var folder = Folder(name: location, directory: "")
        for component in directory.split(separator: "/") {
            parents.append(folder)
            let name = String(component)
            folder = Folder(name: name, directory: folder.directory.isEmpty ? name : folder.directory + "/" + name)
        }
        self.parents = parents
        current = folder
    }
}

struct CopyDestinationBreadcrumbs: View {
    let path: CopyDestinationPath
    let chooseLocation: () -> Void
    let openFolder: (String) -> Void
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        // Keep both exits visible. Collapse only the intervening folders;
        // the immediate parent's name can still wrap on a narrow sheet.
        ViewThatFits(in: .horizontal) {
            trail(collapsed: false).fixedSize(horizontal: true, vertical: false)
            trail(collapsed: true)
        }
        .multilineTextAlignment(.leading)
        .foregroundStyle(WharfColor.accent)
        .buttonStyle(.plain)
        .font(.subheadline.weight(.medium))
    }

    private func trail(collapsed: Bool) -> some View {
        let layout = collapsed && textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 8))
        return layout {
            Button(action: chooseLocation) {
                Text("Locations").fixedSize().frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityHint("Choose Another Location")
            .accessibilityIdentifier("copy-choose-location")

            if !path.parents.isEmpty {
                HStack(spacing: 8) {
                    if collapsed && path.parents.count > 1 {
                        separator
                        Text(verbatim: "…").foregroundStyle(WharfColor.mutedForeground).accessibilityHidden(true)
                    }
                    ForEach(collapsed ? path.parents.suffix(1) : path.parents[...]) { folder in
                        separator
                        Button { openFolder(folder.directory) } label: {
                            Text(verbatim: folder.name)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(minWidth: 44, minHeight: 44, alignment: .leading).contentShape(Rectangle())
                        }
                        .accessibilityLabel("Back to \(folder.name)")
                        .accessibilityIdentifier("copy-up", isEnabled: folder == path.parents.last)
                    }
                }
            }
        }
    }

    private var separator: some View {
        Image(systemName: "chevron.forward").font(.caption2.weight(.semibold))
            .foregroundStyle(WharfColor.mutedForeground).accessibilityHidden(true)
    }
}

struct CopyDivider: View {
    @Environment(\.displayScale) private var scale
    private static let rule = WharfColor.dynamic(light: 0xD9D9DF, dark: 0x434347)

    var body: some View {
        Rectangle().fill(Self.rule)
            .frame(height: 1 / scale).allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct CopySourceSummary: View {
    let files: [TransferPlan.File]
    let offersPlaylist: Bool
    let showingPlaylist: Bool
    let addToPlaylist: @MainActor () -> Void
    @Environment(\.dynamicTypeSize) private var textSize
    @AccessibilityFocusState private var playlistFocused: Bool

    private var singleFile: TransferPlan.File? { files.count == 1 ? files.first : nil }

    /// File type is used for the decorative symbol only, never eligibility.
    private var symbol: String {
        guard let file = singleFile else { return "square.stack" }
        switch ViewerRouter.route(for: file.name) {
        case .audio: return "music.note"
        case .image: return "photo"
        case .video: return "film"
        case .quickLook, .editor: return "doc.text"
        case .unsupported: return "doc"
        }
    }

    var body: some View {
        let layout = textSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        layout {
            Image(systemName: symbol).font(.system(size: 24))
                .foregroundStyle(WharfColor.accent)
                .frame(width: 48, height: 48)
                .background(WharfColor.dynamic(light: 0xE9F2FF, dark: 0x213751),
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                Group {
                    if let file = singleFile { Text(verbatim: file.name) }
                    else { Text("\(files.count) files") }
                }
                .font(.headline).foregroundStyle(Color.primary)
                .accessibilityIdentifier("copy-source")
                if let file = singleFile, file.suggestedName != file.name {
                    Text("Save as “\(file.suggestedName)”.")
                        .font(.subheadline).foregroundStyle(WharfColor.mutedForeground).padding(.top, 4)
                }
                if offersPlaylist {
                    Button("Add to Local Playlist", systemImage: "text.badge.plus") { addToPlaylist() }
                        .labelStyle(PlaylistLabel()).buttonStyle(.wharfRowAction)
                        .accessibilityLabel("Add to Local Playlist")
                        .accessibilityHint("Choose or create a playlist for this track.")
                        .accessibilityIdentifier("copy-playlist-add")
                        .accessibilityFocused($playlistFocused)
                        .onChange(of: showingPlaylist) { _, presented in
                            if !presented { playlistFocused = true }
                        }
                }
            }
            .frame(maxWidth: .infinity, minHeight: offersPlaylist ? nil : 48, alignment: .leading)
            .multilineTextAlignment(.leading).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .contain)
        .privacySensitive()
    }

    private struct PlaylistLabel: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                configuration.icon.accessibilityHidden(true)
                configuration.title
            }
            .font(.body.weight(.medium))
            .foregroundStyle(PlaylistStyle.accent)
        }
    }
}

struct CopyEmptyFolder: View {
    let availableHeight: CGFloat

    var body: some View {
        VStack(spacing: 10) {
            if availableHeight >= 132 {
                Image(systemName: "folder").font(.system(size: 42)).accessibilityHidden(true)
            }
            Text("No subfolders here.").font(.subheadline).multilineTextAlignment(.center)
                .accessibilityIdentifier("copy-empty")
        }
        .foregroundStyle(WharfColor.mutedForeground)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, minHeight: max(0, availableHeight))
    }
}
