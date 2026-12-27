import PhotosUI
import SwiftUI
import UIKit

/// Which row of Change Icon is selected. One checkmark for the sheet.
enum IconSelection: Equatable {
    case automatic, photo, symbol
}

/// Keep the last good preview while a replacement loads. Only Done publishes a choice.
@MainActor @Observable
final class IconDraft {
    private let existing: IconChoice
    private var pendingPhoto: (id: UUID, task: Task<Void, Never>)?
    private(set) var selection: IconSelection
    private(set) var photo: Data?
    private(set) var symbol: SymbolIcon
    let colors: [UInt32]
    var photoError = false

    init(kind: PlaceKind, existing: IconChoice) {
        self.existing = existing
        selection = existing.photo != nil ? .photo : (existing.symbol != nil ? .symbol : .automatic)
        photo = existing.photo
        let name = [.smb, .sftp, .ftp, .s3].contains(kind) ? "server.rack" : (kind == .webdav ? "globe" : "folder.fill")
        let initial = existing.symbol ?? SymbolIcon(symbol: name, hex: kind.hex)
        symbol = initial
        // Keep both the place's fill and any saved colour available after switching swatches.
        var palette = IconSymbols.colors
        for hex in [kind.hex, initial.hex] where !palette.contains(hex) { palette.append(hex) }
        colors = palette
    }

    var isLoadingPhoto: Bool { pendingPhoto != nil }

    var choiceForDone: IconChoice? {
        guard !isLoadingPhoto else { return nil }
        var choice = existing
        choice.photo = selection == .photo ? photo : nil
        choice.symbol = selection == .symbol ? symbol : nil
        return choice
    }

    func selectDefault() {
        cancelPhoto()
        selection = .automatic
    }

    func selectSymbol(name: String? = nil, hex: UInt32? = nil) {
        cancelPhoto()
        if let name { symbol.symbol = name }
        if let hex { symbol.hex = hex }
        selection = .symbol
    }

    func isSelectedColor(_ hex: UInt32) -> Bool { selection == .symbol && symbol.hex == hex }

    func cancelPhoto() {
        pendingPhoto?.task.cancel()
        pendingPhoto = nil
        photoError = false
    }

    @discardableResult
    func loadPhoto(_ load: @escaping @MainActor () async throws -> Data?) -> Task<Void, Never> {
        cancelPhoto()
        let id = UUID()
        let task = Task { [weak self] in
            let stored: Data?
            do {
                try Task.checkCancellation()
                stored = try await load()
            } catch is CancellationError {
                if self?.pendingPhoto?.id == id { self?.pendingPhoto = nil }
                return
            } catch { stored = nil }

            // A provider can still return a photo or throw after a later choice cancelled this task.
            guard let self, self.pendingPhoto?.id == id else { return }
            self.pendingPhoto = nil
            guard !Task.isCancelled else { return }
            guard let stored else { self.photoError = true; return }
            self.photo = stored
            self.selection = .photo
        }
        pendingPhoto = (id, task)
        return task
    }
}

/// Change Icon (design §10.4). Cancel discards; Done saves.
struct ChangeIconSheet: View {
    let name: String
    let kind: PlaceKind
    /// What Default shows: the account photo, site icon, or the kind square.
    let automatic: PlaceIcon
    let automaticDetail: String?
    let onDone: (IconChoice) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var draft: IconDraft
    @State private var pickerItem: PhotosPickerItem?
    @State private var showPicker = false

    private var selection: IconSelection { draft.selection }
    private var symbol: SymbolIcon { draft.symbol }
    private var photo: Data? { draft.photo }

    init(name: String, kind: PlaceKind, automatic: PlaceIcon, automaticDetail: String?, existing: IconChoice, onDone: @escaping (IconChoice) -> Void) {
        self.name = name
        self.kind = kind
        self.automatic = automatic
        self.automaticDetail = automaticDetail
        self.onDone = onDone
        _draft = State(initialValue: IconDraft(kind: kind, existing: existing))
    }

