import Foundation

extension InfoPaneFacts {
    /// The stack holding the tab's branch, in the order `plume stack list`
    /// draws it: each branch below the branches stacked on it, the child
    /// that continues the chain on its parent's lane and every other child
    /// one lane right.
    struct StackFacts: Equatable {
        struct Row: Equatable, Identifiable {
            let name: String
            /// 1 for the root; the trunk sits on lane 0.
            let lane: Int
            /// Nil for the root, which stacks on the trunk.
            let parent: String?
            /// Hops through parent and child links from the current branch.
            let distance: Int
            var needsRestack = false
            var isBehindTrunk = false
            var pullRequest: PullRequest?

            var id: String { name }
            var isCurrent: Bool { distance == 0 }
            var url: URL? { pullRequest?.url.flatMap(URL.init(string:)) }
        }

        /// One drawn row, top to bottom. Every row but the trunk hangs from
        /// the row its line runs down to.
        struct GraphRow: Equatable, Identifiable {
            enum Kind: Equatable {
                case branch(Row)
                /// A run of branches far from the current one, top first,
                /// drawn as one row until it is expanded.
                case fold([Row])
                case trunk(String)
            }

            let kind: Kind
            let lane: Int
            /// Nil for the trunk.
            let parentID: String?

            var id: String {
                switch kind {
                case .branch(let row): "branch:\(row.name)"
                case .fold(let rows): "fold:\(rows.first?.name ?? "")"
                case .trunk(let name): "trunk:\(name)"
                }
            }

            var rows: [Row] {
                switch kind {
                case .branch(let row): [row]
                case .fold(let rows): rows
                case .trunk: []
                }
            }

            var needsRestack: Bool { rows.contains { $0.needsRestack } }
            var isBehindTrunk: Bool { rows.contains { $0.isBehindTrunk } }
        }

        /// Rows farther than this from the current branch start folded.
        static let foldDistance = 2

        let trunk: String
        /// Top to bottom, as drawn.
        let rows: [Row]
        var forge: ForgeKind = .github
        /// The last pull request lookup failed, so a row reading no pull
        /// request may have one.
        var pullRequestsFailed = false

        var count: Int { rows.count }
        var needsRestackCount: Int { rows.count { $0.needsRestack } }

        /// Each pull request once, folded branches included.
        var pullRequestURLs: [String] {
            var seen: Set<String> = []
            return rows.compactMap { $0.pullRequest?.url }.filter { seen.insert($0).inserted }
        }

        /// Folds runs of two or more far branches that follow one another on
        /// one lane, each the parent of the one above it. A run of one shows
        /// as itself: a fold row would take the same room and hide its name.
        /// A fold never spans a fork, so the lines around it stay where the
        /// unfolded rows would put them.
        func layout(expandedFolds: Set<String>) -> [GraphRow] {
            var groups: [[Row]] = []
            var run: [Row] = []
            func flush() {
                if run.count > 1, !expandedFolds.contains(run[0].name) {
                    groups.append(run)
                } else {
                    groups += run.map { [$0] }
                }
                run.removeAll()
            }
            for row in rows {
                let isFar = row.distance > Self.foldDistance
                if isFar, let last = run.last, last.parent == row.name, last.lane == row.lane {
                    run.append(row)
                } else {
                    flush()
                    if isFar { run = [row] } else { groups.append([row]) }
                }
            }
            flush()

            let trunkRow = GraphRow(kind: .trunk(trunk), lane: 0, parentID: nil)
            let graphRows = groups.map { group in
                GraphRow(kind: group.count == 1 ? .branch(group[0]) : .fold(group), lane: group[0].lane, parentID: nil)
            }
            var rowIDs: [String: String] = [:]
            for graphRow in graphRows {
                for row in graphRow.rows { rowIDs[row.name] = graphRow.id }
            }
            return graphRows.map { graphRow in
                let parent = graphRow.rows.last?.parent
                return GraphRow(kind: graphRow.kind, lane: graphRow.lane, parentID: parent.flatMap { rowIDs[$0] } ?? trunkRow.id)
            } + [trunkRow]
        }

        /// `plume stack list`'s order and lanes (`GraphRenderer.emitSubtree`):
        /// the last child's subtree on the branch's own lane, then every
        /// other child's one lane right, then the branch. A hand-edited state
        /// file can hold a parent loop, so each branch is emitted once.
        static func graphOrder(_ branches: StackBranches, root: String) -> [(name: String, lane: Int)] {
            var order: [(name: String, lane: Int)] = []
            var seen: Set<String> = []
            func emit(_ branch: String, lane: Int) {
                guard seen.insert(branch).inserted else { return }
                let children = StackGraph.children(branches, of: branch)
                if let spine = children.last { emit(spine, lane: lane) }
                for child in children.dropLast() { emit(child, lane: lane + 1) }
                order.append((branch, lane))
            }
            emit(root, lane: 1)
            return order
        }
    }

    /// Nil when the branch is in no stack. `pullRequests` is nil while the
    /// forge has not answered, or PR status is off. `currentPullRequest`, the
    /// branch's own from `PullRequestStore`, wins on the current row while
    /// its source is the current branch in the stack's `repository`, since its
    /// checks are what the row's checks row shows.
    static func stack(
        snapshot: StackSnapshot?,
        pullRequests: [String: PullRequest]?,
        currentPullRequest: PullRequest? = nil,
        currentPullRequestSource: PullRequestSource? = nil,
        repository: ForgeIdentity? = nil,
        pullRequestsFailed: Bool = false,
        forge: ForgeKind?
    ) -> StackFacts? {
        guard let snapshot, snapshot.branches[snapshot.current] != nil else { return nil }
        let branches = snapshot.branches
        let root = StackGraph.root(branches, of: snapshot.current)
        let ownSource = repository.map { PullRequestSource(branch: snapshot.current, repository: $0) }
        let ownPullRequest = ownSource != nil && currentPullRequestSource == ownSource ? currentPullRequest : nil
        let distances = StackGraph.distances(branches, from: snapshot.current)
        let rows = StackFacts.graphOrder(branches, root: root).map { name, lane in
            // A parent loop leaves the root a tracked parent; it still draws on the trunk.
            let parent = name == root ? nil : branches[name]?.parent
            let isPushed = snapshot.pushed.contains(name)
            let looked = isPushed ? pullRequests?[name] : nil
            return StackFacts.Row(
                name: name,
                lane: lane,
                parent: parent.flatMap { branches[$0] != nil ? $0 : nil },
                distance: distances[name] ?? .max,
                needsRestack: snapshot.needsRestack.contains(name),
                isBehindTrunk: snapshot.behindTrunk.contains(name),
                pullRequest: name == snapshot.current && isPushed ? ownPullRequest ?? looked : looked
            )
        }
        let shownForge = forge.flatMap { $0 == .none ? nil : $0 } ?? .github
        return StackFacts(trunk: snapshot.trunk, rows: rows, forge: shownForge, pullRequestsFailed: pullRequestsFailed)
    }
}
