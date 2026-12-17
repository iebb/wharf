import ActivityKit
import Foundation
import SwiftUI
import WidgetKit

@main
struct WharfLyricsActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: WharfLyricsAttributes.self) { context in
            LyricsView(context: context, presentation: .lockScreen)
                .padding(14)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    LyricsView(context: context, presentation: .glyph)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    LyricsView(context: context, presentation: .companion)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    LyricsView(context: context, presentation: .expanded)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                }
            } compactLeading: {
                LyricsView(context: context, presentation: .glyph)
            } compactTrailing: {
                LyricsView(context: context, presentation: .word)
            } minimal: {
                LyricsView(context: context, presentation: .glyph)
            }
        }
        .supplementalActivityFamilies([.small])
    }
}

private struct LyricsView: View {
    enum Presentation { case lockScreen, expanded, glyph, companion, word }

    let context: ActivityViewContext<WharfLyricsAttributes>
    let presentation: Presentation
    @Environment(\.activityFamily) private var family
    @Environment(\.redactionReasons) private var redactions
    @Environment(\.isLuminanceReduced) private var reducedLuminance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var hideWords: Bool {
        !redactions.isEmpty || reducedLuminance || family == .small
    }

    private var status: Text? {
        if hideWords { return Text("Lyrics hidden") }
        if context.isStale { return Text("Lyrics not updating") }
        if context.state.paused { return Text("Paused") }
        return nil
    }

    private var accent: Color {
        if presentation == .lockScreen && scheme == .light {
            return Color(red: 0, green: 90/255, blue: 193/255)
        }
        return Color(red: 100/255, green: 169/255, blue: 1)
    }

    private var futureInk: Color {
        if presentation != .lockScreen { return Color(red: 197/255, green: 197/255, blue: 204/255) }
        if scheme == .dark {
            return contrast == .increased
                ? Color(red: 227/255, green: 227/255, blue: 232/255)
                : Color(red: 194/255, green: 195/255, blue: 202/255)
        }
        return contrast == .increased
            ? Color(red: 54/255, green: 56/255, blue: 63/255)
            : Color(red: 81/255, green: 84/255, blue: 94/255)
    }

    var body: some View {
        Group {
            switch presentation {
            case .glyph:
                glyph
            case .companion:
                companion
            case .word:
                compactWord
            case .expanded:
                if !hideWords {
                    if let status {
                        // The leading glyph already announces the status.
                        status.accessibilityHidden(true)
                    } else {
                        lines
                    }
                }
            case .lockScreen:
                if status == nil, context.state.current != nil || context.state.next != nil {
                    lines
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Wharf lyrics")
                } else {
                    HStack(spacing: 8) {
                        glyph
                        if !hideWords, let status {
                            status.accessibilityHidden(true)
                        }
                    }
                }
            }
        }
        .foregroundStyle(presentation == .lockScreen ? Color.primary : Color.white)
        .transaction { transaction in
            if reduceMotion || hideWords || context.isStale {
                transaction.disablesAnimations = true
                transaction.animation = nil
            }
        }
    }

    private var glyph: some View {
        Image(systemName: "quote.bubble.fill")
            .font(.system(size: 17))
            .foregroundStyle(accent)
            .accessibilityLabel("Wharf lyrics")
            .accessibilityValue(status ?? Text(""))
    }

    private var companion: some View {
        Image(systemName: !hideWords && !context.isStale && context.state.paused ? "pause.fill" : "waveform")
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(futureInk)
            .accessibilityHidden(true)
    }

    // Only build lyric text and its accessibility tree when it can be displayed.
    private var lines: some View {
        HStack(alignment: .top, spacing: 8) {
            if let current = context.state.current {
                Capsule()
                    .fill(accent)
                    .frame(width: 3, height: 18)
                    .padding(.top, 3)
                    .accessibilityHidden(true)
                let headline = Text(verbatim: current)
                    .font(.title3.bold())
                    .lineLimit(2)
                    .privacySensitive()
                if let next = context.state.next {
                    ViewThatFits(in: .vertical) {
                        VStack(alignment: .leading, spacing: 4) {
                            headline
                            Text(verbatim: next)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(futureInk)
                                .lineLimit(1)
                                .accessibilityLabel("Next: \(next)")
                                .privacySensitive()
                        }
                        headline
                    }
                } else {
                    headline
                }
            } else if let next = context.state.next {
                Text("Next: \(next)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(futureInk)
                    .lineLimit(1)
                    .privacySensitive()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var compactWord: some View {
        if status == nil, let current = context.state.current, let word = openingWord(in: current) {
            ViewThatFits(in: .horizontal) {
                Text(verbatim: word)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .privacySensitive()
                companion
            }
        } else {
            companion
        }
    }

    private func openingWord(in line: String) -> String? {
        var word: String?
        line.enumerateSubstrings(in: line.startIndex..<line.endIndex, options: [.byWords, .localized]) { substring, _, _, stop in
            word = substring
            stop = true
        }
        return word
    }
}
