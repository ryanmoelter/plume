#if DEBUG
import AppKit

/// A replayed in-app drag that stays in flight between control commands, so
/// a driver can hold it still, record it, and drop or cancel it. It drives
/// the destinations as `SyntheticDrag` does, and `ControlOverlay` stands in
/// for the drag image the window server would draw.
@MainActor
final class SyntheticDragSession {
    private(set) static var current: SyntheticDragSession?

    private static let frame = 1.0 / 60
    /// Ends before `InAppDrag` brings the item back, as the real image does.
    private static let slideBack = 0.35

    let window: NSWindow
    private(set) weak var destination: NSView?
    private(set) var operation: NSDragOperation = []
    private let item: SidebarDragItem
    private let pasteboard = SyntheticDraggingInfo.makePasteboard()
    private let start: NSPoint
    private var point: NSPoint

    /// `source` and `grabbedAt` are in the window's AppKit coordinates.
    init(item: SidebarDragItem, source: CGRect, grabbedAt point: NSPoint, in window: NSWindow) {
        self.item = item
        self.window = window
        self.point = point
        start = point
        SyntheticDraggingInfo.write(item.payload, to: pasteboard)
        SyntheticHover.move(to: point, in: window)
        let offset = CGSize(width: source.midX - point.x, height: source.midY - point.y)
        ControlOverlay.overlay(for: window).view.dragImage = Self.image(of: source, in: window).map { ($0, offset) }
        // SwiftUI's vertical axis points down.
        InAppDrag.shared.begin(
            item,
            held: HeldFrame(size: source.size, centerOffset: CGSize(width: offset.width, height: -offset.height)),
            isReplayed: true
        )
        Self.current = self
    }

    /// Waits out the moment between a drag's start and its blank appearing.
    func lift() async {
        update()
        try? await Task.sleep(for: .milliseconds(80))
    }

    func move(to end: NSPoint, over seconds: Double) async {
        let from = point
        let steps = max(1, Int((min(max(seconds, 0), 10) / Self.frame).rounded()))
        for step in 1...steps {
            let progress = Double(step) / Double(steps)
            let eased = progress * progress * (3 - 2 * progress)
            point = NSPoint(x: from.x + (end.x - from.x) * eased, y: from.y + (end.y - from.y) * eased)
            update()
            try? await Task.sleep(for: .seconds(Self.frame))
        }
    }

    /// Drops where the pointer is, and returns whether anything took it.
    func drop() -> Bool {
        let info = info
        guard let destination, !operation.isEmpty, destination.prepareForDragOperation(info),
              destination.performDragOperation(info)
        else {
            cancel()
            return false
        }
        destination.concludeDragOperation(info)
        finish()
        return true
    }

    func cancel() {
        destination?.draggingExited(info)
        destination = nil
        operation = []
        Self.current = nil
        InAppDrag.shared.buttonReleased()
        let from = point
        Task {
            let began = ContinuousClock.now
            while began.duration(to: .now) < .seconds(Self.slideBack) {
                let progress = 1 - pow(1 - began.duration(to: .now) / .seconds(Self.slideBack), 3)
                ControlOverlay.existing(for: window)?.moveCursor(to: NSPoint(
                    x: from.x + (start.x - from.x) * progress, y: from.y + (start.y - from.y) * progress
                ))
                try? await Task.sleep(for: .seconds(Self.frame))
            }
            finish()
        }
    }

    private func finish() {
        ControlOverlay.existing(for: window)?.view.dragImage = nil
        if Self.current === self { Self.current = nil }
    }

    private var info: SyntheticDraggingInfo {
        SyntheticDraggingInfo(pasteboard: pasteboard, location: point, window: window)
    }

    private func update() {
        ControlOverlay.overlay(for: window).moveCursor(to: point)
        let info = info
        let next = SyntheticDrag.destination(at: point, in: window, types: [.string])
        if next !== destination {
            destination?.draggingExited(info)
            destination = next
            operation = next?.draggingEntered(info) ?? []
        }
        operation = destination?.draggingUpdated(info) ?? []
    }

    /// The source as the window shows it, or nil for a hidden window.
    private static func image(of source: CGRect, in window: NSWindow) -> NSImage? {
        guard window.isVisible, let capture = WindowCapture.image(of: window) else { return nil }
        let scale = CGFloat(capture.width) / window.frame.width
        let crop = CGRect(
            x: source.minX * scale, y: (window.frame.height - source.maxY) * scale,
            width: source.width * scale, height: source.height * scale
        )
        guard let cropped = capture.cropping(to: crop) else { return nil }
        return NSImage(cgImage: clearingBackground(of: cropped) ?? cropped, size: source.size)
    }

    /// A real drag image has no background, so what it passes shows through.
    /// The corner pixel stands for the background.
    private static func clearingBackground(of image: CGImage) -> CGImage? {
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        guard let context = CGContext(
            data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: info.rawValue
        ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let corner = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let tolerance = 6
        let ranges = (0..<3).flatMap { channel -> [CGFloat] in
            let value = Int(corner[channel])
            return [CGFloat(max(0, value - tolerance)), CGFloat(min(255, value + tolerance))]
        }
        return context.makeImage()?.copy(maskingColorComponents: ranges)
    }
}
#endif
