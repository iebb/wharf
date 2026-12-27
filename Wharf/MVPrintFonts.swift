import CoreText
import UIKit

/// Poster Pop's extra themes measure and draw with the same 100-point face.
@MainActor enum MVPrintFonts {
    // Some of the Latin and Japanese files also contain Cyrillic or Greek.
    // Other scripts should still use a system face for the entire line.
    private static let otherScript = try? NSRegularExpression(
        pattern: #"[^\p{sc=Latin}\p{sc=Han}\p{sc=Hiragana}\p{sc=Katakana}\p{sc=Common}\p{sc=Inherited}]"#
    )

    /// `text` is the full visible line, including readings, not an individual tile.
    static func face(theme: Int, text: String, japanese: Bool, heavy: Bool = false) -> UIFont {
        let other = otherScript?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        if !other {
            if japanese, theme == 2 || theme == 18 || theme == 20 {
                // Share Horizon's single registration, including its whole-line fallback.
                return LyricMVDisplayFace.japaneseBlock(for: text)
            }
            let candidate = japanese ? japaneseFace(theme, heavy: heavy) : latinFace(theme, heavy: heavy)
            if let candidate, LyricMVDisplayFace.supports(text, in: candidate) { return candidate }
        }
        let serif = [5, 8, 11, 13, 19, 22].contains(theme)
        let names = serif ? ["HiraMinProN-W6", "HiraMinPro-W6", "YuMincho-Demibold"]
                          : ["HiraginoSans-W7", "HiraginoSans-W9", "HiraginoSans-W8", "HiraKakuStdN-W8", "HiraginoSans-W6"]
        for name in names {
            if let font = UIFont(name: name, size: 100), LyricMVDisplayFace.supports(text, in: font) { return font }
        }
        return .systemFont(ofSize: 100, weight: serif ? .semibold : .heavy)
    }

    /// Resolve once per reading, before it is divided into glyphs or columns.
    static func readingFace(theme: Int, text: String, base: UIFont) -> UIFont {
        guard !text.isEmpty else { return base }
        let face: UIFont? = switch theme {
        case 5: bundled("YuseiMagic-Regular")
        case 8: UIFont(name: "HiraMinProN-W6", size: 100) ?? UIFont(name: "HiraMinPro-W6", size: 100)
        case 0, 12: UIFont(name: "HiraginoSans-W6", size: 100)
        case 15: bundled("ZenKakuGothicNew-Black")
        default: base
        }
        if let face, LyricMVDisplayFace.supports(text, in: face) { return face }
        return UIFont(name: "HiraginoSans-W6", size: 100) ?? .systemFont(ofSize: 100, weight: .semibold)
    }

    private static func japaneseFace(_ theme: Int, heavy: Bool) -> UIFont? {
        switch theme {
        case 3, 9, 21: bundled("ZenKakuGothicNew-Black")
        case 4: bundled("ReggaeOne-Regular")
        case 5: bundled("ZenKurenaido-Regular")
        case 6, 16: bundled("ZenMaruGothic-Black")
        case 7: bundled("RocknRollOne-Regular")
        case 8: UIFont(name: "HiraMinProN-W3", size: 100)
        case 10: bundled("Stick-Regular")
        case 11: bundled("YujiBoku-Regular")
        case 12: bundled("DotGothic16-Regular")
        case 13, 19: UIFont(name: "HiraMinProN-W6", size: 100)
        case 14: bundled("YuseiMagic-Regular")
        case 15: bundled(heavy ? "ZenKakuGothicNew-Black" : "ZenKakuGothicNew-Light")
        case 17, 23: UIFont(name: "HiraginoSans-W6", size: 100)
        case 22: bundled("KaiseiDecol-Bold")
        case 24: bundled("PottaOne-Regular")
        default: nil
        }
    }

