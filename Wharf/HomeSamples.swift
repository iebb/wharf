#if DEBUG
import SwiftUI
import UIKit

/// Invented places for native captures of Home (design rev. 2 §9). In memory
/// only: never saved to connections.json or offered to Save to Wharf.
/// WHARF_SAMPLE_HOME=1 fills Home; =empty leaves Connections empty.
enum HomeSamples {
    static var mode: String? { ProcessInfo.processInfo.environment["WHARF_SAMPLE_HOME"] }

    @MainActor
    static func install(in model: AppModel) {
        guard let mode else { return }
        model.publishesSharedPlaces = false
        model.pickedFolders = [workProjects(), PickedFolder(id: UUID(), name: "Old Scans", bookmark: Data())]
        model.connections = mode == "empty" ? [] : connections
        if mode != "empty" && mode != "fallback" { installIcons() }
    }

    /// Sample icons (design §10.5): a symbol, a photo, a site icon and an account photo.
    @MainActor
    private static func installIcons() {
        for connection in connections {
            var choice = IconChoice()
            switch connection.name {
            case "Home NAS":
                choice.symbol = SymbolIcon(symbol: "house.fill", hex: 0xB23A6B)
            case "Photo Server":
                choice.photo = SampleArt.landscape().flatMap(CustomPhoto.stored)
            case "Cloud Docs":
                choice.site = SampleArt.site()
                choice.siteFetched = true
            case "Telegram":
                if let avatar = SampleArt.avatar() { ChatIconCache.store(avatar, connection: connection.id, path: "account") }
            default:
                break
            }
            if choice.photo != nil || choice.symbol != nil || choice.site != nil {
                PlaceIconStore.save(choice, id: connection.id)
            }
        }
    }

    static func samplePhotoJPEG() -> Data? { SampleArt.landscape() }

    static let connections: [Connection] = [
        sample("Home NAS", .smb, address: "nas.local"),
        sample("Photo Server", .sftp, address: "photos.example.net"),
        sample("Cloud Docs", .webdav, address: "https://dav.example.com/remote.php/dav"),
        sample("Harbour Archive", .s3Compatible, address: "https://s3.harbour.example.org"),
        sample("Telegram", .telegram, address: "Mika Tanaka", id: TelegramSamples.connectionID),
    ]

    private static func sample(_ name: String, _ service: Service, address: String, id: UUID = UUID()) -> Connection {
        Connection(id: id, name: name, service: service, address: address, port: nil, user: "mika", share: "",
                   startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "", bucket: nil, region: nil)
    }

    /// A real folder, so its bookmark resolves; "Old Scans" has none (Access Needed).
    private static func workProjects() -> PickedFolder {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Work Projects", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let bookmark = (try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)) ?? Data()
        return PickedFolder(id: UUID(), name: "Work Projects", bookmark: bookmark)
    }
}

/// WHARF_SAMPLE_WIDTH=320 lays the app out 320 pt wide for narrow captures.
struct SampleWidthModifier: ViewModifier {
    private let width = ProcessInfo.processInfo.environment["WHARF_SAMPLE_WIDTH"].flatMap(Double.init)

    func body(content: Content) -> some View {
        if let width {
            content.frame(width: width).frame(maxWidth: .infinity).background(Color.gray.opacity(0.35).ignoresSafeArea())
        } else {
            content
        }
    }
}

/// WHARF_SAMPLE_SHARE=<scenario> shows the Save to Wharf sheet (the
/// extension's own views and model) over the app with invented places and
/// three generated files. Nothing is written or sent.
struct SampleShareHost: ViewModifier {
    @State private var model: ShareSheetModel?
    private let scenario = ProcessInfo.processInfo.environment["WHARF_SAMPLE_SHARE"]

    func body(content: Content) -> some View {
        content
            .task {
                guard let scenario, model == nil else { return }
                let backend = SampleShareBackend(scenario: scenario)
                let items = SampleShareBackend.makeItems()
                model = ShareSheetModel(backend: backend, items: items) { _ in model = nil }
            }
            .sheet(isPresented: Binding(get: { model != nil }, set: { if !$0 { model = nil } })) {
                if let model { ShareSheetView(model: model) }
            }
    }
}

@MainActor
final class SampleShareBackend: ShareBackend {
    let scenario: String
    let deviceName = UIDevice.current.userInterfaceIdiom == .pad ? "On My iPad" : "On My iPhone"
    private var recentList: [ShareDestination]

    private static let nasID = UUID()
    private static let telegramID = UUID()
    private static let photoServerID = UUID()
    private static let cloudID = UUID()
    private static let ftpID = UUID()
    private static let folderID = UUID()

