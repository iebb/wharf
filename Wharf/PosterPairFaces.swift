import CoreText
import UIKit

@MainActor enum PosterPairFaces {
    // Resource names identify the file's default PostScript face, not the
    // requested weight. For example MPLUS1-Thin includes weights 100…900.
    private enum Cuts {
        case files(String, String? = nil)
        case variable(String, Int, Int)
    }

    private static func japanese(_ style: Int) -> Cuts? {
        switch style {
        case 1, 3, 9, 15, 21: .files("ZenKakuGothicNew-Regular", "ZenKakuGothicNew-Bold")
        case 2, 17: .variable("MPLUS1-Thin", 400, 600)
        case 4, 24: .files("YuseiMagic-Regular")
        case 5: .files("ZenKurenaido-Regular")
        case 6, 7, 16, 18: .files("ZenMaruGothic-Regular", "ZenMaruGothic-Bold")
        case 10: .files("Stick-Regular")
        case 11: .files("YujiSyuku-Regular")
        case 12: .files("DotGothic16-Regular")
        case 14: .files("Yomogi-Regular")
        case 20: .variable("MPLUS1-Thin", 500, 600)
        case 22: .files("KaiseiDecol-Regular", "KaiseiDecol-Bold")
        default: nil // 8, 13, 19: Hiragino Mincho ProN; 23: Hiragino Sans
        }
    }

    private static func latin(_ style: Int) -> Cuts? {
        switch style {
        case 1: .variable("Jost-Regular", 400, 600)
        case 2: .variable("ArchivoNarrow-Regular", 400, 600)
        case 3: .variable("JosefinSans-Thin", 400, 600)
        case 4: .files("Kalam-Regular", "Kalam-Bold")
        case 5: .files("SpecialElite-Regular")
        case 6: .variable("Quicksand-Light", 500, 700)
        case 7: .variable("Comfortaa-Regular", 400, 700)
        case 8: .variable("CormorantGaramond-LightItalic", 400, 600)
        case 9: .variable("Antonio-Regular", 300, 500)
        case 10: .files("LondrinaSolid-Light", "LondrinaSolid-Regular")
        case 11: .files("MarckScript-Regular")
        case 12: .files("PixelifySans-Regular")
        case 13: .variable("PlayfairDisplay-Regular", 400, 700)
        case 14: .variable("DancingScript-Regular", 400, 700)
        case 15: .variable("Inter-Regular", 300, 600)
        case 16: .variable("Nunito-ExtraLight", 400, 700)
        case 17: .files("IBMPlexMono-Regular", "IBMPlexMono-SemiBold")
        case 18: .variable("Overpass-Regular", 400, 700)
        case 19: .variable("BodoniModa-Regular", 400, 700)
        case 20: .variable("Outfit-Thin", 400, 600)
        case 21: .variable("Manrope-ExtraLight", 400, 700)
        case 22: .variable("LibreCaslonText-Regular", 400, 700)
        case 23: .variable("Inter-Regular", 400, 600)
        case 24: .files("ComicNeue-Regular", "ComicNeue-Bold")
        default: nil
        }
    }

    // Cache unmodified descriptors, not instances with a previous style's
    // coordinates. Leave process-wide registration to the legacy renderer.
    private static var descriptors = [String: CTFontDescriptor]()

    // A cold Japanese font can occupy more than one frame. Read only local
    // type resources off the drawing path; never register fonts globally.
    // CTFontDescriptor is immutable. The descriptor table itself stays on
    // the main actor, including lookups by the synchronous layout fallback.
    private struct Prepared: @unchecked Sendable {
        let files: [String: CTFontDescriptor]
    }
    private static var prepared = Set<Int>()

