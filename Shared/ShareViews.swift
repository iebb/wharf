import QuickLookThumbnailing
import SwiftUI

// Save to Wharf (design rev. 2 §7, copy check). Used by the share extension
// and, in DEBUG, by the app's sample host for native captures.

struct ShareSheetView: View {
    @ObservedObject var model: ShareSheetModel
    @State private var path: [SharePickerRoute] = []
    @State private var expanded = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 14) {
                    if let saved = model.savedDestination, model.session.phase == .saved || model.session.phase == .continuing {
                        ShareSummaryCard(destination: saved, count: model.session.phase == .continuing ? model.items.count : model.session.savedCount,
                                         continuing: model.session.phase == .continuing)
                    }
                    itemsCard
                    if let note = model.failureNote {
                        ShareNote(text: note, error: true)
                    }
                    if model.session.phase == .ready || model.session.phase == .partlyFailed {
                        saveToCard
                        if let note = model.destinationNote {
                            ShareNote(text: note, error: false)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 16)
            }
            .background(WharfColor.page.ignoresSafeArea())
            .navigationTitle("Save to Wharf")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if let title = model.cancelTitle {
                        Button(title) { model.cancelTapped() }
                            .accessibilityIdentifier("share-cancel")
                    }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) { primaryButton }
            .navigationDestination(for: SharePickerRoute.self) { route in
                switch route {
                case .places: SharePlacesView(model: model, path: $path)
                case .browse(let destination): ShareFolderBrowser(model: model, start: destination, path: $path)
                }
            }
            .alert(TelegramSendText.title(names: model.sendNames, chat: model.destination.folderName),
                   isPresented: $model.confirmSend) {
                Button("Cancel", role: .cancel) { }
                Button(TelegramSendText.button(count: model.sendNames.count)) { model.confirmTelegramSend() }
                    .keyboardShortcut(.defaultAction)
            } message: {
                Text(TelegramSendText.message(savedMessages: model.destination.chat?.kind == .saved, chat: model.destination.folderName))
            }
            .sheet(item: $model.conflict) { conflict in
                FileConflictSheet(name: conflict.name, proposedName: conflict.proposedName, canReplace: conflict.canReplace) { model.answer($0) }
            }
        }
        .interactiveDismissDisabled(model.session.phase == .saving)
    }

    // MARK: Items

    private var visibleItems: [ShareItem] {
        model.items.count > 6 && !expanded ? Array(model.items.prefix(5)) : model.items
    }

    private var itemsCard: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(ShareText.itemsHeader(model.items.count))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                if let total = model.totalSize {
                    Text(ShareFormat.bytes(total)).font(.system(size: 15)).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 48)
            if model.loading {
                ProgressView().frame(maxWidth: .infinity, minHeight: 62)
            }
            ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                if index > 0 { CardSeparator(leading: 70) }
                ShareItemRow(item: item, status: model.session.status(item.id))
            }
            if model.items.count > 6 && !expanded {
                CardSeparator(leading: 70)
                Button { expanded = true } label: {
                    HStack(spacing: 14) {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 40, height: 40)
                            .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .accessibilityHidden(true)
                        Text(ShareText.moreItems(model.items.count - 5)).foregroundStyle(WharfColor.accent)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 62)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.bottom, 4)
        .wharfCard()
    }

    // MARK: Save To

    private var saveToCard: some View {
        VStack(spacing: 0) {
            HStack { CardTitle(title: "Save To"); Spacer() }
                .padding(.horizontal, 16)
                .frame(minHeight: 48)
            Button { path.append(.places) } label: {
                PlaceRowLabel(kind: model.destination.kind, title: model.destination.folderName,
                              detail: ShareText.breadcrumb(model.destination), detailTruncation: .head,
                              icon: model.backend.icon(for: model.destination))
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: String(localized: "Save To, \(model.destination.folderName), \(ShareText.breadcrumb(model.destination))")))
            .accessibilityHint("Choose another place")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("share-destination")
            .disabled(model.busy)
        }
        .padding(.bottom, 4)
        .wharfCard()
    }

    // MARK: Primary

    private var primaryButton: some View {
        Button { model.primaryTapped() } label: {
            Text(model.primaryTitle)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(model.primaryEnabled ? Color.white : Color.secondary)
                .frame(maxWidth: .infinity, minHeight: 50)
                .background(model.primaryEnabled ? WharfColor.primaryAction : WharfColor.disabledFill,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!model.primaryEnabled)
        .accessibilityIdentifier("share-primary")
        .accessibilityHint(model.destination.isKnownReadOnly && model.session.phase == .ready
                           ? Text(verbatim: ShareText.destinationNote(model.destination) ?? "") : Text(verbatim: ""))
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(WharfColor.page.ignoresSafeArea())
    }
}

