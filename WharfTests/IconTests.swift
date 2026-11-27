import UIKit
import Testing
@testable import Wharf

struct IconPolicyTests {
    @Test func resolutionOrder() {
        let photo = Data([0x01])
        let site = Data([0x02])
        let account = Data([0x03])
        let symbol = SymbolIcon(symbol: "house.fill", hex: 0xB23A6B)
        let choice = IconChoice(photo: photo, symbol: symbol, site: site)
        let automatic = IconPolicy.automatic(service: .webdav, site: site, accountPhoto: nil)
        #expect(IconPolicy.resolved(choice: choice, automatic: automatic, kind: .webdav) == .photo(photo))

        var symbolOnly = choice
        symbolOnly.photo = nil
        #expect(IconPolicy.resolved(choice: symbolOnly, automatic: automatic, kind: .webdav) == .symbol(symbol))

        var bare = IconChoice()
        bare.site = site
        #expect(IconPolicy.resolved(choice: bare, automatic: IconPolicy.automatic(service: .webdav, site: site, accountPhoto: nil), kind: .webdav) == .site(site))
        #expect(IconPolicy.resolved(choice: IconChoice(), automatic: IconPolicy.automatic(service: .telegram, site: nil, accountPhoto: account), kind: .telegram) == .chat(account))
        #expect(IconPolicy.resolved(choice: IconChoice(), automatic: nil, kind: .smb) == .kind)
    }

    @Test func chatFallback() {
        let photo = Data([0x09])
        #expect(IconPolicy.chatAutomatic(photo: photo, title: "Harbour Crew", kind: .group, fallback: .telegram) == .chat(photo))
        #expect(IconPolicy.chatAutomatic(photo: nil, title: "Saved Messages", kind: .saved, fallback: .telegram) == .kind)
        #expect(IconPolicy.chatAutomatic(photo: nil, title: "Port News", kind: .channel, fallback: .telegram) == .initials("PN", PlaceKind.telegram.hex))
        #expect(Initials.of("Harbour") == "HA")
        #expect(Initials.of("a") == "A")
    }

    @Test func siteIconRules() {
        let opaque = raster(64, 64, corner: (40, 70, 140, 255))
        #expect(SiteIconRules.accepted(data: opaque))
        let clear = raster(64, 64, corner: (40, 70, 140, 0))
        #expect(SiteIconRules.accepted(data: clear))
        #expect(SiteIconRules.needsPlate(UIImage(data: clear)!.cgImage!))
        let white = raster(64, 64, corner: (255, 255, 255, 255))
        #expect(SiteIconRules.accepted(data: white))
        #expect(SiteIconRules.needsPlate(UIImage(data: white)!.cgImage!))
        let small = raster(16, 16, corner: (40, 70, 140, 255))
        #expect(!SiteIconRules.accepted(data: small))
        let wide = raster(64, 32, corner: (40, 70, 140, 255))
        #expect(SiteIconRules.accepted(data: wide))
        #expect(SiteIconRules.needsPlate(UIImage(data: wide)!.cgImage!))
        #expect(!SiteIconRules.accepted(data: Data(repeating: 0, count: SiteIconRules.maxBytes + 1)))
    }

    @Test func lyricsLookupMigratesTheOldKey() {
        let defaults = UserDefaults(suiteName: "lyrics-migration-\(UUID().uuidString)")!
        defaults.set(false, forKey: "lyrics.lookUpOnline")
        #expect(LyricsPreferences.storedLookup(defaults) == false)
        #expect(defaults.object(forKey: LyricsPreferences.lookupKey) as? Bool == false)
        defaults.set(true, forKey: LyricsPreferences.lookupKey)
        defaults.set(false, forKey: "lyrics.lookUpOnline")
        #expect(LyricsPreferences.storedLookup(defaults) == true)
    }

    @Test func customPhotoDownscalesAndPersists() throws {
        let source = image(size: 800, height: 400, corner: .red)
        let stored = try #require(CustomPhoto.stored(source))
        let image = try #require(UIImage(data: stored)?.cgImage)
        #expect(max(image.width, image.height) <= CustomPhoto.maxEdge)
        #expect(image.width == image.height)
        let choice = IconChoice(photo: stored, symbol: nil, site: nil)
        let again = try JSONDecoder().decode(IconChoice.self, from: JSONEncoder().encode(choice))
        #expect(again.photo == stored)
        #expect(again.custom == .photo(stored))
        _ = try #require(SharedContainer.url)
        let id = UUID()
        defer { PlaceIconStore.remove(id) }
        PlaceIconStore.save(choice, id: id)
        #expect(PlaceIconStore.load(id) == choice)
    }

    @Test func addConnectionSearch() {
        let all = ServiceSearch.matching(Service.verified, query: "")
        #expect(all.map(\.title) == all.map(\.title).sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        let ssh = ServiceSearch.matching(Service.verified, query: "ssh")
        #expect(ssh == [.sftp])
        let files = ServiceSearch.matching(Service.verified, query: "files on")
        #expect(files.contains(.smb))
        #expect(files.contains(.ftp))
        #expect(ServiceSearch.matching(Service.verified, query: "no-such-service").isEmpty)
    }

    @Test func siteIconLinksStayOnTheHost() {
        let html = """
        <html><head>
        <link rel="stylesheet" href="/app.css">
        <link rel="apple-touch-icon" href="/touch.png">
        <link href="https://cdn.example/favicon.ico" rel="icon">
        </head></html>
        """
        #expect(SiteIconFetcher.iconHrefs(html) == ["/touch.png", "https://cdn.example/favicon.ico"])
        let webdav = Connection(id: UUID(), name: "Docs", service: .webdav, address: "https://me@dav.example.com:8443/remote.php/dav", port: nil, user: "me", share: "", startFolder: "", guest: false, usesPrivateKey: false, hostKey: "", fingerprint: "", bucket: nil, region: nil)
        #expect(SiteIconFetcher.pageURL(webdav)?.absoluteString == "https://dav.example.com:8443/")
    }

    /// A 1× scale PNG so the corner pixels are exactly the ones the rule reads.
    private func raster(_ width: Int, _ height: Int, corner: (UInt8, UInt8, UInt8, UInt8)) -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for index in stride(from: 0, to: bytes.count, by: 4) {
            bytes[index] = 30
            bytes[index + 1] = 60
            bytes[index + 2] = 140
            bytes[index + 3] = 255
        }
        for (x, y) in [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1)] {
            let index = (y * width + x) * 4
            let alpha = Double(corner.3) / 255
            bytes[index] = UInt8(Double(corner.0) * alpha)
            bytes[index + 1] = UInt8(Double(corner.1) * alpha)
            bytes[index + 2] = UInt8(Double(corner.2) * alpha)
            bytes[index + 3] = corner.3
        }
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
              let png = UIImage(cgImage: image).pngData() else { return Data() }
        return png
    }

    private func image(size: Int, height: Int? = nil, corner: UIColor) -> Data {
        let h = height ?? size
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: h), format: format)
        let image = renderer.image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: size, height: h))
            corner.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return image.pngData() ?? Data()
    }
}
