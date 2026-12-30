import AppKit
import Observation

/// The zoom a file tab's image opens at, kept by its `FileMediaDocument` so it
/// outlives the views. Two windows can show one tab, each zoomed its own way.
@MainActor
final class FileImageSavedZoom {
    /// Where the user last left the image in any window. Nil while fitted.
    fileprivate(set) var position: FileImageZoom.Position?
    private let views = NSHashTable<FileImageZoom>.weakObjects()

    /// The zoom of a view on screen, the key window's first.
    var onScreen: FileImageZoom? {
        let shown = views.allObjects.filter { $0.scrollView?.window != nil }
        return shown.first { $0.scrollView?.window?.isKeyWindow == true } ?? shown.first
    }

    fileprivate func add(_ zoom: FileImageZoom) { views.add(zoom) }
}

/// How far one view of an image is zoomed. A zoom of 1 draws the image at its
/// natural size.
@MainActor
@Observable
final class FileImageZoom {
    struct Position: Equatable {
        var magnification: CGFloat
        /// In the image's own points, from its top left.
        var center: CGPoint
        /// The image it belongs to: a differently sized one starts fitted.
        var pixelSize: CGSize
        var naturalSize: CGSize
    }

    private(set) var percent = 100
    private(set) var isFitted = true

    /// Nil while fitted.
    @ObservationIgnored private(set) var position: Position?
    @ObservationIgnored weak var scrollView: FileImageScrollView?
    @ObservationIgnored private let saved: FileImageSavedZoom

    init(saved: FileImageSavedZoom = FileImageSavedZoom()) {
        self.saved = saved
        position = saved.position
        saved.add(self)
    }

    /// `byUser` false for a move that a resize or a reload made, which another
    /// window's zoom should outlive.
    func move(to position: Position?, byUser: Bool) {
        self.position = position
        if byUser { saved.position = position }
    }

    func update(magnification: CGFloat, isFitted: Bool) {
        let percent = Int((magnification * 100).rounded())
        if percent != self.percent { self.percent = percent }
        if isFitted != self.isFitted { self.isFitted = isFitted }
    }
}

/// The arithmetic of zooming, apart from the view that does it.
nonisolated enum FileImageZoomMath {
    static let maximum: CGFloat = 8
    static let step: CGFloat = 2.squareRoot()
    /// The gap a fitted image keeps from its tab's edges.
    static let padding: CGFloat = Spacing.l

    /// The zoom at which the whole image shows, never above its natural size.
    static func fit(_ image: CGSize, in viewport: CGSize) -> CGFloat {
        guard image.width > 0, image.height > 0 else { return 1 }
        let width = max(viewport.width - padding * 2, 1), height = max(viewport.height - padding * 2, 1)
        return min(1, width / image.width, height / image.height)
    }

    static func clamped(_ zoom: CGFloat, fit: CGFloat) -> CGFloat {
        min(max(zoom, fit), maximum)
    }

    static func isFitted(_ zoom: CGFloat, fit: CGFloat) -> Bool {
        zoom <= fit * 1.001
    }

    /// One keyboard step, stopping at 100% on the way past.
    static func stepped(_ zoom: CGFloat, zoomingIn: Bool, fit: CGFloat) -> CGFloat {
        let next = zoomingIn ? zoom * step : zoom / step
        let nearlyOne: ClosedRange<CGFloat> = 0.999...1.001
        if !nearlyOne.contains(zoom), (zoom < 1) != (next < 1) || nearlyOne.contains(next) { return clamped(1, fit: fit) }
        return clamped(next, fit: fit)
    }

    /// Where a double-click goes: back to fit when zoomed, otherwise to 100%,
    /// or to 200% for an image that already fits at 100%.
    static func toggled(_ zoom: CGFloat, fit: CGFloat) -> CGFloat {
        guard isFitted(zoom, fit: fit) else { return fit }
        return isFitted(1, fit: fit) ? 2 : 1
    }

    /// The point to center so that `anchor` stays where it is on screen.
    /// `visible` is the part of the image on screen before the zoom.
    static func center(keeping anchor: CGPoint, visible: CGRect, from zoom: CGFloat, to target: CGFloat) -> CGPoint {
        let ratio = zoom / target
        return CGPoint(
            x: anchor.x + (visible.midX - anchor.x) * ratio,
            y: anchor.y + (visible.midY - anchor.y) * ratio
        )
    }
}
