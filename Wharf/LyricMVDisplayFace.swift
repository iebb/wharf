import CoreText
import UIKit

@MainActor enum LyricMVDisplayFace {
    // google/fonts, ofl/delagothicone. Register once, only when a block line needs it.
    private static let dela: UIFont? = {
        let name = "DelaGothicOne-Regular"
        guard let url = Bundle.main.url(forResource: name, withExtension: "ttf"),
              CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil),
              let font = UIFont(name: name, size: 100), font.fontName == name else { return nil }
        return font
    }()

    /// Pass the entire line, including any readings that share its face.
    static func japaneseBlock(for line: String, size: CGFloat = 100) -> UIFont {
        if let dela, supports(line, in: dela) { return dela.withSize(size) }
        let fallbacks = ["HiraginoSans-W9", "HiraginoSans-W8", "HiraKakuStdN-W8",
                         "HiraginoSans-W7", "HiraginoSans-W6", "HiraKakuProN-W6"]
        for name in fallbacks {
            if let face = UIFont(name: name, size: size), supports(line, in: face) { return face }
        }
        return .systemFont(ofSize: size, weight: .black)
    }

    /// Check the face directly, before Core Text can silently cascade to a different font.
    static func supports(_ line: String, in font: UIFont) -> Bool {
        guard !line.isEmpty else { return false }
        let characters = Array(line.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        return CTFontGetGlyphsForCharacters(font as CTFont, characters, &glyphs, characters.count)
    }
}
