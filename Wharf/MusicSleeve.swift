import SwiftUI

/// A passive, fully decoded picture. No task, placeholder swap animation or
/// independent state: every surface draws the current recording or nothing.
struct MusicSleeve: View {
    let image: UIImage?
    let side: CGFloat
    let radius: CGFloat
    var raised = false
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        shape.fill(WharfColor.accent.opacity(colorScheme == .dark ? 0.16 : 0.085))
            .overlay {
                if let image {
                    // A tiny attachment stays centred inside a fixed sleeve.
                    // Non-square embedded art is never cropped or stretched.
                    let pixels = max(image.size.width, image.size.height) * image.scale
                    // A preview is sized in physical pixels. A full, bounded
                    // player decode may span the entire well on large iPads.
                    let edge = pixels >= 640 ? side : min(side, pixels / max(1, displayScale))
                    Image(uiImage: image).resizable().scaledToFit()
                        .frame(width: edge, height: edge)
                        .clipShape(RoundedRectangle(cornerRadius: edge < side ? min(9, radius) : 0, style: .continuous))
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: min(86, side * 0.42), weight: .medium))
                        .foregroundStyle(WharfColor.accent)
                }
            }
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color(.separator), lineWidth: contrast == .increased ? 1 : 0.5))
            .frame(width: side, height: side)
            .shadow(color: .black.opacity(raised && image != nil ? 0.14 : 0), radius: raised ? 16 : 0, y: raised ? 8 : 0)
            .accessibilityHidden(true)
    }
}
