import SwiftUI
import Testing
import UIKit
@testable import Wharf

@MainActor
struct BrowserReadabilityTests {
    private struct CachedRowPreview: View {
        @AccessibilityFocusState private var focus: UUID?
        let track = CachedMusicTrack(id: UUID(), filename: "Crosswind.m4a", insertedAt: .now,
                                     title: "Crosswind", artist: "The Moorings", duration: nil, thumbnail: nil)

        var body: some View {
            CachedMusicRow(track: track, width: 380, play: nil, focus: $focus) {}
                .frame(width: 380)
                .background(Color.white)
                .environment(\.colorScheme, .light)
                .environment(\.layoutDirection, .leftToRight)
                .dynamicTypeSize(.large)
        }
    }

    @Test func cachedTitleDoesNotInheritMutedMetadataInk() throws {
        // Render the real stack: testing Color.primary alone misses inherited .primary.
        let renderer = ImageRenderer(content: CachedRowPreview())
        renderer.scale = 2
        let image = try #require(renderer.cgImage)
        // Only the two lines of text, never the cover or trailing button.
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let height = image.height / 2
        func darkestInk(y: Int) throws -> UInt8 {
            let line = try #require(image.cropping(to: CGRect(x: 128, y: y, width: 360, height: height)))
            var pixels = [UInt8](repeating: 255, count: line.width * line.height * 4)
            try pixels.withUnsafeMutableBytes { bytes in
                let context = try #require(CGContext(data: bytes.baseAddress, width: line.width, height: line.height,
                                                     bitsPerComponent: 8, bytesPerRow: line.width * 4,
                                                     space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
                context.draw(line, in: CGRect(x: 0, y: 0, width: line.width, height: line.height))
            }
            return try #require(pixels.min())
        }
        let title = try darkestInk(y: 0)
        let artist = try darkestInk(y: height)
        #expect(title < 40)
        #expect((65...125).contains(artist))
    }

    @Test func dockHintContrastAgainstLightAndDarkGlass() {
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let color = WharfColor.mutedForegroundUIColor.resolvedColor(with: traits)
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            let converted = color.getRed(&r, green: &g, blue: &b, alpha: &a)
            #expect(converted)
            #expect(a == 1)
            let ink = LyricMVPalette.Swatch(red: Double(r), green: Double(g), blue: Double(b))
            let glass = (style == .light ? 253.0 : 32.0) / 255
            #expect(ink.contrast(with: .init(red: glass, green: glass, blue: glass)) >= 4.5)
        }
    }

    @Test func telegramCopyReasonIncludesRestrictionsLearnedAfterListing() {
        let file = EngineItem(name: "Track.m4a", path: "message", isDir: false, size: 10, hasSize: true)
        var row = TelegramRow(item: file, kind: .file, readOnly: true)
        #expect(!row.copyRestricted(downloadProtected: ["other"]))
        #expect(row.copyRestricted(downloadProtected: [row.id]))
        row.protected = true
        #expect(row.copyRestricted(downloadProtected: []))
        row.protected = false
        row.item.audio = EngineAudioMetadata(title: nil, artist: nil, duration: nil, artworkKey: nil, allowsPlaylist: false)
        #expect(row.copyRestricted(downloadProtected: []))
        row.item.audio?.allowsPlaylist = true
        #expect(!row.copyRestricted(downloadProtected: []))
    }

    @Test func pausedIsNotAudibleOrAPlayAction() {
        #expect(PlaybackIndicator.symbol(playing: false) == "pause.fill")
        #expect(PlaybackIndicator.symbol(playing: true) == "waveform")
    }

    @Test func homeGridReservesAddressWidthWithoutLosingPhoneColumns() {
        // 13-inch landscape, 320 pt sidebar and 16 pt margins on either side.
        #expect(HomeGridTile.columnCount(width: 1376 - 320 - 32, regularWidth: true) == 4)
        #expect(HomeGridTile.columnCount(width: 412, regularWidth: true) == 2)
        #expect(HomeGridTile.columnCount(width: 411, regularWidth: true) == 1)
        #expect(HomeGridTile.columnCount(width: 320 - 32, regularWidth: false) == 2)
        #expect(HomeGridTile.columnCount(width: 440 - 32, regularWidth: false) == 2)
    }
}
