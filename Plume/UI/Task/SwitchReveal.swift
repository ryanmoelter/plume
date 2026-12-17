import CoreGraphics
import QuartzCore

/// When a switch shows its incoming content. The outgoing snapshot leaves on
/// its own timer from the click; the incoming content is revealed once
/// `ContentReadiness` settles, ready or timed out, whichever comes first.
/// A quiet indicator shows only while a load outlasts `indicatorDelay`.
struct SwitchReveal: Equatable {
    enum Phase: Equatable {
        case loading
        case revealing
        case done
    }

    static let indicatorDelay: CFTimeInterval = 1.5

    private(set) var phase: Phase = .loading
    private(set) var showsIndicator = false

    /// Returns whether to show the indicator now.
    mutating func indicatorDelayElapsed() -> Bool {
        guard phase == .loading, !showsIndicator else { return false }
        showsIndicator = true
        return true
    }

    /// Returns whether to start the reveal now: only the first settle of a
    /// load does.
    mutating func contentSettled() -> Bool {
        guard phase == .loading else { return false }
        phase = .revealing
        return true
    }

    mutating func revealFinished() {
        if phase == .revealing { phase = .done }
    }

    /// A newer switch carries on this one's overlay and waits for its own
    /// content. An indicator already showing stays.
    mutating func retarget() {
        phase = .loading
    }

    /// How far through a task switch's exit its content starts to grow in.
    /// The outgoing snapshot is nearly gone by then and keeps fading above
    /// the growing content, so the column never sits empty between the two.
    static let taskGrowOverlap: CFTimeInterval = 0.75

    static func taskMinimumWait(exitDuration: CFTimeInterval) -> CFTimeInterval {
        exitDuration * taskGrowOverlap
    }

    /// How much longer to hold the reveal so the outgoing exit gets far enough first.
    static func remainingExitWait(elapsed: CFTimeInterval, minimum: CFTimeInterval) -> CFTimeInterval {
        max(0, minimum - elapsed)
    }

    /// The overlay stays until both the outgoing snapshot and the reveal end.
    static func overlayLifetime(reveal: CFTimeInterval, remainingOut: CFTimeInterval) -> CFTimeInterval {
        max(reveal, remainingOut)
    }
}

/// One rectangle of a switch overlay. A content band hides the live content
/// under an opaque backdrop until the reveal; a chrome band has none, so its
/// snapshot crossfades with the live chrome beneath.
struct SwitchBand: Equatable {
    var rect: CGRect
    var hasBackdrop: Bool
}

enum SwitchBands {
    /// Splits the detail column into the tab content and the chrome around
    /// it. Without tab content, as from Home, the whole column is content.
    static func split(detail: CGRect, content: CGRect?) -> [SwitchBand] {
        guard let content, case let inner = content.intersection(detail), !inner.isNull, inner.width >= 1, inner.height >= 1
        else { return [SwitchBand(rect: detail, hasBackdrop: true)] }
        let chrome = [
            CGRect(x: detail.minX, y: detail.minY, width: detail.width, height: inner.minY - detail.minY),
            CGRect(x: detail.minX, y: inner.maxY, width: detail.width, height: detail.maxY - inner.maxY),
            CGRect(x: detail.minX, y: inner.minY, width: inner.minX - detail.minX, height: inner.height),
            CGRect(x: inner.maxX, y: inner.minY, width: detail.maxX - inner.maxX, height: inner.height),
        ].filter { $0.width >= 1 && $0.height >= 1 }
        return [SwitchBand(rect: inner, hasBackdrop: true)] + chrome.map { SwitchBand(rect: $0, hasBackdrop: false) }
    }
}
