import AppKit
import QuartzCore

/// Each mounted tab chip's frame, for a task switch's strip stagger. Plain
/// storage rather than observable state, so a layout pass that writes it
/// invalidates nothing.
@MainActor
enum TabChipFrames {
    /// In SwiftUI's global space, which hangs from the window frame's top.
    private static var frames: [UUID: CGRect] = [:]

    static func record(_ tabID: UUID, frame: CGRect?) {
        frames[tabID] = frame
    }

    /// The frames of those of `tabIDs` that are mounted, in `contentView`'s
    /// coordinates.
    static func frames(of tabIDs: [UUID], in contentView: NSView) -> [CGRect] {
        guard let window = contentView.window else { return [] }
        let contentInWindow = contentView.convert(contentView.bounds, to: nil)
        let titleInset = window.frame.height - contentInWindow.maxY
        return tabIDs.compactMap { frames[$0] }.map {
            StripStagger.contentRect(
                fromGlobal: $0, titleInset: titleInset, leftInset: contentInWindow.minX,
                contentHeight: contentView.bounds.height, isFlipped: contentView.isFlipped
            )
        }
    }
}

/// The tab strip's chip-by-chip swap on a task switch: the old chips leave
/// right to left from the click, and the new ones arrive left to right once
/// the new strip has committed.
enum StripStagger {
    static let step: CFTimeInterval = 0.02
    /// The longest gap between the first chip and the last, however many there are.
    static let maxSpread: CFTimeInterval = 0.06
    static let chipFade: CFTimeInterval = 0.08
    /// How long the new chips' arrival overlaps the old chips' departure.
    static let overlap: CFTimeInterval = 0.04

    enum Order {
        case leftToRight
        case rightToLeft
    }

    /// Each rect's start delay, in the order given.
    static func delays(of rects: [CGRect], order: Order, step: CFTimeInterval = step, maxSpread: CFTimeInterval = maxSpread) -> [CFTimeInterval] {
        guard rects.count > 1 else { return rects.map { _ in 0 } }
        let gap = min(step, maxSpread / Double(rects.count - 1))
        let ranked = rects.indices.sorted {
            order == .leftToRight ? rects[$0].minX < rects[$1].minX : rects[$0].minX > rects[$1].minX
        }
        var delays = [CFTimeInterval](repeating: 0, count: rects.count)
        for (rank, index) in ranked.enumerated() { delays[index] = Double(rank) * gap }
        return delays
    }

    /// The new chips arrive once the old ones are nearly gone, but never
    /// before the new strip has committed beneath them.
    static func arrivalStart(committedAt: CFTimeInterval, departureEndsAt: CFTimeInterval, overlap: CFTimeInterval) -> CFTimeInterval {
        max(committedAt, departureEndsAt - overlap)
    }

    /// The chips that lie in `band`, clipped to it. Chips outside it belong
    /// to another surface.
    static func chips(_ frames: [CGRect], in band: CGRect) -> [CGRect] {
        frames.map { $0.intersection(band) }.filter { !$0.isNull && $0.width >= 1 && $0.height >= 1 }
    }

    /// A one-point column of `band` clear of every chip, near its trailing
    /// edge, whose pixels stretched over a chip show the strip without it.
    /// Nil when no such column exists.
    static func blankColumn(in band: CGRect, avoiding chips: [CGRect]) -> CGRect? {
        let column = CGRect(x: band.maxX - 3, y: band.minY, width: 1, height: band.height)
        guard band.width >= 4, !chips.contains(where: { $0.insetBy(dx: -1, dy: 0).intersects(column) }) else { return nil }
        return column
    }

    static func contentRect(
        fromGlobal rect: CGRect, titleInset: CGFloat, leftInset: CGFloat, contentHeight: CGFloat, isFlipped: Bool
    ) -> CGRect {
        let top = rect.minY - titleInset
        return CGRect(
            x: rect.minX - leftInset, y: isFlipped ? top : contentHeight - top - rect.height,
            width: rect.width, height: rect.height
        )
    }
}