    private var preview: PlaceIcon {
        switch selection {
        case .automatic: automatic
        case .photo: photo.map { .photo($0) } ?? automatic
        case .symbol: .symbol(symbol)
        }
    }

    private var previewWord: String {
        switch selection {
        case .automatic: String(localized: "Default")
        case .photo: String(localized: "Photo")
        case .symbol: String(localized: "Symbol")
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    VStack(spacing: 10) {
                        PlaceIconView(icon: preview, kind: kind, size: 72)
                            .padding(.top, 18)
                        Text(verbatim: name)
                            .font(.headline)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text(verbatim: String(localized: "Icon, \(name), \(previewWord)")))
                    card { automaticRow; Divider().padding(.leading, 62); photoRow }
                    symbolCard
                    if selection != .automatic {
                        Text(verbatim: deviceFooter)
                            .font(.footnote)
                            .foregroundStyle(WharfColor.mutedForeground)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .background(WharfColor.page.ignoresSafeArea())
            .navigationTitle("Change Icon")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { draft.cancelPhoto(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        guard let choice = draft.choiceForDone else { return }
                        onDone(choice)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(draft.isLoadingPhoto)
                }
            }
            .photosPicker(isPresented: $showPicker, selection: photoSelection, matching: .images)
            .alert("Couldn't Use This Photo", isPresented: $draft.photoError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text("Try a different photo.")
            }
        }
        .presentationDetents([.large])
        .onDisappear { draft.cancelPhoto() }
    }

    private var deviceFooter: String {
        UIDevice.current.userInterfaceIdiom == .pad
            ? String(localized: "Custom icons are saved on this iPad only.")
            : String(localized: "Custom icons are saved on this iPhone only.")
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(spacing: 0) { content() }
            .padding(.vertical, 4)
            .wharfCard()
    }

    private var automaticRow: some View {
        Button { draft.selectDefault() } label: {
            HStack(spacing: 14) {
                PlaceIconView(icon: automatic, kind: kind, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Default").font(.body).foregroundStyle(.primary)
                    if let automaticDetail {
                        Text(verbatim: automaticDetail).font(.footnote).foregroundStyle(WharfColor.mutedForeground)
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    }
                }
                Spacer(minLength: 8)
                if selection == .automatic { Image(systemName: "checkmark").foregroundStyle(WharfColor.accent).fontWeight(.semibold).accessibilityHidden(true) }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection == .automatic ? .isSelected : [])
        .accessibilityIdentifier("icon-default")
    }

    private var photoRow: some View {
        Button { choosePhoto() } label: {
            HStack(spacing: 14) {
                if draft.isLoadingPhoto {
                    ProgressView().frame(width: 32, height: 32).accessibilityHidden(true)
                } else if selection == .photo, let photo, let image = UIImage(data: photo) {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                        .frame(width: 32, height: 32)
                        .clipShape(IconSlot.shape(32))
                        .imageEdge(IconSlot.shape(32))
                } else {
                    Image(systemName: "photo.fill").font(.system(size: 22)).foregroundStyle(WharfColor.accent).frame(width: 32, height: 32)
                }
                if draft.isLoadingPhoto {
                    Text("Loading Photo…").font(.body).foregroundStyle(.primary)
                } else {
                    Text(selection == .photo && photo != nil ? "Photo" : "Choose Photo…")
                        .font(.body)
                        .foregroundStyle(selection == .photo && photo != nil ? Color.primary : WharfColor.accent)
                }
                Spacer(minLength: 8)
                if selection == .photo { Image(systemName: "checkmark").foregroundStyle(WharfColor.accent).fontWeight(.semibold).accessibilityHidden(true) }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 58)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection == .photo ? .isSelected : [])
        .accessibilityIdentifier("icon-photo")
    }

    private var symbolCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Symbol")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(WharfColor.mutedForeground)
                .accessibilityAddTraits(.isHeader)
                .padding(.leading, 4)
            let split = (draft.colors.count + 1) / 2
            ViewThatFits(in: .horizontal) {
                swatchRow(draft.colors[...])
                VStack(alignment: .leading, spacing: 0) {
                    swatchRow(draft.colors.prefix(split))
                    swatchRow(draft.colors.dropFirst(split))
                }
            }
            let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: dynamicTypeSize.isAccessibilitySize ? 4 : 5)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(IconSymbols.all, id: \.self) { name in
                    Button {
                        draft.selectSymbol(name: name)
                    } label: {
                        Image(systemName: name)
                            .font(.system(size: 22, weight: .medium))
                            .frame(maxWidth: .infinity, minHeight: 52)
                            .foregroundStyle(selection == .symbol && symbol.symbol == name ? Color.white : WharfColor.mutedForeground)
                            .background(selection == .symbol && symbol.symbol == name ? Color(WharfColor.hex(symbol.hex)) : Color(.tertiarySystemFill),
                                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(verbatim: IconSymbols.symbolName(name)))
                    .accessibilityAddTraits(selection == .symbol && symbol.symbol == name ? .isSelected : [])
                }
            }
        }
        .padding(16)
        .wharfCard()
    }

    private func swatchRow(_ colors: ArraySlice<UInt32>) -> some View {
        HStack(spacing: 0) {
            ForEach(colors, id: \.self) { hex in
                let selected = draft.isSelectedColor(hex)
                Button {
                    draft.selectSymbol(hex: hex)
                } label: {
                    Circle().fill(Color(WharfColor.hex(hex)))
                        .frame(width: 28, height: 28)
                        .overlay {
                            if selected {
                                Circle().strokeBorder(WharfColor.card, lineWidth: 2.5).padding(-2.5)
                                Circle().strokeBorder(Color.primary, lineWidth: 2).padding(-4.5)
                            }
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: IconSymbols.colorName(hex)))
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func choosePhoto() {
        #if DEBUG
        if let sample = ProcessInfo.processInfo.environment["WHARF_SAMPLE_ICON_PHOTO"] {
            draft.loadPhoto { sample == "bad" ? nil : HomeSamples.samplePhotoJPEG() }
            return
        }
        #endif
        pickerItem = nil // Allow picking the same photo again after a failure.
        showPicker = true
    }

    // Mark the draft busy in the picker's write, not on a later render or task turn.
    private var photoSelection: Binding<PhotosPickerItem?> {
        Binding(get: { pickerItem }, set: { item in
            pickerItem = item
            guard let item else { return }
            draft.loadPhoto {
                guard let data = try await item.loadTransferable(type: Data.self) else { return nil }
                try Task.checkCancellation()
                return await Task.detached(priority: .userInitiated) { CustomPhoto.stored(data) }.value
            }
        })
    }
}

extension IconSymbols {
    static func colorName(_ hex: UInt32) -> String {
        switch hex {
        case 0x005AC1: "Dark Blue"
        case 0x1E7CE8: "Blue"
        case 0x0E8A9A: "Teal"
        case 0x2F8F5B: "Green"
        case 0xC76A0A: "Orange"
        case 0xC9342C: "Red"
        case 0xB23A6B: "Pink"
        case 0x5856D6: "Purple"
        case 0x636366: "Grey"
        case 0x4F6D8F: "Slate Blue"
        case 0x71517D: "Plum"
        case 0x355E87: "Steel Blue"
        default: String(format: "#%06X", hex)
        }
    }

    static func symbolName(_ symbol: String) -> String {
        switch symbol {
        case "folder.fill": "Folder"
        case "server.rack": "Server"
        case "globe": "Globe"
        case "house.fill": "House"
        case "briefcase.fill": "Briefcase"
        case "music.note": "Music"
        case "photo.fill": "Photo"
        case "film.fill": "Film"
        case "book.fill": "Book"
        case "star.fill": "Star"
        default: symbol.replacingOccurrences(of: ".fill", with: "").replacingOccurrences(of: ".", with: " ").capitalized
        }
    }
}
