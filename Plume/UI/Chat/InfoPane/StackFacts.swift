import Foundation

extension InfoPaneFacts {
    /// The stack holding the tab's branch, root first, each branch followed
    /// by the branches stacked on it.
    struct StackFacts: Equatable {
        struct Row: Equatable, Identifiable {
            let name: String
            /// 0 for the root.
            let depth: Int
            /// Hops through parent and child links from the current branch.
            let distance: Int
            var needsRestack = false
            var isBehindTrunk = false
            var pullRequest: PullRequest?

            var id: String { name }
            var isCurrent: Bool { distance == 0 }
            var url: URL? { pullRequest?.url.flatMap(URL.init(string:)) }
        }

        enum Item: Equatable, Identifiable {
            case branch(Row)
            /// A run of rows far from the current branch, drawn as one row
            /// until it is expanded. Keyed by its first branch.
            case fold([Row])

            var id: String {
                switch self {
                case .branch(let row): row.name
                case .fold(let rows): "fold:\(rows.first?.name ?? "")"
                }
            }

            /// For a fold, whether any branch inside it needs a restack, so
            /// the fold row can carry the marker its rows would.
            var needsRestack: Bool {
                switch self {
                case .branch(let row): row.needsRestack
                case .fold(let rows): rows.contains { $0.needsRestack }
                }
            }

            var isBehindTrunk: Bool {
                switch self {
                case .branch(let row): row.isBehindTrunk
                case .fold(let rows): rows.contains { $0.isBehindTrunk }
                }
            }
        }

        /// Rows farther than this from the current branch start folded.
        static let foldDistance = 2

        let trunk: String
        let rows: [Row]
        var forge: ForgeKind = .github

        var count: Int { rows.count }
        var needsRestackCount: Int { rows.count { $0.needsRestack } }

        /// A run of one far row shows as itself: a fold row would take the
        /// same room and hide its name.
        func items(expandedFolds: Set<String>) -> [Item] {
            var items: [Item] = []
            var run: [Row] = []
            func flush() {
                if run.count > 1, let first = run.first, !expandedFolds.contains(first.name) {
                    items.append(.fold(run))
                } else {
                    items += run.map(Item.branch)
                }
                run.removeAll()
            }
            for row in rows {
                if row.distance > Self.foldDistance {
                    run.append(row)
                } else {
                    flush()
                    items.append(.branch(row))
                }
            }
            flush()
            return items
        }
    }

    /// Nil when the branch is in no stack. `pullRequests` is nil while the
    /// forge has not answered, or PR status is off.
    static func stack(
        snapshot: StackSnapshot?,
        pullRequests: [String: PullRequest]?,
        forge: ForgeKind?
    ) -> StackFacts? {
        guard let snapshot, snapshot.branches[snapshot.current] != nil else { return nil }
        let branches = snapshot.branches
        let root = StackGraph.root(branches, of: snapshot.current)
        let depths = StackGraph.depths(branches)
        let distances = StackGraph.distances(branches, from: snapshot.current)
        let rows = StackGraph.depthFirst(branches, from: root).map { name in
            StackFacts.Row(
                name: name,
                depth: (depths[name] ?? 1) - 1,
                distance: distances[name] ?? .max,
                needsRestack: snapshot.needsRestack.contains(name),
                isBehindTrunk: snapshot.behindTrunk.contains(name),
                pullRequest: snapshot.pushed.contains(name) ? pullRequests?[name] : nil
            )
        }
        let shownForge = forge.flatMap { $0 == .none ? nil : $0 } ?? .github
        return StackFacts(trunk: snapshot.trunk, rows: rows, forge: shownForge)
    }
}
