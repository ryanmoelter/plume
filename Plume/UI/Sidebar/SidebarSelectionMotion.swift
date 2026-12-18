import QuartzCore

/// Names what a wash covers: a row, and the agent group in it when only that
/// group takes the wash.
nonisolated struct SidebarWashID: Hashable {
    let row: AnyHashable
    var group: Int?
}

/// What a wash host does when its target changes.
nonisolated enum SidebarWashChange: Equatable {
    case none
    /// Put the wash on the target at once: its row's layout moved, or the
    /// host is showing its first target.
    case snap
    /// Take the wash away at once, because its row scrolled out of the lazy
    /// list while still selected.
    case hide
    case appear
    case disappear
    case move

    /// - Parameters:
    ///   - shown: what the wash covers, or last covered before its row
    ///     scrolled out of the list.
    ///   - selectionPresent: whether the host's container holds the
    ///     selection, so a missing target means an unrealized row.
    static func plan(
        shown: SidebarWashID?,
        isShown: Bool,
        isFirst: Bool,
        target: SidebarWashID?,
        selectionPresent: Bool
    ) -> SidebarWashChange {
        guard let target else {
            guard isShown else { return .none }
            return selectionPresent || isFirst ? .hide : .disappear
        }
        if isFirst { return .snap }
        guard isShown else { return target == shown ? .snap : .appear }
        guard target != shown else { return .snap }
        return .move
    }
}

/// A task row's wash while one of its agents is selected: the whole row at a
/// share of the selection wash, and the agent's part on its own layer above,
/// so the two compose to the full wash under the agent.
enum SidebarPartialWash {
    /// The inactive wash is fainter, so its row keeps a larger share to
    /// still read as part of the selection.
    static func rowShare(isActive: Bool) -> Double {
        isActive ? 1.0 / 3 : 0.45
    }

    static func rowAlpha(full: Double, isActive: Bool) -> Double {
        full * rowShare(isActive: isActive)
    }

    /// Stacked layers compose as 1 − (1 − row)(1 − part).
    static func partAlpha(full: Double, row: Double) -> Double {
        guard row < 1 else { return 0 }
        return max(0, 1 - (1 - full) / (1 - row))
    }

    /// How long the row's wash takes to change strength, or `nil` when it
    /// shouldn't animate. It matches the part's own fade, in as the row dims
    /// and out as it brightens, so the total under the part holds steady.
    static func rowToneFade(wasDimmed: Bool, isDimmed: Bool, sameRow: Bool, reducesMotion: Bool) -> CFTimeInterval? {
        guard sameRow, wasDimmed != isDimmed else { return nil }
        return isDimmed
            ? SidebarWashTiming.fadeIn(reducesMotion: reducesMotion)
            : SidebarWashTiming.fadeOut(reducesMotion: reducesMotion)
    }
}

/// The wash's timings, stretched by `PLUME_SWITCH_ANIMATION_SCALE` along with
/// the switch transition.
enum SidebarWashTiming {
    static func fadeIn(reducesMotion: Bool) -> CFTimeInterval {
        scaled(0.1, reducesMotion: reducesMotion)
    }

    static func fadeOut(reducesMotion: Bool) -> CFTimeInterval {
        scaled(0.3, reducesMotion: reducesMotion)
    }

    static func settleGrow(reducesMotion: Bool) -> CFTimeInterval {
        scaled(0.2, reducesMotion: reducesMotion)
    }

    /// Opacity, in and out, so a crossfade's halves meet in the middle.
    static let fade = CAMediaTimingFunction(name: .easeInEaseOut)
    /// The grow decelerates in.
    static let arrival = CAMediaTimingFunction(name: .easeOut)

    /// The scale a new wash grows from.
    static let settleScale: CGFloat = 0.97

    /// Reduce Motion keeps at most a short fade.
    static func scaled(_ base: CFTimeInterval, reducesMotion: Bool) -> CFTimeInterval {
        (reducesMotion ? min(base, 0.12) : base) * SwitchTransitionStyle.slowFactor
    }
}
