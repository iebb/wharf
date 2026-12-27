import CoreText
import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct MVPrintFontsTests {
    @Test func everyThemeUsesItsBundledFaceAndShipsItsNotice() throws {
        let noticeURL = try #require(Bundle.main.url(forResource: "Poster-Licences", withExtension: "txt"))
        let notices = try String(contentsOf: noticeURL, encoding: .utf8)
        #expect(LicencesView.notice.contains(notices))
        // 53 complete OFLs, four additional-cut references, and Special Elite's Apache licence.
        #expect(notices.components(separatedBy: "SIL OPEN FONT LICENSE Version 1.1").count - 1 == 53)
        #expect(notices.components(separatedBy: "OTHER DEALINGS IN THE FONT SOFTWARE.").count - 1 == 53)
        #expect(notices.components(separatedBy: "same copyright and full licence as").count - 1 == 4)
        #expect(notices.components(separatedBy: "Licence: Apache License 2.0").count - 1 == 1)
        #expect(notices.contains("Brian J. Bonislawsky DBA Astigmatic"))
        #expect(notices.contains("END OF TERMS AND CONDITIONS"))
        #expect(notices.contains("Reserved Font Name \"Chango\""))
        #expect(notices.contains("Reserved Font Name \"Londrina Solid\""))

        // Names are the TTFs' default PostScript names. Named variable instances
        // can have different fontName values, so compare the actual file URLs.
        let latin = [
            "BowlbyOne-Regular", "Righteous-Regular", "FugazOne-Regular", "SpecialElite-Regular",
            "Chango-Regular", "Unbounded-Regular", "CormorantGaramond-LightItalic", "SixCaps",
            "LondrinaSolid-Regular", "KaushanScript-Regular", "PixelifySans-Regular", "AbrilFatface-Regular",
            "Pacifico-Regular", "Inter-Regular", "Baloo2-Regular", "SpaceMono-Bold", "Bungee-Regular",
            "Gloock-Regular", "Archivo-SemiBold", "BowlbyOne-Regular", "Limelight-Regular", "Inter-Regular",
            "Bangers-Regular"
        ]
        let japanese = [
            2: "DelaGothicOne-Regular", 3: "ZenKakuGothicNew-Black", 4: "ReggaeOne-Regular",
            5: "ZenKurenaido-Regular", 6: "ZenMaruGothic-Black", 7: "RocknRollOne-Regular",
            9: "ZenKakuGothicNew-Black", 10: "Stick-Regular", 11: "YujiBoku-Regular",
            12: "DotGothic16-Regular", 14: "YuseiMagic-Regular", 15: "ZenKakuGothicNew-Light",
            16: "ZenMaruGothic-Black", 18: "DelaGothicOne-Regular", 20: "DelaGothicOne-Regular",
            21: "ZenKakuGothicNew-Black", 22: "KaiseiDecol-Bold", 24: "PottaOne-Regular"
        ]
        var seen = Set<String>()
        for theme in 2...24 {
            for ja in [false, true] {
                let text = ja ? "白い烏鵲が渡るうじゃくまだ光れ！海辺の青い窓" : "Wild ABC"
                let font = MVPrintFonts.face(theme: theme, text: text, japanese: ja)
                #expect(font.pointSize == 100)
                guard let name = ja ? japanese[theme] : latin[theme - 2] else { continue }
                let file = (name == "DelaGothicOne-Regular" ? "" : "Poster-") + name + ".ttf"
                let url = try #require(CTFontCopyAttribute(font as CTFont, kCTFontURLAttribute) as? URL)
                #expect(url.lastPathComponent == file)
                #expect(LyricMVDisplayFace.supports(text, in: font))
                #expect(notices.contains(file))
                seen.insert(file)
            }
        }
        #expect(seen.count == 34)
    }

    private enum PairSpec {
        case files(String, String? = nil)
        case variable(String, Int, Int)
        case native(String)
    }

    // A default instance may omit wght in CTFontCopyVariation. Read the
    // font's real axis default rather than assuming every file starts at 400.
    private func weight(of font: UIFont) throws -> Double {
        let tag = 0x77676874
        let values = CTFontCopyVariation(font as CTFont) as? [NSNumber: NSNumber]
        if let value = values?[NSNumber(value: tag)] { return value.doubleValue }
        let axes = try #require(CTFontCopyVariationAxes(font as CTFont) as? [[String: Any]])
        let weightAxis = axes.first { ($0[kCTFontVariationAxisIdentifierKey as String] as? NSNumber)?.intValue == tag }
        let value = try #require(weightAxis?[kCTFontVariationAxisDefaultValueKey as String] as? NSNumber)
        return value.doubleValue
    }

    @Test func sleeveKeepsTheTextCutWhenMeasuredAtDisplaySizes() throws {
        let optical = NSNumber(value: 0x6f70737a)
        for size: CGFloat in [27, 73, PosterPairText.em] {
            let pair = PosterPairFaces.pair(style: 19, content: "playing", size: size)
            for (font, expected) in [(pair.regular, 400.0), (pair.live, 700.0)] {
                let face = font as CTFont
                let axes = try #require(CTFontCopyVariationAxes(face) as? [[String: Any]])
                let axis = try #require(axes.first { ($0[kCTFontVariationAxisIdentifierKey as String] as? NSNumber) == optical })
                let values = CTFontCopyVariation(face) as? [NSNumber: NSNumber]
                let value = try #require(values?[optical] ?? axis[kCTFontVariationAxisDefaultValueKey as String] as? NSNumber)
                #expect(abs(value.doubleValue - 11) < 0.01, "Sleeve opsz at \(size): \(value)")
                let actual = try weight(of: font)
                #expect(abs(actual - expected) < 0.5)
            }
        }
    }

    @Test func allPosterPairsUseTheirOfflineCutsAndNotices() throws {
        let noticeURL = try #require(Bundle.main.url(forResource: "Poster-Licences", withExtension: "txt"))
        let notices = try String(contentsOf: noticeURL, encoding: .utf8)
        let kaku = PairSpec.files("ZenKakuGothicNew-Regular", "ZenKakuGothicNew-Bold")
        let maru = PairSpec.files("ZenMaruGothic-Regular", "ZenMaruGothic-Bold")
        let plus = PairSpec.variable("MPLUS1-Thin", 400, 600)
        let mincho = PairSpec.native("HiraMinProN")
        let sans = PairSpec.native("HiraginoSans")
        let pairs: [(style: Int, japanese: PairSpec, latin: PairSpec)] = [
            (1, kaku, .variable("Jost-Regular", 400, 600)),
            (2, plus, .variable("ArchivoNarrow-Regular", 400, 600)),
            (3, kaku, .variable("JosefinSans-Thin", 400, 600)),
            (4, .files("YuseiMagic-Regular"), .files("Kalam-Regular", "Kalam-Bold")),
            (5, .files("ZenKurenaido-Regular"), .files("SpecialElite-Regular")),
            (6, maru, .variable("Quicksand-Light", 500, 700)),
            (7, maru, .variable("Comfortaa-Regular", 400, 700)),
            (8, mincho, .variable("CormorantGaramond-LightItalic", 400, 600)),
            (9, kaku, .variable("Antonio-Regular", 300, 500)),
            (10, .files("Stick-Regular"), .files("LondrinaSolid-Light", "LondrinaSolid-Regular")),
            (11, .files("YujiSyuku-Regular"), .files("MarckScript-Regular")),
            (12, .files("DotGothic16-Regular"), .variable("PixelifySans-Regular", 400, 400)),
            (13, mincho, .variable("PlayfairDisplay-Regular", 400, 700)),
            (14, .files("Yomogi-Regular"), .variable("DancingScript-Regular", 400, 700)),
            (15, kaku, .variable("Inter-Regular", 300, 600)),
            (16, maru, .variable("Nunito-ExtraLight", 400, 700)),
            (17, plus, .files("IBMPlexMono-Regular", "IBMPlexMono-SemiBold")),
            (18, maru, .variable("Overpass-Regular", 400, 700)),
            (19, mincho, .variable("BodoniModa-Regular", 400, 700)),
            (20, .variable("MPLUS1-Thin", 500, 600), .variable("Outfit-Thin", 400, 600)),
            (21, kaku, .variable("Manrope-ExtraLight", 400, 700)),
            (22, .files("KaiseiDecol-Regular", "KaiseiDecol-Bold"), .variable("LibreCaslonText-Regular", 400, 700)),
            (23, sans, .variable("Inter-Regular", 400, 600)),
            (24, .files("YuseiMagic-Regular"), .files("ComicNeue-Regular", "ComicNeue-Bold"))
        ]
        #expect(pairs.map { $0.style } == Array(1...24))
        var seen = Set<String>()
        func checkBundle(_ font: UIFont, _ name: String) throws {
            let file = "Poster-" + name + ".ttf"
            let url = try #require(CTFontCopyAttribute(font as CTFont, kCTFontURLAttribute) as? URL)
            #expect(url.lastPathComponent == file)
            #expect(Bundle.main.url(forResource: "Poster-" + name, withExtension: "ttf") != nil)
            #expect(notices.contains("(in Wharf: \(file))"))
            seen.insert(file)
        }

        for (style, japanese, latin) in pairs {
            for (text, expected) in [("風の海辺かぜうみべ", japanese), ("Concert は明後日、駅前の喫茶店で。きっさてん", japanese),
                                     ("Crème brûlée, déjà vu! London 1984 — 03:37", latin)] {
                let pair = PosterPairFaces.pair(style: style, content: text, size: 73)
                for font in [pair.regular, pair.live] {
                    #expect(font.pointSize == 73)
                    #expect(LyricMVDisplayFace.supports(text, in: font), "Style \(style): \(text)")
                }
                switch expected {
                case let .native(name):
                    #expect(pair.regular.fontName == name + "-W3")
                    #expect(pair.live.fontName == name + "-W6")
                case let .files(regular, live):
                    try checkBundle(pair.regular, regular)
                    try checkBundle(pair.live, live ?? regular)
                    if live == nil { #expect(pair.regular == pair.live) }
                case let .variable(file, regular, live):
                    for (font, cut) in [(pair.regular, regular), (pair.live, live)] {
                        try checkBundle(font, file)
                        let actual = try weight(of: font)
                        #expect(abs(actual - Double(cut)) < 0.5, "Style \(style): \(file), wght \(cut)")
                    }
                }
                if style == 14 || style == 23 {
                    let original = PosterPairFaces.pair(route: style == 23, content: text, size: 73)
                    #expect(original.regular == pair.regular)
                    #expect(original.live == pair.live)
                }
            }
        }
        #expect(seen.count == 40)
    }

    @Test func missingGlyphRejectsBothPosterCutsForTheEntireLine() {
        for style in 1...24 {
            for line in ["Wild ABC", "風の海辺かぜうみべ"] {
                let original = PosterPairFaces.pair(style: style, content: line, size: 48)
                let mixed = line + "🪩"
                let fallback = PosterPairFaces.pair(style: style, content: mixed, size: 48)
                for (before, after) in [(original.regular, fallback.regular), (original.live, fallback.live)] {
                    #expect(!LyricMVDisplayFace.supports(mixed, in: before))
                    #expect(after.familyName == UIFont.systemFont(ofSize: 48).familyName, "Style \(style): \(mixed)")
                    #expect(after.familyName != before.familyName)
                    #expect(after.pointSize == 48)
                }
            }
        }
        // Real coverage gap within Japanese, not a script change: M PLUS 1
        // lacks 鵲. Neither the base nor its reading should keep a poster cut.
        for style in [2, 17, 20] {
            let pair = PosterPairFaces.pair(style: style, content: "白い烏鵲が渡るうじゃく", size: 100)
            for font in [pair.regular, pair.live] {
                #expect(!font.fontName.hasPrefix("MPLUS1"))
            }
        }
    }

    @Test func variableCutsKeepTheirOwnCoordinatesWhenSharingAFile() throws {
        for (theme, heavy, weight) in [(15, false, 200), (15, true, 900), (23, false, 700), (15, false, 200),
                                       (7, false, 900), (8, false, 400), (16, false, 800), (20, false, 900)] {
            let font = MVPrintFonts.face(theme: theme, text: "Wild", japanese: false, heavy: heavy)
            let axes = try #require(CTFontCopyVariation(font as CTFont) as? [NSNumber: NSNumber])
            #expect(axes[0x77676874]?.intValue == weight)
            if theme == 20 { #expect(axes[0x77647468]?.intValue == 125) }
        }
        let heavy = MVPrintFonts.face(theme: 15, text: "まだ", japanese: true, heavy: true)
        #expect(heavy.fontName == "ZenKakuGothicNew-Black")
    }

    @Test func oneMissingGlyphRejectsTheFaceForTheWholeLine() {
        for (theme, text, japanese) in [(2, "まだ", true), (11, "海辺", true), (15, "Wild", false)] {
            let supported = MVPrintFonts.face(theme: theme, text: text, japanese: japanese)
            let mixed = text + "🪩"
            #expect(!LyricMVDisplayFace.supports(mixed, in: supported))
            let fallback = MVPrintFonts.face(theme: theme, text: mixed, japanese: japanese)
            #expect(fallback.familyName != supported.familyName)
        }
        let cyrillic = MVPrintFonts.face(theme: 15, text: "Луна", japanese: false)
        #expect(!cyrillic.fontName.hasPrefix("Inter"))
    }
}
