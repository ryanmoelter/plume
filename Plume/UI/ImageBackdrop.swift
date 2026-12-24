import AppKit
import QuartzCore
import SwiftUI

/// What an image is drawn over and inside: a checkerboard, so transparent
/// pixels show, and an edge, so one the color of the page does.
struct ImageBackdrop: Equatable {
    static let checkSize: CGFloat = 8
    static let edgeWidth: CGFloat = 1

    var background: NSColor
    var check: NSColor
    var edge: NSColor

    init(background: NSColor, check: NSColor, edge: NSColor) {
        self.background = background
        self.check = check
        self.edge = edge
    }

    init(palette colors: Palette) {
        self.init(
            background: colors.background.map { NSColor($0) } ?? .textBackgroundColor,
            check: NSColor(colors.foreground.opacity(0.07)),
            edge: NSColor(colors.divider)
        )
    }

    /// A pattern color that repeats every two checks.
    var checkerboard: NSColor {
        let size = Self.checkSize
        return NSColor(patternImage: NSImage(size: NSSize(width: size * 2, height: size * 2), flipped: false) { [background, check] rect in
            background.setFill()
            rect.fill()
            check.setFill()
            NSRect(x: 0, y: 0, width: size, height: size).fill(using: .sourceOver)
            NSRect(x: size, y: size, width: size, height: size).fill(using: .sourceOver)
            return true
        })
    }
}

/// The dissolve from one version of an image file to the next.
enum ImageCrossfade {
    static let duration: CFTimeInterval = 0.15

    /// Call before changing what `layer` shows, in the same turn.
    static func begin(on layer: CALayer?) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let transition = CATransition()
        transition.type = .fade
        transition.duration = duration
        // A frame drawn before the transition's start time would show the new image.
        transition.fillMode = .backwards
        layer?.add(transition, forKey: kCATransition)
    }
}
