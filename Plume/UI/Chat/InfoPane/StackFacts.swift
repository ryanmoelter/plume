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

        /// One drawn row, top to bottom, hanging from the row its line runs
        /// down to.
        struct GraphRow: Equatable, Identifiable {
            enum Kind: Equatable {
                case branch(Row)
                /// A run of branches far from the current one, top first,
                /// drawn as one row until it is expanded.
                case fold([Row])
                /// Heads an opened fold's rows, top first, and folds them again.
                case foldHeader([Row])
                case trunk(String)
                /// A run of branches for one Linear issue, top first. Expanded,
                /// its branches follow one lane right.
                case issue(String, [Row], isExpanded: Bool)
            }

            let kind: Kind
            let lane: Int
            /// Nil for the trunk, and for a fold header with no branch stacked
            /// on its run.
            let parentID: String?
            /// The expanded issue this branch sits under.
            var issueID: String?
            /// An expanded issue's last branch, whose row its line runs past.
            var lastBranchID: String?

            var id: String {
                switch kind {
                case .branch(let row): "branch:\(row.name)"
                case .fold(let rows): "fold:\(rows.first?.name ?? "")"
                case .foldHeader(let rows): "fold-header:\(rows.first?.name ?? "")"
                case .trunk(let name): "trunk:\(name)"
                case .issue(let id, let rows, _): "issue:\(id):\(rows.first?.name ?? "")"
                }
            }

            var rows: [Row] {
                switch kind {
                case .branch(let row): [row]
                case .fold(let rows), .issue(_, let rows, isExpanded: false): rows
                case .foldHeader, .trunk, .issue: []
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
        /// The repository's git common dir, which scopes opened folds.
        var commonDirectory: String?
        /// The last pull request lookup failed, so a row reading no pull
        /// request may have one.
        var pullRequestsFailed = false
        /// The repository's checks ignored while pending.
        var ignoredChecks: Set<String> = []

        var count: Int { rows.count }
        var needsRestackCount: Int { rows.count { $0.needsRestack } }
        /// The trunk has commits the stack's root doesn't sit on.
        var isTrunkAhead: Bool { rows.contains { $0.parent == nil && $0.isBehindTrunk } }

        /// Each pull request once, folded branches included.
        var pullRequestURLs: [String] {
            var seen: Set<String> = []
            return rows.compactMap { $0.pullRequest?.url }.filter { seen.insert($0).inserted }
        }

        /// Folds runs of two or more far branches that follow one another on
        /// one lane, each the parent of the one above it. A run of one shows
        /// as itself: a fold row would take the same room and hide its name.
        /// A fold never spans a fork, so the lines around it stay where the
        /// unfolded rows would put them. A run holding any of
        /// `openedBranches` shows its rows under a header that folds it again,
        /// so it stays open while the current branch moves.
        ///
        /// `issueIDs` names the issue each branch is for. Branches for one
        /// issue that follow one another the same way gather under a row for
        /// it, however near or far they are.
        func layout(
            openedBranches: Set<String>,
            issueIDs: [String: String] = [:],
            expandedIssues: Set<String> = []
        ) -> [GraphRow] {
            enum Group {
                case rows([Row])
                case fold([Row])
                case opened([Row])
                case issue(String, [Row])
            }
            var groups: [Group] = []
            var run: [Row] = []
            func flush() {
                if run.count > 1 {
                    groups.append(run.contains { openedBranches.contains($0.name) } ? .opened(run) : .fold(run))
                } else if !run.isEmpty {
                    groups.append(.rows(run))
                }
                run.removeAll()
            }
            for row in rows {
                if let issueID = issueIDs[row.name] {
                    flush()
                    if case .issue(issueID, let run) = groups.last, let last = run.last,
                       last.parent == row.name, last.lane == row.lane {
                        groups[groups.count - 1] = .issue(issueID, run + [row])
                    } else {
                        groups.append(.issue(issueID, [row]))
                    }
                    continue
                }
                let isFar = row.distance > Self.foldDistance
                if isFar, let last = run.last, last.parent == row.name, last.lane == row.lane {
                    run.append(row)
                } else {
                    flush()
                    if isFar { run = [row] } else { groups.append(.rows([row])) }
                }
            }
            flush()

            let trunkRow = GraphRow(kind: .trunk(trunk), lane: 0, parentID: nil)
            var graphRows: [GraphRow] = []
            // Lines that would run into an opened run's top row end at its header.
            var headers: [String: String] = [:]
            for group in groups {
                switch group {
                case .rows(let rows):
                    graphRows += rows.map { GraphRow(kind: .branch($0), lane: $0.lane, parentID: nil) }
                case .fold(let rows):
                    graphRows.append(GraphRow(kind: .fold(rows), lane: rows[0].lane, parentID: nil))
                case .issue(let issueID, let rows):
                    let isExpanded = expandedIssues.contains(issueID)
                    var header = GraphRow(kind: .issue(issueID, rows, isExpanded: isExpanded), lane: rows[0].lane, parentID: nil)
                    if isExpanded {
                        header.lastBranchID = rows.last.map { "branch:\($0.name)" }
                        headers[rows[0].name] = header.id
                    }
                    graphRows.append(header)
                    if isExpanded {
                        graphRows += rows.enumerated().map { offset, row in
                            GraphRow(
                                kind: .branch(row),
                                lane: row.lane + 1,
                                parentID: offset + 1 < rows.count ? "branch:\(rows[offset + 1].name)" : nil,
                                issueID: issueID
                            )
                        }
                    }
                case .opened(let rows):
                    // With nothing stacked on the run, a line down from the header would lead nowhere.
                    let top = rows[0].name
                    let hasChild = self.rows.contains { $0.parent == top }
                    let header = GraphRow(kind: .foldHeader(rows), lane: rows[0].lane, parentID: hasChild ? "branch:\(top)" : nil)
                    headers[rows[0].name] = header.id
                    graphRows.append(header)
                    graphRows += rows.map { GraphRow(kind: .branch($0), lane: $0.lane, parentID: nil) }
                }
            }
            var rowIDs: [String: String] = [:]
            for graphRow in graphRows {
                for row in graphRow.rows { rowIDs[row.name] = graphRow.id }
            }
            return graphRows.map { graphRow in
                if graphRow.issueID != nil { return graphRow }
                let bottom: Row?
                switch graphRow.kind {
                case .foldHeader: return graphRow
                case .issue(_, let rows, _): bottom = rows.last
                default: bottom = graphRow.rows.last
                }
                return GraphRow(
                    kind: graphRow.kind,
                    lane: graphRow.lane,
                    parentID: bottom?.parent.flatMap { headers[$0] ?? rowIDs[$0] } ?? trunkRow.id,
                    lastBranchID: graphRow.lastBranchID
                )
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
        commonDirectory: String? = nil,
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
        return StackFacts(
            trunk: snapshot.trunk,
            rows: rows,
            forge: shownForge,
            commonDirectory: commonDirectory,
            pullRequestsFailed: pullRequestsFailed
        )
    }
}
