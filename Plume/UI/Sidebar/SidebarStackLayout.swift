import Foundation

/// Where one of a stack's lines sits in the graph a task row draws through
/// its leading icons.
nonisolated struct SidebarStackPlace: Equatable {
    /// The line running from an icon to the branch it is stacked on: down,
    /// or up when an earlier line already shows that branch.
    struct Edge: Equatable {
        enum End: Equatable {
            /// The line this many lines down, or up when negative.
            case line(Int)
            /// Hidden branches below the stack's last line.
            case belowLastLine
        }

        var end: End
        /// It stands for hidden branches too.
        var isDotted = false
        /// It ends in another lane than its icon's.
        var bends = false

        var runsUp: Bool {
            if case .line(let offset) = end { offset < 0 } else { false }
        }
    }

    /// What one line draws of an edge, or of the stub to hidden branches
    /// above it. Lines are counted from this one.
    struct Piece: Hashable {
        enum Span: Hashable {
            /// Between the line's top and its icon.
            case above
            /// Between its icon and its bottom.
            case below
            case through
        }

        var span: Span
        /// The lane it crosses the line's edge in.
        var lane: Int
        var isDotted: Bool
        /// Nothing goes on from it in the next line.
        var ends = false
        /// It leaves the stack here, so it fades out.
        var fades = false
        /// The line the edge leaves.
        var child = 0
        /// The line it reaches. Nil for hidden branches.
        var parent: Int?
    }

    /// 1 is where a line outside a stack has its icon; each fork sits one right.
    var lane = 1
    var edge: Edge?
    /// Hidden branches sit on top of this one.
    var hasHiddenAbove = false
    /// The checked-out branch is this line rather than one of its chips.
    var isCurrent = false
    var pieces: [Piece] = []

    /// The graph around a stack's lines, top to bottom. `rows` are the
    /// stack's branches in `StackFacts` order, and `lines` the branches each
    /// shown line stands for, ordered by their first. Any other branch is hidden.
    ///
    /// A line runs down to its nearest shown ancestor, dotted when that skips
    /// a hidden branch, and lines that share a branch run into each other.
    /// When only an earlier line shows an ancestor, it runs up to that. A
    /// hidden branch nothing shown is stacked on dots the line into its
    /// nearest shown ancestor instead. Lanes come from the shown lines
    /// alone, so a fork whose neighbors are hidden wastes no indent.
    static func places(rows: [(name: String, parent: String?)], lines: [Set<String>]) -> [SidebarStackPlace] {
        let parents = Dictionary(rows.map { ($0.name, $0.parent) }) { first, _ in first }
        /// In order: a branch that names several issues is on each one's line.
        var linesOf: [String: [Int]] = [:]
        for (index, branches) in lines.enumerated() {
            for branch in branches { linesOf[branch, default: []].append(index) }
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

        func parentLine(of index: Int) -> Int? {
            guard case .line(let offset) = places[index].edge?.end else { return nil }
            return index + offset
        }

        func reaches(_ target: Int, from start: Int) -> Bool {
            var next: Int? = start
            while let line = next {
                if line == target { return true }
                next = parentLine(of: line)
            }
            return false
        }

        var passed: Set<String> = []
        var edgesUp: [(line: Int, parent: Int, skipped: [String])] = []
        for index in lines.indices {
            guard let top = rows.first(where: { lines[index].contains($0.name) })?.name else { continue }
            var skipped: [String] = []
            var above: (line: Int, skipped: [String])?
            for branch in [top] + ancestors(of: top) {
                guard let shownBy = linesOf[branch] else {
                    skipped.append(branch)
                    continue
                }
                if let line = shownBy.first(where: { $0 > index }) {
                    skipped += above?.skipped ?? []
                    places[index].edge = Edge(end: .line(line - index), isDotted: !skipped.isEmpty)
                    passed.formUnion(skipped)
                    break
                }
                if let line = shownBy.last(where: { $0 < index }) {
                    above = above ?? (line, skipped)
                    skipped = []
                }
            }
            guard places[index].edge == nil else { continue }
            if !skipped.isEmpty {
                places[index].edge = Edge(end: .belowLastLine, isDotted: true)
                passed.formUnion(skipped)
            } else if let above {
                edgesUp.append((index, above.line, above.skipped))
            }
        }
        for up in edgesUp where !reaches(up.line, from: up.parent) {
            places[up.line].edge = Edge(end: .line(up.parent - up.line), isDotted: !up.skipped.isEmpty)
            passed.formUnion(up.skipped)
        }

        for row in rows where linesOf[row.name] == nil && !passed.contains(row.name) {
            guard let under = ancestors(of: row.name).lazy.compactMap({ linesOf[$0]?.first }).first else { continue }
            if let child = lines.indices.last(where: { $0 < under && parentLine(of: $0) == under }) {
                places[child].edge?.isDotted = true
            } else if places[under].edge?.runsUp == true {
                places[under].edge?.isDotted = true
            } else {
                places[under].hasHiddenAbove = true
            }
        }

        var hasChildAbove = Set<Int?>()
        for index in lines.indices {
            guard let edge = places[index].edge else { continue }
            let parent = parentLine(of: index)
            if edge.runsUp, let parent {
                // Straight up only where nothing else leaves the icon downwards.
                let isOnlyLineBelow = places[parent].edge?.runsUp != false && parent == index - 1
                    && lines.indices.count { $0 > parent && parentLine(of: $0) == parent } == 1
                places[index].edge?.bends = !isOnlyLineBelow
            } else {
                places[index].edge?.bends = !hasChildAbove.insert(parent).inserted
            }
        }
        for index in lines.indices {
            var next: Int? = index
            while let line = next {
                if places[line].edge?.bends == true { places[index].lane += 1 }
                next = parentLine(of: line)
            }
        }
        let pieces = pieces(of: places)
        for index in lines.indices { places[index].pieces = pieces[index] }
        return places
    }

    private static func pieces(of places: [SidebarStackPlace]) -> [[Piece]] {
        var pieces = places.map { _ in [Piece]() }

        func add(_ span: Piece.Span, on line: Int, lane: Int, from child: Int, to parent: Int?, isDotted: Bool, ends: Bool = false, fades: Bool = false) {
            pieces[line].append(Piece(
                span: span, lane: lane, isDotted: isDotted, ends: ends, fades: fades, child: child - line, parent: parent.map { $0 - line }
            ))
        }

        for (index, place) in places.enumerated() {
            if place.hasHiddenAbove {
                add(.above, on: index, lane: place.lane, from: index, to: nil, isDotted: true, ends: true, fades: true)
            }
            guard let edge = place.edge else { continue }
            switch edge.end {
            case .line(let offset) where offset < 0:
                let parent = index + offset
                let lane = places[parent].lane
                add(.below, on: parent, lane: lane, from: index, to: parent, isDotted: edge.isDotted)
                for line in (parent + 1)..<index { add(.through, on: line, lane: lane, from: index, to: parent, isDotted: edge.isDotted) }
                add(.above, on: index, lane: lane, from: index, to: parent, isDotted: edge.isDotted)
            case .line, .belowLastLine:
                let parent: Int? = if case .line(let offset) = edge.end { index + offset } else { nil }
                let lane = parent.map { places[$0].lane } ?? 1
                // The parent's lane already has a line down it, whose dots a
                // second set would fill in.
                let joins = edge.isDotted && edge.bends
                let last = joins ? index : parent.map { $0 - 1 } ?? places.count - 1
                for line in index...last {
                    add(line == index ? .below : .through, on: line, lane: lane, from: index, to: parent, isDotted: edge.isDotted,
                        ends: joins || parent == nil && line == last,
                        fades: parent == nil && line == places.count - 1)
                }
                if let parent, !joins { add(.above, on: parent, lane: lane, from: index, to: parent, isDotted: edge.isDotted) }
            }
        }
        // Dots under a solid line would thicken it.
        return pieces.map { line in
            line.filter { piece in
                !piece.isDotted || !line.contains { !$0.isDotted && $0.span == piece.span && $0.lane == piece.lane }
            }
        }
    }

    /// What a driver reads: the lane, and the edges that are drawn.
    var controlValue: String {
        var parts = ["stack", "lane: \(lane)"]
        if hasHiddenAbove { parts.append("above: dotted") }
        if let edge { parts.append("\(edge.runsUp ? "up" : "below"): \(edge.isDotted ? "dotted" : "solid")") }
        if isCurrent { parts.append("current") }
        return parts.joined(separator: "; ")
    }
}
