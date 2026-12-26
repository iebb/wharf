import CoreText
import Testing
import UIKit
@testable import Wharf

@Suite @MainActor struct MVPrintFontsTests {
    @Test func everyThemeUsesItsBundledFaceAndShipsItsNotice() throws {
        let noticeURL = try #require(Bundle.main.url(forResource: "Poster-Licences", withExtension: "txt"))
        let notices = try String(contentsOf: noticeURL, encoding: .utf8)
        #expect(LicencesView.notice.contains(notices))
        #expect(notices.components(separatedBy: "SIL OPEN FONT LICENSE Version 1.1").count - 1 == 32)
        #expect(notices.components(separatedBy: "OTHER DEALINGS IN THE FONT SOFTWARE.").count - 1 == 32)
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
