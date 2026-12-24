import Foundation

/// Where one of a stack's lines sits in the graph a task row draws through
/// its leading icons.
struct SidebarStackPlace: Equatable {
    /// The line running down from an icon.
    struct Edge: Equatable {
        enum End: Equatable {
            /// The line this many lines down.
            case line(Int)
            /// Hidden branches below the stack's last line.
            case belowLastLine
        }

        var end: End
        /// It stands for hidden branches too.
        var isDotted = false
        /// It ends in another lane than its icon's.
        var bends = false
    }

    /// 1 is where a line outside a stack has its icon; each fork sits one right.
    var lane = 1
    var edge: Edge?
    /// Hidden branches sit on top of this one.
    var hasHiddenAbove = false
    /// The checked-out branch is this line rather than one of its chips.
    var isCurrent = false

    /// The graph around a stack's lines, top to bottom. `rows` are the
    /// stack's branches in `StackFacts` order, and `lines` the branches each
    /// shown line stands for, ordered by their first. Any other branch is hidden.
    ///
    /// A line runs down to its nearest shown ancestor, dotted when that skips
    /// a hidden branch. A hidden branch nothing shown is stacked on dots the
    /// line into its nearest shown ancestor instead. Lanes come from the
    /// shown lines alone, so a fork whose neighbors are hidden wastes no indent.
    static func places(rows: [(name: String, parent: String?)], lines: [Set<String>]) -> [SidebarStackPlace] {
        let parents = Dictionary(rows.map { ($0.name, $0.parent) }) { first, _ in first }
        var lineOf: [String: Int] = [:]
        for (index, branches) in lines.enumerated() {
            for branch in branches { lineOf[branch] = index }
        }
        var places = lines.map { _ in SidebarStackPlace() }

        /// The parents of `branch`, nearest first.
        func ancestors(of branch: String) -> [String] {
            var found: [String] = []
            var next = parents[branch] ?? nil
            while let name = next, !found.contains(name) {
                found.append(name)
                next = parents[name] ?? nil
            }
            return found
        }

        var passed: Set<String> = []
        for index in lines.indices {
            guard let top = rows.first(where: { lines[index].contains($0.name) })?.name else { continue }
            var skipsHidden = false
            for ancestor in ancestors(of: top) {
                if let line = lineOf[ancestor] {
                    // A line above already runs down past this one.
                    guard line > index else { continue }
                    places[index].edge = Edge(end: .line(line - index), isDotted: skipsHidden)
                    break
                }
                skipsHidden = true
                passed.insert(ancestor)
            }
            if places[index].edge == nil, skipsHidden {
                places[index].edge = Edge(end: .belowLastLine, isDotted: true)
            }
        }

        for row in rows where lineOf[row.name] == nil && !passed.contains(row.name) {
            guard let under = ancestors(of: row.name).lazy.compactMap({ lineOf[$0] }).first else { continue }
            if let child = lines.indices.last(where: { places[$0].edge?.end == .line(under - $0) }) {
                places[child].edge?.isDotted = true
            } else {
                places[under].hasHiddenAbove = true
            }
        }

        var hasChild = Set<Int?>()
        var children: [(line: Int, parent: Int?)] = []
        for index in lines.indices {
            let parent: Int? = if case .line(let offset) = places[index].edge?.end { index + offset } else { nil }
            children.append((index, parent))
        }
        var isFork = lines.map { _ in false }
        for (line, parent) in children where !hasChild.insert(parent).inserted { isFork[line] = true }
        // A parent is always below its children, so its lane settles first.
        for (line, parent) in children.reversed() {
            places[line].lane = (parent.map { places[$0].lane } ?? 1) + (isFork[line] ? 1 : 0)
            places[line].edge?.bends = isFork[line]
        }
        return places
    }

    /// What a driver reads: the lane, and the edges that are drawn.
    var controlValue: String {
        var parts = ["stack", "lane: \(lane)"]
        if hasHiddenAbove { parts.append("above: dotted") }
        if let edge { parts.append("below: \(edge.isDotted ? "dotted" : "solid")") }
        if isCurrent { parts.append("current") }
        return parts.joined(separator: "; ")
    }
}