enum SharePickerRoute: Hashable {
    case places
    case browse(ShareDestination)
}

enum ShareFormat {
    static func bytes(_ value: Int64) -> String { ByteCountFormatter.string(fromByteCount: value, countStyle: .file) }
}

/// The 13 pt note under a card, 32 pt from the screen edges.
struct ShareNote: View {
    let text: String
    let error: Bool
    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 13))
            .foregroundStyle(error ? WharfColor.error : Color.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .padding(.top, -6)
            .accessibilityIdentifier(error ? "share-failure-note" : "share-destination-note")
    }
}

/// Saved to "{folder}" / Sent to "{chat}" / Continuing in Wharf.
struct ShareSummaryCard: View {
    let destination: ShareDestination
    let count: Int
    let continuing: Bool

    var body: some View {
        VStack(spacing: 6) {
            Circle()
                .fill(continuing ? WharfColor.accent.opacity(0.13) : WharfColor.success.opacity(0.15))
                .frame(width: 52, height: 52)
                .overlay {
                    Image(systemName: continuing ? "arrow.up.forward.app" : "checkmark")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(continuing ? WharfColor.accent : WharfColor.success)
                }
                .accessibilityHidden(true)
                .padding(.bottom, 6)
            Text(verbatim: continuing ? String(localized: "Continuing in Wharf") : ShareText.savedTitle(destination))
                .font(.system(size: 17, weight: .semibold))
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: continuing ? String(localized: "Open Wharf to see progress in Transfers.") : ShareText.savedDetail(count: count, destination: destination))
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .padding(.horizontal, 16)
        .wharfCard()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("share-summary")
    }
}

/// One shared file: thumbnail, name, size and status (62 pt).
struct ShareItemRow: View {
    let item: ShareItem
    let status: ShareItemStatus
    @State private var thumbnail: UIImage?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        HStack(spacing: 14) {
            thumbnailView
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.name)
                    .font(.system(size: 17))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: detail)
                    .font(.system(size: 13))
                    .foregroundStyle(detailIsError ? WharfColor.error : Color.secondary)
                    .lineLimit(1)
                if case .saving(let done, let total) = status {
                    ProgressView(value: fraction(done, total))
                        .progressViewStyle(ShareBarStyle())
                        .padding(.top, 4)
                        .accessibilityHidden(true)
                }
            }
            Spacer(minLength: 0)
            statusIcon.frame(width: 24, height: 24)
        }
        .padding(.leading, 16)
        .padding(.trailing, 16)
        .frame(minHeight: 62)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [item.name, sizeText, statusText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")))
        .task(id: item.id) { await loadThumbnail() }
    }

    private var sizeText: String? { item.size.map(ShareFormat.bytes) }

    private var detail: String {
        switch status {
        case .saving(let done, let total):
            return String(localized: "\(ShareFormat.bytes(done)) of \(ShareFormat.bytes(total ?? item.size ?? done))")
        case .failed(let reason): return reason
        case .unconfirmed: return String(localized: "Couldn't Confirm Send")
        default: return sizeText ?? ""
        }
    }

    private var detailIsError: Bool {
        switch status {
        case .failed, .unconfirmed: true
        default: false
        }
    }

    private var statusText: String {
        switch status {
        case .queued: ""
        case .saving(let done, let total):
            String(localized: "Saving, \(Int((fraction(done, total) * 100).rounded())) percent")
        case .saved: String(localized: "Saved")
        case .failed(let reason): reason
        case .unconfirmed: String(localized: "Couldn't Confirm Send")
        case .handedOff: String(localized: "Continuing in Wharf")
        }
    }

    private func fraction(_ done: Int64, _ total: Int64?) -> Double {
        guard let total = total ?? item.size, total > 0 else { return 0 }
        return min(1, max(0, Double(done) / Double(total)))
    }

    @ViewBuilder
    private var statusIcon: some View {
        switch status {
        case .saved:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 20)).foregroundStyle(WharfColor.success)
        case .failed, .unconfirmed:
            Image(systemName: "exclamationmark.circle.fill").font(.system(size: 20)).foregroundStyle(WharfColor.error)
        case .saving(let done, let total):
            ShareRing(fraction: fraction(done, total))
        case .handedOff:
            Image(systemName: "arrow.up.forward.circle").font(.system(size: 20)).foregroundStyle(WharfColor.accent)
        case .queued:
            Color.clear
        }
    }

    @ViewBuilder
    private var thumbnailView: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        if let thumbnail {
            // Any shape of thumbnail (a portrait PDF page, say) sits whole in
            // the same square, with the image edge (review 1, item 5).
            Image(uiImage: thumbnail)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 40, height: 40)
                .background(Color(.tertiarySystemFill))
                .clipShape(shape)
                .imageEdge(shape)
                .accessibilityHidden(true)
        } else {
            shape.fill(Color(.tertiarySystemFill))
                .frame(width: 40, height: 40)
                .overlay {
                    Image(systemName: symbol).font(.system(size: 20)).foregroundStyle(.secondary)
                }
                .accessibilityHidden(true)
        }
    }

    private var symbol: String {
        switch item.kind {
        case .image: "photo"
        case .video: "film"
        case .audio: "music.note"
        case .pdf, .other: "doc"
        }
    }

    private func loadThumbnail() async {
        guard thumbnail == nil, let file = item.file, [.image, .video, .pdf].contains(item.kind) else { return }
        let request = QLThumbnailGenerator.Request(fileAt: file, size: CGSize(width: 40, height: 40), scale: displayScale, representationTypes: .thumbnail)
        if let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) {
            thumbnail = representation.uiImage
        }
    }
}

