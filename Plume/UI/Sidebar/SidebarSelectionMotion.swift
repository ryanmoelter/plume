import QuartzCore

/// How the sidebar's selection wash moves when the selection does.
nonisolated enum SidebarSelectionStyle: String, CaseIterable {
    /// No animation: the wash pops to the new row.
    case pop
    /// A SwiftUI crossfade, driven from the main thread. Kept to compare
    /// against the Core Animation styles.
    case swiftui
    /// The old wash fades out as the new one fades in.
    case crossfade
    /// The new wash fades in fast with a slight grow, and the old one fades
    /// out slower.
    case settle
    /// One wash that moves to the new row or agent, wherever it is.
    case slide
    /// Moves within a row, crossfades between rows.
    case hybrid

    static let standard: SidebarSelectionStyle = .hybrid

    #if DEBUG
    /// `PLUME_SIDEBAR_SELECTION_STYLE` picks a style, to compare them.
    static let current = ProcessInfo.processInfo.environment["PLUME_SIDEBAR_SELECTION_STYLE"]
        .flatMap(SidebarSelectionStyle.init(rawValue:)) ?? standard
    #else
    static let current = standard
    #endif

    /// Whether a sidebar container draws the wash on its own layer, rather
    /// than each row drawing its own in SwiftUI.
    var usesLayer: Bool {
        switch self {
        case .pop, .swiftui: false
        case .crossfade, .settle, .slide, .hybrid: true
        }
    }

    func slides(withinRow: Bool) -> Bool {
        switch self {
        case .slide: true
        case .hybrid: withinRow
        case .pop, .swiftui, .crossfade, .settle: false
        }
    }
}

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
    case move(slides: Bool)

    /// - Parameters:
    ///   - shown: what the wash covers, or last covered before its row
    ///     scrolled out of the list.
    ///   - selectionPresent: whether the host's container holds the
    ///     selection, so a missing target means an unrealized row.
    ///   - oldIsVisible: whether the wash's current rect is on screen; a slide
    ///     from off screen would sweep the whole list.
    static func plan(
        shown: SidebarWashID?,
        isShown: Bool,
        isFirst: Bool,
        target: SidebarWashID?,
        selectionPresent: Bool,
        oldIsVisible: Bool,
        style: SidebarSelectionStyle,
        reducesMotion: Bool
    ) -> SidebarWashChange {
        guard let target else {
            guard isShown else { return .none }
            return selectionPresent || isFirst ? .hide : .disappear
        }
        if isFirst { return .snap }
        guard isShown else { return target == shown ? .snap : .appear }
        guard target != shown else { return .snap }
        let withinRow = target.row == shown?.row
        return .move(slides: style.slides(withinRow: withinRow) && !reducesMotion && oldIsVisible)
    }
}

/// The wash's timings, stretched by `PLUME_SWITCH_ANIMATION_SCALE` along with
/// the switch transition.
enum SidebarWashTiming {
    static func fadeIn(_ style: SidebarSelectionStyle, reducesMotion: Bool) -> CFTimeInterval {
        scaled(style == .settle ? 0.1 : 0.18, reducesMotion: reducesMotion)
    }

    static func fadeOut(_ style: SidebarSelectionStyle, reducesMotion: Bool) -> CFTimeInterval {
        scaled(style == .settle ? 0.3 : 0.18, reducesMotion: reducesMotion)
    }

    static func slide(reducesMotion: Bool) -> CFTimeInterval {
        scaled(0.25, reducesMotion: reducesMotion)
    }

    static func settleGrow(reducesMotion: Bool) -> CFTimeInterval {
        scaled(0.2, reducesMotion: reducesMotion)
    }

    /// Opacity, in and out, so a crossfade's halves meet in the middle.
    static let fade = CAMediaTimingFunction(name: .easeInEaseOut)
    /// Motion that ends on screen decelerates in.
    static let arrival = CAMediaTimingFunction(name: .easeOut)

    /// The scale a `settle` wash grows from.
    static let settleScale: CGFloat = 0.97

    /// Reduce Motion keeps at most a short fade.
    static func scaled(_ base: CFTimeInterval, reducesMotion: Bool) -> CFTimeInterval {
        (reducesMotion ? min(base, 0.12) : base) * SwitchTransitionStyle.slowFactor
    }
}