    static let photos: ShareDestination = {
        var destination = ShareDestination.top(.connection(nasID), placeName: "Home NAS", kind: .smb)
        destination.path = "Family/Photos"
        destination.folders = ["Family", "Photos"]
        return destination
    }()

    static func chat(_ title: String, path: String, kind: TelegramDestination.Kind, canSend: Bool?) -> ShareDestination {
        var destination = ShareDestination.top(.connection(telegramID), placeName: "Telegram", kind: .telegram)
        destination.path = path
        destination.chat = ShareDestination.Chat(kind: kind, canSend: canSend)
        destination.chatTitle = title
        return destination
    }

    static let harbourCrew = chat("Harbour Crew", path: "chat/-100201", kind: .group, canSend: true)
    static let portNews = chat("Port News", path: "chat/-100202", kind: .channel, canSend: false)
    static let savedMessages = chat("Saved Messages", path: "chat/saved", kind: .saved, canSend: true)

    init(scenario: String) {
        self.scenario = scenario
        let first: ShareDestination = switch scenario {
        case "telegram": Self.harbourCrew
        case "readonly": Self.portNews
        case "saved-messages": Self.savedMessages
        default: Self.photos
        }
        recentList = ShareRecents.adding(first, to: [Self.photos, Self.harbourCrew, Self.portNews])
    }

    func icon(for destination: ShareDestination) -> PlaceIcon {
        switch destination.chatTitle ?? destination.placeName {
        case "Home NAS":
            return .symbol(SymbolIcon(symbol: "house.fill", hex: 0xB23A6B))
        case "Photo Server":
            return .photo(SampleArt.landscape() ?? Data())
        case "Cloud Docs":
            return .site(SampleArt.site() ?? Data())
        case "Telegram":
            return .chat(SampleArt.avatar() ?? Data())
        case "Harbour Crew":
            return .chat(SampleArt.crew() ?? Data())
        case "Port News":
            return IconPolicy.chatAutomatic(photo: nil, title: "Port News", kind: .channel, fallback: .telegram)
        default:
            return .kind
        }
    }

    func places() -> SharePlaceList {
        var list = SharePlaceList()
        list.locations = [
            SharePlace(destination: .top(.local, placeName: deviceName, kind: .device)),
            SharePlace(destination: .top(.folder(Self.folderID), placeName: "Work Projects", kind: .files), detail: String(localized: "From Files")),
        ]
        list.connections = [
            SharePlace(destination: .top(.connection(Self.nasID), placeName: "Home NAS", kind: .smb), detail: "SMB · nas.local"),
            SharePlace(destination: .top(.connection(Self.photoServerID), placeName: "Photo Server", kind: .sftp), detail: "SFTP · photos.example.net"),
            SharePlace(destination: .top(.connection(Self.cloudID), placeName: "Cloud Docs", kind: .webdav), detail: "WebDAV · dav.example.com"),
            SharePlace(destination: .top(.connection(Self.ftpID), placeName: "Studio FTP", kind: .ftp), detail: "FTP · ftp.studio.example",
                       unavailable: String(localized: "Open Wharf to Sign In")),
            SharePlace(destination: .top(.connection(Self.telegramID), placeName: "Telegram", kind: .telegram), detail: "Mika Tanaka"),
        ]
        return list
    }

    func recents() -> [ShareDestination] { recentList }
    func remember(_ destination: ShareDestination) { recentList = ShareRecents.adding(destination, to: recentList) }

    func folders(in destination: ShareDestination) async throws -> [ShareFolderEntry] {
        if destination.kind == .telegram {
            guard destination.chat == nil else { return [] }
            return [Self.savedMessages, Self.harbourCrew, Self.portNews].map { ShareFolderEntry(destination: $0) }
        }
        let names: [String] = switch destination.folders {
        case []: ["Family", "Media", "Shared"]
        case ["Family"]: ["Documents", "Photos"]
        default: []
        }
        return names.map { name in
            var child = destination
            child.path = ConnectionSpec.joined(destination.path, name)
            child.folders.append(name)
            return ShareFolderEntry(destination: child)
        }
    }

    func existingNames(in destination: ShareDestination) async throws -> Set<String> { [] }

    func save(_ item: ShareItem, as name: String, replace: Bool, to destination: ShareDestination,
              progress: @escaping @MainActor (Int64, Int64?) -> Void) async throws {
        let total = item.size ?? 1_000_000
        let index = name == "IMG_2418.JPG" ? 0 : (name == "IMG_2419.JPG" ? 1 : 2)
        if scenario == "saving" && index == 1 {
            // Stays part-way so the saving state can be captured; Stop ends it.
            progress(total * 45 / 100, total)
            try await Task.sleep(nanoseconds: 600_000_000_000)
            return
        }
        for step in 1...4 {
            try await Task.sleep(nanoseconds: 150_000_000)
            progress(total * Int64(step) / 4, total)
            if scenario == "failure" && index == 1 && step == 2 {
                throw EngineFailure(code: "timeout", message: "", data: nil)
            }
        }
    }

