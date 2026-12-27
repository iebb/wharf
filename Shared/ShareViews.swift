import QuickLookThumbnailing
import SwiftUI

// Save to Wharf (design rev. 2 §7, copy check). Used by the share extension
// and, in DEBUG, by the app's sample host for native captures.

struct ShareSheetView: View {
    @ObservedObject var model: ShareSheetModel
    @State private var path: [SharePickerRoute] = []
    @State private var expanded = false
    @State private var scrollPosition = ScrollPosition(edge: .top)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 14) {
                    if model.noneReadable {
                        ContentUnavailableView {
                            Label(model.readErrorTitle, systemImage: "exclamationmark.triangle")
                        } description: {
                            Text(verbatim: model.readErrorDetail)
                        }
                    } else if let saved = model.savedDestination, model.session.phase == .saved || model.session.phase == .continuing {
                        ShareSummaryCard(destination: saved, count: model.session.savedCount,
                                         continuing: model.session.phase == .continuing, mixedSummary: model.mixedSummary)
                    } else if model.session.phase == .ready, let notice = model.intakeNotice {
                        ShareNote(text: notice, error: true)
                    }
                    if let note = model.failureNote {
                        ShareNote(text: note, error: true)
                    }
                    if !model.noneReadable || model.items.contains(where: { !$0.name.isEmpty }) { itemsCard }
                    if !model.noneReadable, model.session.phase == .ready || model.session.showsTryAgain {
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
            .scrollPosition($scrollPosition)
            .onChange(of: model.session.phase) { _, _ in
                guard let announcement = model.outcomeAnnouncement else { return }
                scrollPosition.scrollTo(edge: .top)
                AccessibilityNotification.Announcement(announcement).post()
            }
            .background(WharfColor.page.ignoresSafeArea())
            .navigationTitle("Save to Wharf")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if let title = model.cancelTitle {
                        Button(title) { model.cancelTapped() }
                            .disabled(model.stopping)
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
            .alert(TelegramSendText.title(names: model.sendNames, chat: model.destination?.folderName ?? ""),
                   isPresented: $model.confirmSend) {
                Button("Cancel", role: .cancel) { model.cancelTelegramSend() }
                Button(TelegramSendText.button(count: model.sendNames.count)) { model.confirmTelegramSend() }
                    .keyboardShortcut(.defaultAction)
            } message: {
                Text(TelegramSendText.message(savedMessages: model.destination?.chat?.kind == .saved, chat: model.destination?.folderName ?? ""))
            }
            .sheet(item: $model.conflict) { conflict in
                FileConflictSheet(name: conflict.name, proposedName: conflict.proposedName, canReplace: conflict.canReplace,
                                  forShare: true, collisionDetail: conflict.collision.detail) { model.answer($0) }
            }
        }
        .tint(WharfColor.accent)
        .onChange(of: model.loading, initial: true) { _, loading in
            guard !loading else { return }
            if model.noneReadable {
                AccessibilityNotification.Announcement(model.readErrorTitle + ". " + model.readErrorDetail).post()
            } else if let notice = model.intakeNotice {
                AccessibilityNotification.Announcement(notice).post()
            }
        }
        .interactiveDismissDisabled(model.busy)
    }

    // MARK: Items

    private var collapsed: Bool {
        model.items.count > 6 && !expanded && model.session.unreadableCount == 0
    }

    private var visibleItems: [ShareItem] {
        collapsed ? Array(model.items.prefix(5)) : model.items
    }

    private var itemsCard: some View {
        VStack(spacing: 0) {
            // The count and the total share a line while both fit whole;
            // otherwise (at accessibility sizes) the total goes under the
            // count, so "3 Items" never breaks between its number and word.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline) {
                    itemsCount
                    Spacer(minLength: 8)
                    itemsTotal
                }
                VStack(alignment: .leading, spacing: 2) {
                    itemsCount
                    itemsTotal
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 48)
            if model.loading && model.items.isEmpty {
                ProgressView().frame(maxWidth: .infinity, minHeight: 62)
            }
            ForEach(Array(visibleItems.enumerated()), id: \.element.id) { index, item in
                // At accessibility sizes a row's text starts at the card's
                // margin, under its thumbnail; the separator follows it.
                if index > 0 { CardSeparator(leading: dynamicTypeSize.isAccessibilitySize ? 16 : 70) }
                ShareItemRow(item: item, status: model.session.status(item.id), receipt: model.session.receipts[item.id])
            }
            if collapsed {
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
            if model.loading && !model.items.isEmpty {
                // Items still copying list under the ones already copied.
                CardSeparator(leading: 70)
                ProgressView().frame(maxWidth: .infinity, minHeight: 62)
            }
        }
        .padding(.bottom, 4)
        .wharfCard()
    }

    private var itemsCount: some View {
        Text(ShareText.itemsHeader(model.items.count))
            .font(.headline)
            .foregroundStyle(WharfColor.mutedForeground)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private var itemsTotal: some View {
        if let total = model.totalSize {
            Text(ShareFormat.bytes(total)).font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
        }
    }

    // MARK: Save To

    private var saveToCard: some View {
        VStack(spacing: 0) {
            HStack { CardTitle(title: "Save To"); Spacer() }
                .padding(.horizontal, 16)
                .frame(minHeight: 48)
            Button { path.append(.places) } label: {
                if let destination = model.destination {
                    PlaceRowLabel(kind: destination.kind, title: destination.folderName,
                                  detail: ShareText.destinationDetail(destination), detailTruncation: .head,
                                  icon: model.backend.icon(for: destination))
                } else {
                    PlaceRowLabel(kind: .files, title: String(localized: "Choose Another Location"))
                }
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: model.destination.map(ShareText.destinationLabel) ?? String(localized: "Choose Another Location")))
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
        }
        .buttonStyle(.wharfPrimary)
        .disabled(!model.primaryEnabled)
        .accessibilityIdentifier("share-primary")
        .accessibilityHint(!model.primaryEnabled && model.destination?.canSendFiles != true
                           ? Text(verbatim: model.destinationNote ?? "") : Text(verbatim: ""))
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

/// The footnote under a card, 32 pt from the screen edges.
struct ShareNote: View {
    let text: String
    let error: Bool
    var body: some View {
        Text(verbatim: text)
            .font(.footnote)
            .foregroundStyle(error ? WharfColor.error : WharfColor.mutedForeground)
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
    let mixedSummary: String?

    var body: some View {
        VStack(spacing: 6) {
            Circle()
                .fill(continuing ? WharfColor.accent.opacity(0.13) : WharfColor.success.opacity(0.15))
                .frame(width: 52, height: 52)
                .overlay {
                    Image(systemName: continuing ? "arrow.up.forward.app" : (count == 0 ? "minus" : "checkmark"))
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(continuing ? WharfColor.accent : WharfColor.success)
                }
                .accessibilityHidden(true)
                .padding(.bottom, 6)
            Text(verbatim: continuing ? String(localized: "Continuing in Wharf") : mixedSummary ?? ShareText.savedTitle(destination))
                .font(.headline)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            if continuing || mixedSummary == nil {
                Text(verbatim: continuing ? String(localized: "Open Wharf to see progress in Transfers.") : ShareText.savedDetail(count: count, destination: destination))
                    .font(.subheadline)
                    .foregroundStyle(WharfColor.mutedForeground)
                    .multilineTextAlignment(.center)
            }
            if continuing, let mixedSummary {
                Text(verbatim: mixedSummary).font(.subheadline).multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .padding(.horizontal, 16)
        .wharfCard()
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("share-summary")
    }
}

extension ShareText {
    /// A file name for display at accessibility sizes, where a name too long
    /// for one line may break before its extension ("IMG_2418" / ".JPG")
    /// instead of inside a word: a zero-width space goes before the last
    /// dot. Names without an extension, or starting with their only dot,
    /// are unchanged. Display only; the row's spoken label keeps the name.
    static func breakableName(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return name }
        return String(name[..<dot]) + "\u{200B}" + String(name[dot...])
    }
}

/// One shared file: thumbnail, name, size and status (62 pt).
struct ShareItemRow: View {
    let item: ShareItem
    let status: ShareItemStatus
    let receipt: ShareSession.Receipt?
    @State private var thumbnail: UIImage?
    @Environment(\.displayScale) private var displayScale
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let large = dynamicTypeSize.isAccessibilitySize
        Group {
            if large {
                // At accessibility sizes the thumbnail and status sit above
                // the text, so the name gets the card's full width and
                // breaks inside a word only when one word can't fit.
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        thumbnailView
                        Spacer(minLength: 8)
                        statusIcon.frame(width: 24, height: 24)
                    }
                    text(large: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
            } else {
                HStack(spacing: 14) {
                    thumbnailView
                    text(large: false)
                    Spacer(minLength: 0)
                    statusIcon.frame(width: 24, height: 24)
                }
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 16)
        .frame(minHeight: 62)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: [item.name, sizeText, statusText].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")))
        .task(id: item.id) { await loadThumbnail() }
    }

    private func text(large: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if !item.name.isEmpty {
                Text(verbatim: large ? ShareText.breakableName(item.name) : item.name)
                    .font(.body)
                    .lineLimit(large ? nil : 1)
                    .truncationMode(.middle)
            }
            // A failure reason is never cut off.
            Text(verbatim: detail)
                .font(.footnote)
                .foregroundStyle(detailIsError ? WharfColor.error : WharfColor.mutedForeground)
                .lineLimit(large || detailIsError || receipt != nil ? nil : 1)
            if case .saving(let done, let total) = status {
                ProgressView(value: fraction(done, total))
                    .progressViewStyle(ShareBarStyle())
                    .padding(.top, 4)
                    .accessibilityHidden(true)
            }
        }
    }

    private var sizeText: String? { item.size.map(ShareFormat.bytes) }

    private var detail: String {
        switch status {
        case .saving(let done, let total):
            return String(localized: "\(ShareFormat.bytes(done)) of \(ShareFormat.bytes(total ?? item.size ?? done))")
        case .failed, .unconfirmed, .saveUnconfirmed, .saved, .skipped, .unreadable, .handedOff: return statusText
        default: return sizeText ?? ""
        }
    }

    private var detailIsError: Bool {
        switch status {
        case .failed, .unconfirmed, .saveUnconfirmed, .unreadable: true
        default: false
        }
    }

    private var statusText: String {
        switch status {
        case .queued: ""
        case .saving(let done, let total):
            String(localized: "Saving, \(Int((fraction(done, total) * 100).rounded())) percent")
        case .saved: receipt.map { ShareText.savedRow($0, original: item.name) } ?? String(localized: "Saved")
        case .skipped: String(localized: "Skipped")
        case .unreadable: String(localized: "Couldn’t Read")
        case .failed(let reason): reason
        case .unconfirmed: String(localized: "Couldn't Confirm Send")
        case .saveUnconfirmed: String(localized: "Save Not Confirmed")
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
        case .skipped:
            Image(systemName: "minus.circle").font(.system(size: 20)).foregroundStyle(.secondary)
        case .failed, .unconfirmed, .saveUnconfirmed, .unreadable:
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Where the separator between these rows starts: under the name, which
    /// at accessibility sizes starts at the row's margin (icon above it).
    static func separatorLeading(large: Bool) -> CGFloat { large ? 16 : 62 }

    var body: some View {
        // As Home's list rows: no line limit at accessibility sizes.
        let large = dynamicTypeSize.isAccessibilitySize
        HStack(alignment: .center, spacing: 14) {
            if large {
                // At accessibility sizes the square sits on a line above the
                // name, as on the app's destination rows, so the name and
                // detail get the row's width and wrap between words.
                VStack(alignment: .leading, spacing: 4) {
                    square
                    texts(large: true)
                }
            } else {
                square
                texts(large: false)
            }
            Spacer(minLength: 8)
            if showsChevron && !unavailable {
                Image(systemName: "chevron.forward")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 58)
        .contentShape(Rectangle())
    }

    private var square: some View {
        PlaceIconView(icon: icon, kind: kind, size: squareSize)
            .opacity(unavailable ? 0.5 : 1)
    }

    private func texts(large: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: title)
                .font(.body)
                .foregroundStyle(unavailable ? WharfColor.mutedForeground : Color.primary)
                .lineLimit(large ? nil : 1)
                .fixedSize(horizontal: false, vertical: large)
            if let detail, !detail.isEmpty {
                // Wrapped, a host name breaks at its dots ("photos.example.net"),
                // not inside a word ("exam-/ple"); VoiceOver reads the plain text.
                Text(verbatim: large ? ShareText.breakingAtDots(detail) : detail)
                    .font(.footnote)
                    .foregroundStyle(unavailable ? WharfColor.mutedForeground : (detailIsError ? WharfColor.error : WharfColor.mutedForeground))
                    .lineLimit(large ? nil : 1)
                    .truncationMode(detailTruncation)
                    .fixedSize(horizontal: false, vertical: large)
                    .accessibilityLabel(Text(verbatim: detail))
            }
        }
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                if !recents.isEmpty {
                    SharePlaceCard(title: "Recent") {
                        ForEach(Array(recents.enumerated()), id: \.element.id) { index, recent in
                            if index > 0 { CardSeparator(leading: PlaceRowLabel.separatorLeading(large: dynamicTypeSize.isAccessibilitySize)) }
                            Button { model.choose(recent); path = [] } label: {
                                PlaceRowLabel(kind: recent.kind, title: recent.folderName, detail: ShareText.destinationDetail(recent), detailTruncation: .head, icon: model.backend.icon(for: recent))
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
            if index > 0 { CardSeparator(leading: PlaceRowLabel.separatorLeading(large: dynamicTypeSize.isAccessibilitySize)) }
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
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var canChoose: Bool {
        // Telegram: only a chat or topic receives files; a place's top level only lists them.
        if case .connection = start.location, start.kind == .telegram { return start.chat != nil && start.chat?.kind != .forum }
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
                    Text(verbatim: failure).font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
                        .frame(maxWidth: .infinity).padding(.vertical, 24)
                } else if !entries.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                            if index > 0 { CardSeparator(leading: PlaceRowLabel.separatorLeading(large: dynamicTypeSize.isAccessibilitySize)) }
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
                    Text("No Folders").font(.subheadline).foregroundStyle(WharfColor.mutedForeground)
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
                }
                .buttonStyle(.wharfPrimary)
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

/// The app's copy-conflict prompt: Keep Both, Replace, Skip, Cancel Transfer.
/// Each option is one row with its consequence under it (copy §3); the same
/// text is the option's VoiceOver hint.
struct FileConflictSheet: View {
    enum Answer { case replace, keepBoth, skip, cancel }
    let name: String
    let proposedName: String
    let canReplace: Bool
    var keepBothOrCancel = false
    var forShare = false
    var collisionDetail: String? = nil
    let answer: (Answer) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("“\(name)” Already Exists").font(.headline)
                            .accessibilityAddTraits(.isHeader)
                        if let collisionDetail {
                            Text(verbatim: collisionDetail).foregroundStyle(WharfColor.mutedForeground)
                        } else {
                            Text("Choose what to do with the item already in this folder. Each conflict is decided separately.")
                                .foregroundStyle(WharfColor.mutedForeground)
                        }
                    }
                    .padding(.vertical, 4)
                }
                Section {
                    ForEach(ConflictOption.offered(canReplace: canReplace, keepBothOrCancel: keepBothOrCancel, proposedName: proposedName, forShare: forShare), id: \.answer) { option in
                        Button(role: option.role) { answer(option.answer) } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: option.title).font(.body)
                                    .foregroundStyle(option.destructive ? WharfColor.error : WharfColor.accent)
                                Text(verbatim: option.explanation).font(.footnote)
                                    .foregroundStyle(WharfColor.mutedForeground)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel(Text(verbatim: option.title))
                        .accessibilityHint(Text(verbatim: option.explanation))
                    }
                }
            }
            .navigationTitle("File Conflict")
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled()
        .presentationDetents([.large])
    }
}

/// Offer Keep Both first so a partly visible list never starts with Replace.
/// When allowed, Replace follows it, then Skip and Cancel Transfer.
struct ConflictOption: Equatable {
    let answer: FileConflictSheet.Answer
    let title: String
    let explanation: String
    let role: ButtonRole?
    var destructive: Bool { answer == .replace || answer == .cancel }

    static func offered(canReplace: Bool, keepBothOrCancel: Bool, proposedName: String, forShare: Bool = false) -> [ConflictOption] {
        var options: [ConflictOption] = []
        options.append(ConflictOption(answer: .keepBoth, title: String(localized: "Keep Both"),
                                      explanation: String(localized: "Saves this one as “\(proposedName)”."), role: nil))
        if canReplace && !keepBothOrCancel {
            options.append(ConflictOption(answer: .replace, title: String(localized: "Replace"),
                                          explanation: String(localized: "Replaces the existing file. This can’t be undone."), role: .destructive))
        }
        if !keepBothOrCancel {
            options.append(ConflictOption(answer: .skip, title: String(localized: "Skip"),
                                          explanation: forShare ? String(localized: "Leaves this file out of the transfer.")
                                              : String(localized: "Keeps the existing file and leaves this item out."), role: nil))
        }
        options.append(keepBothOrCancel
            ? ConflictOption(answer: .cancel, title: String(localized: "Cancel"),
                             explanation: String(localized: "Nothing is added to this folder."), role: .cancel)
            : ConflictOption(answer: .cancel, title: String(localized: "Cancel Transfer"),
                             explanation: forShare ? String(localized: "Cancels this attempt before it starts.")
                                 : String(localized: "Cancels the whole transfer. Nothing is added to this folder."), role: .cancel))
        return options
    }
}
