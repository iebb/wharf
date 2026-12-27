import Runestone
import Testing
import UIKit
@testable import Wharf

@MainActor
struct EditorFindHighlightTests {
    private let theme: any Runestone.Theme = WharfEditorTheme(contentSize: .large)
    private let range = ("/// Reports progress." as NSString).range(of: "progress")

    @Test func preservesSearchRolesAndClearsTheOverride() throws {
        let selected = try #require(theme.highlightedRange(forFoundTextRange: range, ofStyle: .highlighted))
        let other = try #require(theme.highlightedRange(forFoundTextRange: range, ofStyle: .found))
        #expect(selected.range == range)
        #expect(other.range == range)
        #expect(selected.presentationRole == .selectedSearchResult)
        #expect(other.presentationRole == .foundSearchResult)
        #expect(theme.highlightedRange(forFoundTextRange: range, ofStyle: .normal) == nil)
    }

    @Test(arguments: [UIUserInterfaceStyle.light, .dark], [UIAccessibilityContrast.normal, .high])
    func allMatchesOverrideSyntaxWithReadableText(appearance: UIUserInterfaceStyle, contrast: UIAccessibilityContrast) throws {
        let traits = UITraitCollection {
            $0.userInterfaceStyle = appearance
            $0.accessibilityContrast = contrast
        }
        for style in [UITextSearchFoundTextStyle.highlighted, .found] {
            let match = try #require(theme.highlightedRange(forFoundTextRange: range, ofStyle: style))
            let text = try #require(match.foregroundColor).resolvedColor(with: traits)
            let highlight = match.color.resolvedColor(with: traits)
            #expect(text.cgColor.alpha == 1)
            #expect(abs(highlight.cgColor.alpha - (style == .found ? 0.2 : 1)) < 0.01)
            for background in [UIColor.systemBackground, theme.selectedLineBackgroundColor] {
                let ink = try luminance(text)
                let fill = try luminance(highlight, over: background.resolvedColor(with: traits))
                #expect((max(ink, fill) + 0.05) / (min(ink, fill) + 0.05) >= 7)
            }
        }
    }

    private func luminance(_ color: UIColor, over surface: UIColor = .black) throws -> Double {
        func components(_ color: UIColor) throws -> (rgb: SIMD3<Double>, alpha: Double) {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            let converted = color.getRed(&r, green: &g, blue: &b, alpha: &a)
            try #require(converted)
            return (SIMD3(Double(r), Double(g), Double(b)), Double(a))
        }
        func linear(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let layer = try components(color)
        let base = try components(surface)
        let rgb = layer.rgb * layer.alpha + base.rgb * (1 - layer.alpha)
        return 0.2126 * linear(rgb.x) + 0.7152 * linear(rgb.y) + 0.0722 * linear(rgb.z)
    }
}