/// The 22 pt determinate ring for the item being saved.
struct ShareRing: View {
    let fraction: Double
    var body: some View {
        ZStack {
            Circle().stroke(Color(.tertiarySystemFill), lineWidth: 2.5)
            Circle().trim(from: 0, to: max(0.02, fraction))
                .stroke(WharfColor.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: 22, height: 22)
        .accessibilityHidden(true)
    }
}

/// The 3 pt bar under the current item's text.
struct ShareBarStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color(.tertiarySystemFill))
                Capsule().fill(WharfColor.accent).frame(width: geometry.size.width * (configuration.fractionCompleted ?? 0))
            }
        }
        .frame(height: 3)
    }
}

/// A place row as on Home's List: kind square, name, detail, chevron.
struct PlaceRowLabel: View {
    let kind: PlaceKind
    let title: String
    var detail: String?
    var detailIsError = false
    var detailTruncation: Text.TruncationMode = .tail
    var squareSize: CGFloat = 32
    var icon: PlaceIcon = .kind
    var showsChevron = true
    /// Can't be chosen here: muted text, half-opacity square, no chevron.
    var unavailable = false

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            PlaceIconView(icon: icon, kind: kind, size: squareSize)
                .opacity(unavailable ? 0.5 : 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.system(size: 17))
                    .foregroundStyle(unavailable ? WharfColor.mutedForeground : Color.primary)
                    .lineLimit(1)
                if let detail, !detail.isEmpty {
                    Text(verbatim: detail)
                        .font(.system(size: 13))
                        .foregroundStyle(unavailable ? WharfColor.mutedForeground : (detailIsError ? WharfColor.error : Color.secondary))
                        .lineLimit(1)
                        .truncationMode(detailTruncation)
                }
            }
            Spacer(minLength: 8)
            if showsChevron && !unavailable {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 58)
        .contentShape(Rectangle())
    }
}

/// A titled card of place rows, as on Home's List.
struct SharePlaceCard<Content: View>: View {
    let title: LocalizedStringKey
    @ViewBuilder let content: () -> Content
    var body: some View {
        VStack(spacing: 0) {
            HStack { CardTitle(title: title); Spacer() }
                .padding(.horizontal, 16)
                .frame(minHeight: 48)
            content()
        }
        .padding(.bottom, 4)
        .wharfCard()
    }
}

/// Save To picker: Recent, then Locations and Connections (List style).
struct SharePlacesView: View {
    @ObservedObject var model: ShareSheetModel
    @Binding var path: [SharePickerRoute]
    @State private var places = SharePlaceList()
    @State private var recents: [ShareDestination] = []

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                if !recents.isEmpty {
                    SharePlaceCard(title: "Recent") {
                        ForEach(Array(recents.enumerated()), id: \.element.id) { index, recent in
                            if index > 0 { CardSeparator(leading: 62) }
                            Button { model.choose(recent); path = [] } label: {
                                PlaceRowLabel(kind: recent.kind, title: recent.folderName, detail: ShareText.breadcrumb(recent), detailTruncation: .head, icon: model.backend.icon(for: recent))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("recent-\(recent.folderName)")
                        }
                    }
                }
                SharePlaceCard(title: "Locations") { rows(places.locations) }
                if !places.connections.isEmpty {
                    SharePlaceCard(title: "Connections") { rows(places.connections) }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 16)
        }
        .background(WharfColor.page.ignoresSafeArea())
        .navigationTitle("Save To")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            places = model.backend.places()
            recents = model.backend.recents()
        }
    }

    @ViewBuilder
    private func rows(_ list: [SharePlace]) -> some View {
        ForEach(Array(list.enumerated()), id: \.element.id) { index, place in
            if index > 0 { CardSeparator(leading: 62) }
            let label = PlaceRowLabel(kind: place.destination.kind, title: place.destination.placeName,
                                      detail: place.unavailable ?? place.detail, icon: model.backend.icon(for: place.destination),
                                      unavailable: place.unavailable != nil)
            if place.unavailable != nil {
                // Static text keeps the sign-in instruction readable and exposes no action.
                label.accessibilityElement(children: .combine)
                    .accessibilityIdentifier("place-\(place.destination.placeName)")
            } else {
                Button { path.append(.browse(place.destination)) } label: { label }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("place-\(place.destination.placeName)")
            }
        }
    }
}