    private static func latinFace(_ theme: Int, heavy: Bool) -> UIFont? {
        switch theme {
        case 2, 21: bundled("BowlbyOne-Regular")
        case 3: bundled("Righteous-Regular")
        case 4: bundled("FugazOne-Regular")
        case 5: bundled("SpecialElite-Regular")
        case 6: bundled("Chango-Regular")
        case 7: bundled("Unbounded-Regular", weight: 900)
        case 8: bundled("CormorantGaramond-LightItalic", weight: 400)
        case 9: bundled("SixCaps")
        case 10: bundled("LondrinaSolid-Regular")
        case 11: bundled("KaushanScript-Regular")
        case 12: bundled("PixelifySans-Regular", weight: 400)
        case 13: bundled("AbrilFatface-Regular")
        case 14: bundled("Pacifico-Regular")
        case 15: bundled("Inter-Regular", weight: heavy ? 900 : 200)
        case 16: bundled("Baloo2-Regular", weight: 800)
        case 17: bundled("SpaceMono-Bold")
        case 18: bundled("Bungee-Regular")
        case 19: bundled("Gloock-Regular")
        case 20: bundled("Archivo-SemiBold", weight: 900, width: 125)
        case 22: bundled("Limelight-Regular")
        case 23: bundled("Inter-Regular", weight: 700)
        case 24: bundled("Bangers-Regular")
        default: nil
        }
    }

    // Register only the requested files. A variable file such as Inter is shared
    // by several cuts; never register it a second time when switching weights.
    private static var registered: [String: UIFont] = [:]

    private static func bundled(_ name: String, weight: Int? = nil, width: Int? = nil) -> UIFont? {
        if registered[name] == nil {
            guard let url = Bundle.main.url(forResource: "Poster-" + name, withExtension: "ttf"),
                  CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil),
                  let font = UIFont(name: name, size: 100) else { return nil }
            registered[name] = font
        }
        guard let base = registered[name] else { return nil }
        guard let weight else { return base }
        // OpenType fvar design coordinates, not UIKit's normalized UIFont.Weight.
        var values = [0x77676874: weight] // wght
        if let width { values[0x77647468] = width } // wdth
        let variation = UIFontDescriptor.AttributeName(rawValue: kCTFontVariationAttribute as String)
        let descriptor = base.fontDescriptor.addingAttributes([variation: values])
        return UIFont(descriptor: descriptor, size: 100)
    }
}

extension MVPrintFonts {
    /// The same regular cut shapes both rows and every state. The live mark
    /// adds a fine stroke in place, never a different advance or tracking.
    static func singing(theme: Int, text: String) -> UIFont {
        let regular = UIFont.systemFont(ofSize: 100, weight: .regular)
        guard theme > 0 else { return regular }
        let serif = [5, 8, 11, 13, 19, 22].contains(theme)
        let japanese = text.contains { $0.unicodeScalars.contains { $0.properties.isIdeographic } || LyricAnnotation.isKana($0) }
        if japanese {
            let name = serif ? "HiraMinProN-W3" : ([1, 9, 18, 23].contains(theme) ? "HiraginoSans-W4" : "HiraginoSans-W3")
            return UIFont(name: name, size: 100) ?? regular
        }
        let face: UIFont? = switch theme {
        case 1, 2, 18, 23: bundled("Inter-Regular", weight: 490)
        case 3, 6, 9, 20: bundled("Archivo-SemiBold", weight: 465, width: 102)
        case 4, 12, 17: UIFont.monospacedSystemFont(ofSize: 100, weight: .regular)
        case 5, 11, 19: UIFont(name: "Georgia", size: 100)
        case 7, 14, 16, 21: bundled("Baloo2-Regular", weight: 480)
        case 8, 13, 22: UIFont(name: "Baskerville", size: 100)
        case 10, 15, 24: bundled("Inter-Regular", weight: 430)
        default: regular
        }
        return face.flatMap { LyricMVDisplayFace.supports(text, in: $0) ? $0 : nil } ?? regular
    }
}
