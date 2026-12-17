import PhotosUI
import SwiftUI
import UIKit

/// Which row of Change Icon is selected. One checkmark for the sheet.
enum IconSelection: Equatable {
    case automatic, photo, symbol
}

/// Change Icon (design §10.4). Cancel discards; Done saves.
struct ChangeIconSheet: View {
    let name: String
    let kind: PlaceKind
    /// What Default shows: the account photo, site icon, or the kind square.
    let automatic: PlaceIcon
    let automaticDetail: String?
    let existing: IconChoice
    let onDone: (IconChoice) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var selection: IconSelection
    @State private var photo: Data?
    @State private var symbol: SymbolIcon
    @State private var pickerItem: PhotosPickerItem?
    @State private var showPicker = false
    @State private var photoError = false

    init(name: String, kind: PlaceKind, automatic: PlaceIcon, automaticDetail: String?, existing: IconChoice, onDone: @escaping (IconChoice) -> Void) {
        self.name = name
        self.kind = kind
        self.automatic = automatic
        self.automaticDetail = automaticDetail
        self.existing = existing
        self.onDone = onDone
        let start: IconSelection = existing.photo != nil ? .photo : (existing.symbol != nil ? .symbol : .automatic)
        _selection = State(initialValue: start)
        _photo = State(initialValue: existing.photo)
        _symbol = State(initialValue: existing.symbol ?? SymbolIcon(symbol: [.smb, .sftp, .ftp, .s3].contains(kind) ? "server.rack" : (kind == .webdav ? "globe" : "folder.fill"), hex: kind.hex))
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
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { commit(); dismiss() }.fontWeight(.semibold)
                }
            }
            .photosPicker(isPresented: $showPicker, selection: $pickerItem, matching: .images)
            .onChange(of: pickerItem) { _, item in
                guard let item else { return }
                Task { await load(item) }
            }
            .alert("Couldn't Use This Photo", isPresented: $photoError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text("Try a different photo.")
            }
        }
        .presentationDetents([.large])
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
        Button { selection = .automatic } label: {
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
                if selection == .photo, let photo, let image = UIImage(data: photo) {
                    Image(uiImage: image).resizable().aspectRatio(contentMode: .fill)
                        .frame(width: 32, height: 32)
                        .clipShape(IconSlot.shape(32))
                        .imageEdge(IconSlot.shape(32))
                } else {
                    Image(systemName: "photo.fill").font(.system(size: 22)).foregroundStyle(WharfColor.accent).frame(width: 32, height: 32)
                }
                Text(selection == .photo && photo != nil ? "Photo" : "Choose Photo…")
                    .font(.body)
                    .foregroundStyle(selection == .photo && photo != nil ? Color.primary : WharfColor.accent)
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
            ViewThatFits(in: .horizontal) {
                // The fixed ideal row needs 8 × 44 pt of actual inner card width.
                swatchRow(IconSymbols.colors[...])
                VStack(alignment: .leading, spacing: 0) {
                    swatchRow(IconSymbols.colors.prefix(4))
                    swatchRow(IconSymbols.colors.dropFirst(4))
                }
            }
            let columns = Array(repeating: GridItem(.flexible(), spacing: 8), count: dynamicTypeSize.isAccessibilitySize ? 4 : 5)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(IconSymbols.all, id: \.self) { name in
                    Button {
                        symbol.symbol = name
                        selection = .symbol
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
                let selected = selection == .symbol && symbol.hex == hex
                Button {
                    symbol.hex = hex
                    selection = .symbol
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
            if sample == "bad" { photoError = true; return }
            if let data = HomeSamples.samplePhotoJPEG() { photo = data; selection = .photo }
            return
        }
        #endif
        showPicker = true
    }

    private func load(_ item: PhotosPickerItem) async {
        let data = try? await item.loadTransferable(type: Data.self)
        guard let data, let stored = CustomPhoto.stored(data) else { photoError = true; return }
        photo = stored
        selection = .photo
    }

    private func commit() {
        var choice = existing
        switch selection {
        case .automatic:
            choice.photo = nil
            choice.symbol = nil
        case .photo:
            choice.photo = photo
            choice.symbol = nil
        case .symbol:
            choice.photo = nil
            choice.symbol = symbol
        }
        onDone(choice)
    }
}

extension IconSymbols {
    static func colorName(_ hex: UInt32) -> String {
        switch hex {
        case 0x005AC1, 0x1E7CE8: "Blue"
        case 0x0E8A9A: "Teal"
        case 0x2F8F5B: "Green"
        case 0xC76A0A: "Orange"
        case 0xC9342C: "Red"
        case 0xB23A6B: "Pink"
        case 0x5856D6: "Purple"
        case 0x636366: "Grey"
        default: "Blue"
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