/// Browses folders (or Telegram chats) inside a place, with Save Here / Send Here.
struct ShareFolderBrowser: View {
    @ObservedObject var model: ShareSheetModel
    let start: ShareDestination
    @Binding var path: [SharePickerRoute]
    @State private var entries: [ShareFolderEntry] = []
    @State private var loading = true
    @State private var failure: String?

    private var canChoose: Bool {
        // Telegram: only a chat or topic receives files; a place's top level only lists them.
        if case .connection = start.location, start.kind == .telegram { return start.chat != nil }
        return true
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                if start.chat != nil {
                    TelegramChatCard(destination: start)
                    if let note = ShareText.destinationNote(start) { ShareNote(text: note, error: false) }
                }
                if loading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 80)
                } else if let failure {
                    Text(verbatim: failure).font(.system(size: 15)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 24)
                } else if !entries.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            if index > 0 { CardSeparator(leading: 62) }
                            Button { path.append(.browse(entry.destination)) } label: {
                                row(entry)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("folder-\(entry.destination.folderName)")
                        }
                    }
                    .padding(.vertical, 4)
                    .wharfCard()
                } else if start.chat == nil {
                    Text("No Folders").font(.system(size: 15)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.vertical, 24)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 16)
        }
        .background(WharfColor.page.ignoresSafeArea())
        .navigationTitle(Text(verbatim: start.folderName))
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if canChoose {
                let readOnly = start.isKnownReadOnly
                Button {
                    model.choose(start)
                    path = []
                } label: {
                    Text(start.isTelegram ? "Send Here" : "Save Here")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(readOnly ? Color.secondary : Color.white)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(readOnly ? WharfColor.disabledFill : WharfColor.primaryAction, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(readOnly)
                .accessibilityIdentifier("share-choose-here")
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(WharfColor.page.ignoresSafeArea())
            }
        }
        .task(id: start.id) { await load() }
    }

    private func row(_ entry: ShareFolderEntry) -> some View {
        let destination = entry.destination
        if let chat = destination.chat {
            var detail = ShareText.chatKindLabel(chat.kind)
            if chat.canSend == false { detail += " · " + String(localized: "Read Only") }
            return PlaceRowLabel(kind: .telegram, title: destination.chatTitle ?? "", detail: detail, icon: model.backend.icon(for: destination))
        }
        return PlaceRowLabel(kind: .files, title: destination.folders.last ?? "", detail: nil)
    }

    private func load() async {
        loading = true
        failure = nil
        do {
            entries = try await model.backend.folders(in: start)
        } catch {
            entries = []
            failure = ShareText.failureReason(code: (error as? EngineFailure)?.code ?? "other")
        }
        loading = false
    }
}

/// The chosen chat at the top of a Telegram destination.
struct TelegramChatCard: View {
    let destination: ShareDestination
    var body: some View {
        PlaceRowLabel(kind: .telegram, title: destination.folderName, detail: ShareText.breadcrumb(destination), showsChevron: false)
            .padding(.vertical, 4)
            .wharfCard()
            .accessibilityElement(children: .combine)
    }
}

/// The app's copy-conflict prompt: Replace, Keep Both, Skip, Cancel.
struct FileConflictSheet: View {
    enum Answer { case replace, keepBoth, skip, cancel }
    let name: String
    let proposedName: String
    let canReplace: Bool
    var keepBothOrCancel = false
    let answer: (Answer) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("“\(name)” Already Exists").font(.headline)
                    Text("Choose what to do with the item already in this folder. Each conflict is decided separately.")
                }
                Section {
                    if canReplace && !keepBothOrCancel {
                        Button("Replace", role: .destructive) { answer(.replace) }
                        Text("Replace permanently overwrites the existing file.").font(.footnote)
                    }
                    Button("Keep Both") { answer(.keepBoth) }
                    Text("Save as “\(proposedName)”.").font(.footnote)
                    if !keepBothOrCancel { Button("Skip") { answer(.skip) } }
                    Button(keepBothOrCancel ? "Cancel" : "Cancel Transfer", role: .cancel) { answer(.cancel) }
                }
            }
            .navigationTitle("File Conflict")
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled()
        .presentationDetents([.large])
    }
}
