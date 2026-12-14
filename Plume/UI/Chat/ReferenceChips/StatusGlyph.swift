import AppKit
import SwiftUI

/// A state mark: an SF Symbol, or a Linear started state's hand-drawn pie.
nonisolated enum StatusGlyph: Hashable, Sendable {
    case symbol(String)
    case linearProgress(LinearStartedProgress)

    /// An image tinted `color` for the caller to fit into a `side`-point
    /// square. A symbol's comes out larger than the square.
    @MainActor
    func image(side: CGFloat, color: NSColor) -> NSImage? {
        switch self {
        case .symbol(let name):
            NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: side, weight: .regular)
                    .applying(NSImage.SymbolConfiguration(paletteColors: [color])))
        case .linearProgress(let progress):
            LinearProgressGlyph.image(progress: progress, side: side, color: color)
        }
    }

    /// AppKit menus assign symbol images their own slot. Draw them into the same square as the progress image.
    @MainActor
    func menuImage(side: CGFloat, color: NSColor) -> NSImage? {
        guard case .symbol(let name) = self else { return image(side: side, color: color) }
        // A one-color palette fills both layers of checkmark.circle.fill. Tint the monochrome mask instead.
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: side, weight: .regular)) else { return nil }
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            let size = image.size
            let scale = min(rect.width / size.width, rect.height / size.height)
            let width = size.width * scale
            let height = size.height * scale
            image.draw(
                in: NSRect(x: rect.midX - width / 2, y: rect.midY - height / 2, width: width, height: height),
                from: .zero, operation: .sourceOver, fraction: 1
            )
            color.setFill()
            rect.fill(using: .sourceIn)
            context.endTransparencyLayer()
            return true
        }
    }
}

/// Takes the foreground style, like an `Image(systemName:)`.
struct StatusGlyphView: View {
    let glyph: StatusGlyph

    init(_ glyph: StatusGlyph) {
        self.glyph = glyph
    }

    var body: some View {
        switch glyph {
        case .symbol(let name): Image(systemName: name)
        case .linearProgress(let progress): LinearProgressGlyph(progress: progress)
        }
    }
}