    static func prepare(style: Int) async {
        guard !prepared.contains(style) else { return }
        var needs: [String: [Int]] = [:]
        for cut in [latin(style), japanese(style), style == 5 ? japanese(1) : nil] {
            switch cut {
            case let .files(a, b):
                needs[a] = []
                if let b { needs[b] = [] }
            case let .variable(name, a, b): needs[name] = [a, b]
            case nil: break
            }
        }
        let files = needs.filter { descriptors[$0.key] == nil }
        let family = japanese(style) == nil ? ([8, 13, 19].contains(style) ? "HiraMinProN" : "HiraginoSans") : nil
        let loader = Task.detached(priority: .userInitiated) { () -> Prepared in
            // Shaping primes the face tables, not just the file directory.
            func open(_ face: CTFont, _ text: String) {
                let sample = NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): face])
                let line = CTLineCreateWithAttributedString(sample)
                _ = CTLineGetTypographicBounds(line, nil, nil, nil)
            }
            var found = [String: CTFontDescriptor]()
            for (name, weights) in files {
                guard !Task.isCancelled, let face = resource(name) else { continue }
                found[name] = face
                if weights.isEmpty { open(CTFontCreateWithFontDescriptor(face, 100, nil), "A") }
                for weight in weights {
                    let cut = CTFontDescriptorCreateCopyWithVariation(face, NSNumber(value: 0x77676874), CGFloat(weight))
                    open(CTFontCreateWithFontDescriptor(cut, 100, nil), "A")
                }
            }
            if let family, !Task.isCancelled {
                for suffix in ["-W3", "-W6"] {
                    open(CTFontCreateWithName((family + suffix) as CFString, 100, nil), "字")
                }
            }
            return Prepared(files: found)
        }
        let result = await withTaskCancellationHandler { await loader.value } onCancel: { loader.cancel() }
        descriptors.merge(result.files) { old, _ in old }
        if !Task.isCancelled { prepared.insert(style) }
    }

    nonisolated private static func resource(_ name: String) -> CTFontDescriptor? {
        guard let url = Bundle.main.url(forResource: "Poster-" + name, withExtension: "ttf"),
              let faces = CTFontManagerCreateFontDescriptorsFromURL(url as CFURL) as? [CTFontDescriptor] else { return nil }
        return faces.first
    }

    private static func descriptor(_ name: String) -> CTFontDescriptor? {
        if let cached = descriptors[name] { return cached }
        guard let face = resource(name) else { return nil }
        descriptors[name] = face
        return face
    }

    private static func bundled(_ name: String, size: CGFloat, weight: Int? = nil) -> UIFont? {
        guard let base = descriptor(name) else { return nil }
        // A variable file may enumerate its lightest named instance first.
        // Bind the coordinate even when it is also the file's axis default.
        guard let weight else {
            let font = CTFontCreateWithFontDescriptor(base, size, nil) as UIFont
            if font.fontName == name { return font }
            // A named instance can have a different PostScript name.
            let url = CTFontCopyAttribute(font as CTFont, kCTFontURLAttribute) as? URL
            return url?.lastPathComponent == "Poster-" + name + ".ttf" ? font : nil
        }
        let axis = NSNumber(value: 0x77676874) // OpenType wght, not normalized UIFont.Weight
        var cut = CTFontDescriptorCreateCopyWithVariation(base, axis, CGFloat(weight))
        if name == "BodoniModa-Regular" {
            // Sleeve is measured at a reusable 100 pt em, not the intended
            // optical size. Pin the text cut on both weights before shaping.
            let optical = NSNumber(value: 0x6f70737a) // opsz
            // Without this override Core Text silently replaces the
            // coordinate with the em (clamped to the font's display cut).
            let options = [kCTFontOpticalSizeAttribute as String: "none"] as CFDictionary
            cut = CTFontDescriptorCreateCopyWithAttributes(cut, options)
            cut = CTFontDescriptorCreateCopyWithVariation(cut, optical, 11)
        }
        let font = CTFontCreateWithFontDescriptor(cut, size, nil)
        let axes = CTFontCopyVariation(font) as? [NSNumber: NSNumber]
        if let actual = axes?[axis] {
            guard abs(actual.doubleValue - Double(weight)) < 0.5 else { return nil }
        } else {
            // Core Text can omit the default coordinate. Only trust that
            // omission if the actual font reports this exact axis default.
            let ranges = CTFontCopyVariationAxes(font) as? [[String: Any]]
            let entry = ranges?.first { ($0[kCTFontVariationAxisIdentifierKey as String] as? NSNumber) == axis }
            guard let value = entry?[kCTFontVariationAxisDefaultValueKey as String] as? NSNumber,
                  abs(value.doubleValue - Double(weight)) < 0.5 else { return nil }
        }
        return font as UIFont
    }

    static func pair(route: Bool, content: String, size: CGFloat) -> (regular: UIFont, live: UIFont) {
        pair(style: route ? 23 : 14, content: content, size: size)
    }

    /// Pass the visible line and all its readings together. Resize this same
    /// pair for ruby rather than choosing again for each word or reading.
    static func pair(style: Int, content: String, size: CGFloat) -> (regular: UIFont, live: UIFont) {
        let characters = Array(content.utf16)
        var glyphs = [CGGlyph](repeating: 0, count: characters.count)
        func covers(_ font: UIFont) -> Bool {
            !characters.isEmpty && CTFontGetGlyphsForCharacters(font as CTFont, characters, &glyphs, characters.count)
        }

        let kanaOrHan = #"[\p{sc=Han}\p{sc=Hiragana}\p{sc=Katakana}ーｰ]"#
        let isJapanese = content.range(of: kanaOrHan, options: .regularExpression) != nil
        let nonLatin = #"[^\p{sc=Latin}\p{sc=Common}\p{sc=Inherited}]"#
        let cuts: Cuts?
        if isJapanese {
            cuts = japanese(style)
        } else {
            cuts = content.range(of: nonLatin, options: .regularExpression) == nil ? latin(style) : nil
        }
        switch cuts {
        case let .files(name, heavier):
            if let regular = bundled(name, size: size), covers(regular) {
                guard let heavier else { return (regular, regular) }
                if let live = bundled(heavier, size: size), covers(live) { return (regular, live) }
            }
        case let .variable(name, a, b):
            if let regular = bundled(name, size: size, weight: a), covers(regular),
               let live = bundled(name, size: size, weight: b), covers(live) { return (regular, live) }
        case nil: break
        }

        if isJapanese {
            let family = [8, 13, 19].contains(style) ? "HiraMinProN" : "HiraginoSans"
            if let regular = UIFont(name: family + "-W3", size: size), covers(regular),
               let live = UIFont(name: family + "-W6", size: size), covers(live) { return (regular, live) }
        }
        // Keep the entire line intact for system shaping, even for scripts
        // and emoji that require a cascade. Never mix in a partial poster face.
        let weight: UIFont.Weight = [1, 2, 3, 8, 15, 17, 20, 23].contains(style) ? .semibold : .bold
        return (.systemFont(ofSize: size), .systemFont(ofSize: size, weight: weight))
    }
}