    func handOff(_ items: [ShareItem], to destination: ShareDestination) throws {}

    /// Two photos and a PDF, drawn here (solid shapes, invented content).
    static func makeItems() -> [ShareItem] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("SampleShare", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        func photo(_ name: String, sky: UIColor, sea: UIColor) -> URL {
            let url = folder.appendingPathComponent(name)
            let image = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 900)).image { context in
                sky.setFill(); context.fill(CGRect(x: 0, y: 0, width: 1200, height: 520))
                sea.setFill(); context.fill(CGRect(x: 0, y: 520, width: 1200, height: 380))
                UIColor.white.setFill(); context.cgContext.fillEllipse(in: CGRect(x: 820, y: 120, width: 180, height: 180))
            }
            try? image.jpegData(compressionQuality: 0.9)?.write(to: url)
            return url
        }
        let pdf = folder.appendingPathComponent("Ferry Timetable.pdf")
        let data = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { context in
            context.beginPage()
            ("Ferry Timetable" as NSString).draw(at: CGPoint(x: 72, y: 72), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 28)])
            for row in 0..<12 {
                ("Departs 0\(row % 10):\(row % 2 == 0 ? "15" : "45")  ·  Pier \(row % 3 + 1)" as NSString)
                    .draw(at: CGPoint(x: 72, y: 140 + row * 36), withAttributes: [.font: UIFont.systemFont(ofSize: 18)])
            }
        }
        try? data.write(to: pdf)
        let files = [
            photo("IMG_2418.JPG", sky: UIColor(red: 0.53, green: 0.72, blue: 0.9, alpha: 1), sea: UIColor(red: 0.16, green: 0.38, blue: 0.6, alpha: 1)),
            photo("IMG_2419.JPG", sky: UIColor(red: 0.95, green: 0.75, blue: 0.5, alpha: 1), sea: UIColor(red: 0.2, green: 0.45, blue: 0.4, alpha: 1)),
            pdf,
        ]
        return files.map { url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init)
            return ShareItem(name: url.lastPathComponent, size: size, file: url, kind: ShareItem.kind(for: url.lastPathComponent))
        }
    }
}
#endif

#if DEBUG
/// Drawn pictures for sample icons. Not photographs of anyone.
enum SampleArt {
    static func landscape() -> Data? { draw(CGSize(width: 320, height: 200)) { context, size in
        UIColor(red: 0.20, green: 0.45, blue: 0.72, alpha: 1).setFill()
        context.fill(CGRect(origin: .zero, size: size))
        UIColor(red: 0.95, green: 0.78, blue: 0.35, alpha: 1).setFill()
        context.cgContext.fillEllipse(in: CGRect(x: size.width * 0.62, y: size.height * 0.18, width: 48, height: 48))
    } }

    static func avatar() -> Data? { draw(CGSize(width: 128, height: 128)) { context, size in
        UIColor(red: 0.12, green: 0.45, blue: 0.62, alpha: 1).setFill()
        context.fill(CGRect(origin: .zero, size: size))
        UIColor.white.setFill()
        context.cgContext.fillEllipse(in: CGRect(x: 40, y: 28, width: 48, height: 48))
        context.fill(CGRect(x: 28, y: 84, width: 72, height: 44))
    } }

    static func crew() -> Data? { draw(CGSize(width: 128, height: 128)) { context, size in
        UIColor(red: 0.75, green: 0.32, blue: 0.22, alpha: 1).setFill()
        context.fill(CGRect(origin: .zero, size: size))
        UIColor.white.setFill()
        context.cgContext.fillEllipse(in: CGRect(x: 24, y: 36, width: 32, height: 32))
        context.cgContext.fillEllipse(in: CGRect(x: 72, y: 36, width: 32, height: 32))
    } }

    /// Opaque, square, and not white at the corners, so it is a valid site icon.
    static func site() -> Data? { draw(CGSize(width: 64, height: 64)) { context, size in
        UIColor(red: 0.10, green: 0.36, blue: 0.72, alpha: 1).setFill()
        context.fill(CGRect(origin: .zero, size: size))
        UIColor.white.setFill()
        context.fill(CGRect(x: 18, y: 16, width: 28, height: 32))
    } }

    private static func draw(_ size: CGSize, _ body: (UIGraphicsImageRendererContext, CGSize) -> Void) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { body($0, size) }
        return image.jpegData(compressionQuality: 0.9)
    }
}

#endif
