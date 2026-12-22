import Foundation

/// How many Linear issues the info pane shows before folding the rest behind a toggle.
enum LinearIssueCap {
    static let limit = 6

    struct Layout: Equatable {
        let visibleCount: Int
        /// Nil when everything fits, so no toggle shows.
        let toggleTitle: String?
        let toggleSymbol: String?
    }

    static func layout(total: Int, isExpanded: Bool) -> Layout {
        guard total > limit else { return Layout(visibleCount: total, toggleTitle: nil, toggleSymbol: nil) }
        return toggle(hiddenCount: total - limit, visibleCount: isExpanded ? total : limit, isExpanded: isExpanded)
    }

    static func toggle(hiddenCount: Int, visibleCount: Int, isExpanded: Bool) -> Layout {
        Layout(
            visibleCount: visibleCount,
            toggleTitle: isExpanded ? "Show fewer" : "Show \(hiddenCount) more",
            toggleSymbol: isExpanded ? "chevron.up" : "chevron.down"
        )
    }
}
