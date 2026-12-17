import SwiftUI

/// How a tab's child sessions open and close in the strip: Home's section
/// reveal (`HomeSectionReveal`) turned sideways. Expanding springs the strip
/// open while each child chip fades in once the width reaches it. Collapsing
/// fades the chips first, then springs the width shut. Nothing scales.
/// Every duration stretches with `PLUME_SWITCH_ANIMATION_SCALE`.
enum TabStripReveal {
    static func expandWidth(count: Int) -> Animation {
        .spring(duration: HomeSectionReveal.expandDuration(count: count) * slowFactor, bounce: 0)
    }

    static func collapseWidth(count: Int) -> Animation {
        .spring(duration: HomeSectionReveal.collapseDuration(count: count) * slowFactor, bounce: 0)
    }

    static var collapseFade: Animation {
        .easeIn(duration: HomeSectionReveal.collapseFadeDuration * slowFactor)
    }

    static var chipEntrance: Animation {
        .spring(duration: HomeSectionReveal.rowFadeDuration * slowFactor, bounce: 0)
    }

    /// When chip `index` of the `count` an expand reveals starts to fade in.
    static func chipDelay(index: Int, count: Int) -> Double {
        HomeSectionReveal.rowDelay(index: index, count: count) * slowFactor
    }

    /// The chips a change from `before` to `after` shows, in strip order.
    static func shown(from before: TabStripGrouping, to after: TabStripGrouping) -> [UUID] {
        after.visibleIDs.filter { before.hidden.contains($0) }
    }

    /// The chips a change from `before` to `after` hides, in strip order.
    static func hidden(from before: TabStripGrouping, to after: TabStripGrouping) -> [UUID] {
        before.visibleIDs.filter { after.hidden.contains($0) }
    }

    /// A chip an expand reveals fades in on its turn; any other chip, such as
    /// one a task switch brings, has no animation to run.
    static func chipTransition(revealIndex: Int?, count: Int, reduceMotion: Bool) -> AnyTransition {
        guard let revealIndex else { return .opacity }
        let insertion: AnyTransition = reduceMotion
            ? .opacity.animation(.easeOut(duration: 0.15))
            : .opacity.animation(chipEntrance.delay(chipDelay(index: revealIndex, count: count)))
        return .asymmetric(insertion: insertion, removal: .opacity)
    }

    private static var slowFactor: Double { SwitchTransitionStyle.slowFactor }
}
