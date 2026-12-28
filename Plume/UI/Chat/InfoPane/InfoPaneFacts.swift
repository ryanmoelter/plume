import CoreGraphics
import Foundation
import SwiftUI

enum InfoPaneState: String {
    case expanded
    /// One row of icons; the side pane opens over the chat while hovered.
    case collapsed

    /// A pane once hidden comes back collapsed, the closest state left.
    init?(rawValue: String) {
        switch rawValue {
        case "expanded": self = .expanded
        case "collapsed", "hidden": self = .collapsed
        default: return nil
        }
    }

    var toggled: InfoPaneState {
        self == .expanded ? .collapsed : .expanded
    }
}

/// Everything the info pane shows for one chat tab, resolved from the stores
/// by `ChatTabView` so the views below it read a plain value.
struct InfoPaneFacts: Equatable {
    struct Branch: Equatable {
        let name: String
        let isWorktree: Bool
        let ahead: Int?
        let behind: Int?
        let isDirty: Bool
    }

    struct PullRequestFacts: Equatable {
        let state: PullRequestFetchState
        /// Resolved by the store, so the repository's ignored checks are
        /// already suppressed. Nil when the state holds no pull request.
        let checkRollup: CheckRollup?
        /// Nil until the store has resolved the repository's origin.
        var forge: ForgeKind? = nil
        /// The repository's checks ignored while pending, which the check
        /// list marks.
        var ignoredChecks: Set<String> = []
        /// The branch the pull request was looked up for, which lags the
        /// checked-out one after a switch.
        var headBranch: String?

        var summary: PullRequestSummary? {
            guard case .pullRequest(let pullRequest) = state else { return nil }
            return PullRequestSummary(pullRequest, ignoredChecks: ignoredChecks)
        }

        var hasPullRequest: Bool {
            if case .pullRequest = state { true } else { false }
        }

        var url: URL? {
            guard case .pullRequest(let pullRequest) = state else { return nil }
            return pullRequest.url.flatMap(URL.init(string:))
        }
    }

    /// A pull request pinned to the task or named in the conversation, other
    /// than the branch's own.
    struct LinkedPullRequestFacts: Equatable, Identifiable {
        let reference: PullRequestReference
        var role: LinkedPullRequestRole = .mentioned
        /// Nil until GitHub has answered, and when it cannot.
        var pullRequest: MentionCandidate.PullRequestEntry?

        var id: String { reference.id }
    }

    /// One linked Linear issue, flattened for drawing.
    struct LinearIssueFacts: Equatable, Identifiable {
        let identifier: String
        let role: LinearLinkRole
        var sources: Set<LinearLinkSource> = []
        var createdByAgent = false
        var title: String?
        var stateName: String?
        var stateType: LinearStateType?
        var stateColor: String?
        var statePosition: Double?
        var startedProgress: LinearStartedProgress = .half
        var teamKey: String?
        var assignee: String?
        var url: URL?
        /// Who touched the issue, when a subagent did.
        var attribution: String?
        /// Set when the state has no issue to show; nil when one is drawn.
        var statusWord: String?

        var id: String { identifier }
    }

    /// Nil when Linear is off or no workspace is connected. An empty list
    /// still shows the section, for its link button.
    struct LinearFacts: Equatable {
        /// Working issues, then mentioned ones still inside their linger.
        var main: [LinearIssueFacts]
        var mentioned: [LinearIssueFacts]

        var workingCount: Int { main.count { $0.role == .working } }
        var isEmpty: Bool { main.isEmpty && mentioned.isEmpty }
    }

    /// An open tab directly related to this one: its parent, or a child its
    /// agent started.
    struct SessionFacts: Equatable, Identifiable {
        let id: UUID
        let title: String
        let status: TaskStatus
        var isUnread = false
        /// Set only when it differs from this tab's branch.
        var branch: String?

        var caption: String {
            [status.label, branch].compactMap(\.self).joined(separator: " · ")
        }
    }

    /// What a subagent started, drawn under its row.
    struct SubagentChildren: Equatable {
        var liveSubagents: [SubagentTranscript] = []
        var completedSubagents: [SubagentTranscript] = []
        var backgroundTasks: [BackgroundTaskTracker.Entry] = []

        var subagents: [SubagentTranscript] { liveSubagents + completedSubagents }
    }

    var tabID: UUID
    var parentSession: SessionFacts?
    var childSessions: [SessionFacts] = []
    var liveSubagents: [SubagentTranscript] = []
    var completedSubagents: [SubagentTranscript] = []
    /// `Workflow` runs, live ones first. Their agents never appear in
    /// `liveSubagents` or `completedSubagents`.
    var workflows: [WorkflowRun] = []
    var backgroundTasks: [BackgroundTaskTracker.Entry] = []
    /// Keyed by the starting subagent's id. A subagent or task here is left
    /// out of `liveSubagents`, `completedSubagents` and `backgroundTasks`.
    var subagentChildren: [String: SubagentChildren] = [:]
    /// What the plan row reads, or nil when the conversation has no plan.
    var planTitle: String?
    var turnProgress: CodexTurnProgress?
    /// The working directory's display name.
    var folder: String?
    /// Every folder the conversation reaches, the working directory first.
    var folderRows: [FolderRow] = []
    var canEditFolders = false
    /// Set while a folder change waits to take effect.
    var folderRestart: FolderRestartFacts?
    var branch: Branch?
    /// Nil when PR status is turned off or the forge cannot answer.
    var pullRequest: PullRequestFacts?
    var linkedPullRequests: [LinkedPullRequestFacts] = []
    /// Shows the pull request section with nothing in it, for its pin button.
    var canPinPullRequests = false
    /// Nil when the branch is tracked in no stack.
    var stack: StackFacts?
    var linear: LinearFacts?
    /// How many `/btw` questions this tab has asked.
    var sideChatCount = 0
    var artifacts: [ConversationArtifact] = []
    /// Nil before a session exists, since there is no bridge to attach to.
    var remoteControl: RemoteControlStatus?

    /// What the collapsed pane's pull request chip shows: the stack's current
    /// row's pull request when there is a stack, since that is what the
    /// section shows for the branch.
    var collapsedPullRequest: PullRequestFacts? {
        guard let stack else { return pullRequest }
        guard let shown = stack.rows.first(where: \.isCurrent)?.pullRequest else { return nil }
        if let pullRequest, case .pullRequest(shown) = pullRequest.state { return pullRequest }
        return PullRequestFacts(state: .pullRequest(shown), checkRollup: nil, forge: stack.forge)
    }

    var sections: [InfoPaneSection] {
        var sections: [InfoPaneSection] = []
        if turnProgress != nil { sections.append(.progress) }
        if parentSession != nil { sections.append(.parentSession) }
        if !childSessions.isEmpty { sections.append(.childSessions) }
        if !liveSubagents.isEmpty || !completedSubagents.isEmpty { sections.append(.subagents) }
        if !workflows.isEmpty { sections.append(.workflows) }
        if !backgroundTasks.isEmpty { sections.append(.backgroundTasks) }
        let showsPullRequests = pullRequest?.hasPullRequest == true || !linkedPullRequests.isEmpty
            || canPinPullRequests || stack != nil
        switch (showsPullRequests, linear != nil) {
        case (true, true): sections.append(.links)
        case (true, false): sections.append(.pullRequests)
        case (false, true): sections.append(.linearIssues)
        case (false, false): break
        }
        if planTitle != nil { sections.append(.plan) }
        if !artifacts.isEmpty { sections.append(.artifacts) }
        if sideChatCount > 0 { sections.append(.sideChat) }
        if remoteControl != nil { sections.append(.remoteControl) }
        if folder != nil || !folderRows.isEmpty { sections.append(.folder) }
        if branch != nil { sections.append(.branch) }
        return sections
    }

    private var marksLinear: Bool { (linear?.workingCount ?? 0) > 0 }
    private var marksPullRequest: Bool { pullRequest?.hasPullRequest == true || stack != nil }

    /// What the collapsed form draws an icon for. Where the conversation runs
    /// rarely changes, so the row only marks a worktree.
    var collapsedSections: [InfoPaneSection] {
        sections.filter { section in
            switch section {
            case .subagents: !liveSubagents.isEmpty
            case .workflows: workflows.contains { !$0.isFinished }
            case .childSessions: true
            case .branch: branch?.isWorktree == true
            case .linearIssues: marksLinear
            case .remoteControl: remoteControl == .on
            case .pullRequests: marksPullRequest
            case .links: marksLinear || marksPullRequest
            case .folder, .sideChat, .parentSession: false
            case .backgroundTasks, .plan, .artifacts, .progress: true
            }
        }
    }
}

extension InfoPaneFacts {
    struct Nesting: Equatable {
        var live: [SubagentTranscript]
        var completed: [SubagentTranscript]
        var backgroundTasks: [BackgroundTaskTracker.Entry]
        var children: [String: SubagentChildren]
    }

    /// Moves each subagent and background task under the subagent that
    /// started it. Running work nests only under a live subagent, so a folded
    /// Completed group never hides it. A parent missing from both lists, or
    /// one that closes a cycle, leaves its child at the top level.
    static func nest(
        live: [SubagentTranscript],
        completed: [SubagentTranscript],
        backgroundTasks: [BackgroundTaskTracker.Entry]
    ) -> Nesting {
        let liveIDs = Set(live.map(\.id))
        let knownIDs = liveIDs.union(completed.map(\.id))
        var parentByID: [String: String] = [:]
        for subagent in live + completed {
            guard let parent = subagent.descriptor?.parentAgentID,
                  parent != subagent.id, knownIDs.contains(parent),
                  liveIDs.contains(parent) || !liveIDs.contains(subagent.id)
            else { continue }
            parentByID[subagent.id] = parent
        }
        var nestedParentByID = parentByID
        for id in parentByID.keys {
            var visited: Set<String> = [id]
            var current = parentByID[id]
            while let ancestor = current, visited.insert(ancestor).inserted {
                current = parentByID[ancestor]
            }
            if current == id { nestedParentByID[id] = nil }
        }

        var children: [String: SubagentChildren] = [:]
        for subagent in live {
            guard let parent = nestedParentByID[subagent.id] else { continue }
            children[parent, default: SubagentChildren()].liveSubagents.append(subagent)
        }
        for subagent in completed {
            guard let parent = nestedParentByID[subagent.id] else { continue }
            children[parent, default: SubagentChildren()].completedSubagents.append(subagent)
        }
        var topLevelTasks: [BackgroundTaskTracker.Entry] = []
        for task in backgroundTasks {
            if let parent = task.parentAgentID, liveIDs.contains(parent) {
                children[parent, default: SubagentChildren()].backgroundTasks.append(task)
            } else {
                topLevelTasks.append(task)
            }
        }
        return Nesting(
            live: live.filter { nestedParentByID[$0.id] == nil },
            completed: completed.filter { nestedParentByID[$0.id] == nil },
            backgroundTasks: topLevelTasks,
            children: children
        )
    }

    /// Every live subagent, nested ones included.
    var allLiveSubagents: [SubagentTranscript] {
        liveSubagents + liveSubagents.flatMap(liveDescendants)
    }

    /// Every task a subagent started, at any depth. Tasks nest only under live
    /// subagents, so walking the live ones reaches them all.
    var allNestedBackgroundTasks: [BackgroundTaskTracker.Entry] {
        let ownersWithTasks = liveSubagents + liveSubagents.flatMap(liveDescendants)
        return ownersWithTasks.flatMap { subagentChildren[$0.id]?.backgroundTasks ?? [] }
    }

    /// Every subagent, nested ones included.
    var subagentCount: Int {
        let topLevel = liveSubagents + completedSubagents
        return topLevel.count + topLevel.reduce(0) { $0 + descendantCount(of: $1) }
    }

    private func liveDescendants(of subagent: SubagentTranscript) -> [SubagentTranscript] {
        let nested = subagentChildren[subagent.id]?.liveSubagents ?? []
        return nested + nested.flatMap(liveDescendants)
    }

    private func descendantCount(of subagent: SubagentTranscript) -> Int {
        let nested = subagentChildren[subagent.id]?.subagents ?? []
        return nested.count + nested.reduce(0) { $0 + descendantCount(of: $1) }
    }

    /// Splits subagents the way the sidebar does: one still inside its linger
    /// counts as live.
    static func splitSubagents(
        _ subagents: [SubagentTranscript],
        hasSettled: (SubagentTranscript) -> Bool
    ) -> (live: [SubagentTranscript], completed: [SubagentTranscript]) {
        let live = subagents.filter { !hasSettled($0) }
        let completed = subagents.filter(hasSettled)
        return (live, completed.first?.provider == .codex ? completed : newestFirst(completed))
    }

    /// Orders by last activity, newest first. Subagents with no timestamp
    /// follow the dated ones and keep their input order.
    static func newestFirst(_ subagents: [SubagentTranscript]) -> [SubagentTranscript] {
        let dated = subagents.enumerated().filter { $0.element.modifiedAt != nil }
        let undated = subagents.filter { $0.modifiedAt == nil }
        let sorted = dated.sorted {
            let (a, b) = ($0.element.modifiedAt!, $1.element.modifiedAt!)
            return a == b ? $0.offset < $1.offset : a > b
        }
        return sorted.map(\.element) + undated
    }

    /// Live runs first, then finished ones; within each, the run with the
    /// most recent agent activity leads. A run with no agents yet follows
    /// its group's dated runs.
    static func workflows(_ runs: [String: WorkflowRun]) -> [WorkflowRun] {
        func lastActivity(_ run: WorkflowRun) -> Date? {
            run.agents.compactMap(\.modifiedAt).max()
        }
        return runs.values.sorted { lhs, rhs in
            if lhs.isFinished != rhs.isFinished { return !lhs.isFinished }
            switch (lastActivity(lhs), lastActivity(rhs)) {
            case let (left?, right?): return left > right
            case (nil, _): return false
            case (_?, nil): return true
            }
        }
    }

    /// A state with nothing to say about a pull request is left out, rather
    /// than drawn as an empty row.
    static func pullRequest(
        state: PullRequestFetchState?,
        forge: ForgeKind? = nil,
        ignoredChecks: Set<String> = [],
        headBranch: String? = nil,
        checkRollup: (PullRequest) -> CheckRollup
    ) -> PullRequestFacts? {
        guard let state else { return nil }
        switch state {
        case .forgeUnsupported:
            return nil
        case .pullRequest(let pullRequest):
            return PullRequestFacts(
                state: state,
                checkRollup: checkRollup(pullRequest),
                forge: forge,
                ignoredChecks: ignoredChecks,
                headBranch: headBranch
            )
        default:
            return PullRequestFacts(state: state, checkRollup: nil, forge: forge)
        }
    }
}

extension InfoPaneFacts {
    /// The tab's own parent and the tabs whose parent it is, in `tabs`' order.
    /// Grandchildren are left out: each tab's pane shows only its own
    /// relations.
    static func directRelations<T>(
        of tabID: UUID,
        in tabs: [T],
        id: (T) -> UUID,
        parentID: (T) -> UUID?
    ) -> (parent: T?, children: [T]) {
        let parent = tabs.first { id($0) == tabID }
            .flatMap(parentID)
            .flatMap { parentTabID in tabs.first { id($0) == parentTabID } }
        let children = tabs.filter { id($0) != tabID && parentID($0) == tabID }
        return (parent, children)
    }
}

extension InfoPaneFacts {
    /// Every pull request the pane shows, by how it got there.
    struct ShownRequests: Equatable {
        var branch: PullRequestFacts?
        var stack: StackFacts?
        var linked: [LinkedPullRequestFacts] = []

        var linearRequests: [LinearPullRequestMatcher.Request] {
            var requests: [LinearPullRequestMatcher.Request] = []
            if case .pullRequest(let pull) = branch?.state {
                requests.append(.init(branch: branch?.headBranch, title: pull.title))
            }
            requests += (stack?.rows ?? []).map { .init(branch: $0.name, title: $0.pullRequest?.title) }
            requests += linked.map {
                .init(branch: $0.pullRequest?.headBranch, title: $0.pullRequest?.title, isMentioned: $0.role == .mentioned)
            }
            return requests
        }
    }

    /// The pull request the linked ones leave out because the Edited row
    /// shows it. A stack shows pins beside it instead, so a pin of the
    /// current row's pull request keeps its Unpin action.
    static func editedPullRequestURL(_ branch: PullRequestFacts?, stack: StackFacts?) -> URL? {
        stack == nil ? branch?.url : nil
    }

    /// Pinned first, then mentioned. Leaves out the branch's own pull
    /// request, which leads the section on its own.
    static func linkedPullRequests(
        pinned: [PullRequestReference],
        mentioned: [PullRequestReference],
        branchPullRequestURL: URL?,
        detail: (PullRequestReference) -> LinkedPullRequestStore.Detail?
    ) -> [LinkedPullRequestFacts] {
        LinkedPullRequest.merge(pinned: pinned, mentioned: mentioned)
            .filter { !$0.reference.matches(url: branchPullRequestURL?.absoluteString) }
            .map { linked in
                var facts = LinkedPullRequestFacts(reference: linked.reference, role: linked.role)
                if case .pullRequest(let pull) = detail(linked.reference) { facts.pullRequest = pull }
                return facts
            }
    }
}

extension InfoPaneFacts {
    /// A mentioned issue counts as working-section material until
    /// `hasSettled` says its linger is over.
    static func linear(
        isEnabled: Bool,
        isConfigured: Bool,
        links: [LinkedLinearIssue],
        state: (String) -> LinearIssueFetchState?,
        hasSettled: (String) -> Bool
    ) -> LinearFacts? {
        guard isEnabled, isConfigured else { return nil }
        let issues = linearIssues(links: links, state: state)
        let settled = issues.filter { $0.role == .mentioned && hasSettled($0.identifier) }
        let settledIDs = Set(settled.map(\.identifier))
        return LinearFacts(main: issues.filter { !settledIDs.contains($0.identifier) }, mentioned: settled)
    }

    /// Working issues first, then mentioned ones, each sorted by `LinearIssueOrder`.
    static func linearIssues(
        links: [LinkedLinearIssue],
        state: (String) -> LinearIssueFetchState?
    ) -> [LinearIssueFacts] {
        let facts = links.map { link -> LinearIssueFacts in
            let fetch = state(link.identifier)
            let issue = fetch?.issue
            return LinearIssueFacts(
                identifier: link.identifier,
                role: link.role,
                sources: link.sources,
                createdByAgent: link.createdByAgent,
                title: issue?.title,
                stateName: issue?.stateName,
                stateType: issue?.stateType,
                stateColor: issue?.stateColor,
                statePosition: issue?.statePosition,
                startedProgress: issue?.startedProgress ?? .half,
                teamKey: issue?.teamKey,
                assignee: issue?.assigneeName,
                url: issue.flatMap { URL(string: $0.url) },
                attribution: attribution(of: link),
                statusWord: statusWord(for: fetch)
            )
        }
        return LinearIssueOrder.sorted(facts.filter { $0.role == .working })
            + LinearIssueOrder.sorted(facts.filter { $0.role == .mentioned })
    }

    static func attribution(of link: LinkedLinearIssue) -> String? {
        guard !link.subagents.isEmpty else { return nil }
        let subagents = link.subagents.map(\.label).joined(separator: ", ")
        return link.touchedByMainAgent ? "via \(subagents) and main agent" : "via \(subagents)"
    }

    static func statusWord(for state: LinearIssueFetchState?) -> String? {
        switch state {
        case .issue, .stale: nil
        case nil, .loading: "loading"
        case .notFound: "not found"
        case .noWorkspace: "no workspace"
        case .failed: "offline"
        case .unauthorized: "key rejected"
        case .rateLimited: "rate limited"
        }
    }
}

/// Started issues first, then unstarted, backlog, triage, other types,
/// completed, and canceled or duplicate. Within a type, issues group by team,
/// teams ordered by first appearance across the whole list, and a later
/// workflow state comes first within a team: positions only compare inside one team. Issues with no
/// state yet go last.
enum LinearIssueOrder {
    static func typeRank(_ type: LinearStateType?) -> Int {
        switch type {
        case .started: 0
        case .unstarted: 1
        case .backlog: 2
        case .triage: 3
        case .other: 4
        case .completed: 5
        case .canceled, .duplicate: 6
        case nil: 7
        }
    }

    static func sorted(_ issues: [InfoPaneFacts.LinearIssueFacts]) -> [InfoPaneFacts.LinearIssueFacts] {
        var teamOrder: [String: Int] = [:]
        let keyed = issues.enumerated().map { offset, issue -> (offset: Int, issue: InfoPaneFacts.LinearIssueFacts, team: Int) in
            let team = issue.teamKey ?? ""
            let index = teamOrder[team] ?? teamOrder.count
            teamOrder[team] = index
            return (offset, issue, index)
        }
        return keyed.sorted { left, right in
            let (leftRank, rightRank) = (typeRank(left.issue.stateType), typeRank(right.issue.stateType))
            if leftRank != rightRank { return leftRank < rightRank }
            if left.team != right.team { return left.team < right.team }
            let (leftPosition, rightPosition) = (left.issue.statePosition ?? -.infinity, right.issue.statePosition ?? -.infinity)
            if leftPosition != rightPosition { return leftPosition > rightPosition }
            return left.offset < right.offset
        }.map(\.issue)
    }
}

enum InfoPaneSection: Equatable {
    case parentSession
    case childSessions
    case linearIssues
    case subagents
    case workflows
    case backgroundTasks
    case progress
    case plan
    case artifacts
    case sideChat
    case remoteControl
    case folder
    case branch
    /// The branch's stack or its own pull request, then pinned and
    /// mentioned ones.
    case pullRequests
    /// Linear issues with their pull requests under them. Takes the place of
    /// `linearIssues` and `pullRequests` when both would show.
    case links
}

enum InfoPaneLayout {
    static let defaultPaneWidth: CGFloat = 280
    static let minimumPaneWidth: CGFloat = 240
    static let maximumPaneWidth: CGFloat = 480
    static let symbol = "checklist.unchecked"
    /// The shared width every row's icon centers in, so the text beside the
    /// icons starts on one edge.
    static let iconColumnWidth: CGFloat = 16
    static let columnSpacing: CGFloat = Spacing.xs
    /// Puts a nested row's icon under the start of its parent's text.
    static let nestedIndent = iconColumnWidth / 2 + columnSpacing
    /// A checks row lines up with the chips under it, and with the child
    /// rows they expand into.
    static func checksIndent(aboveChips: Bool) -> CGFloat {
        aboveChips ? iconColumnWidth + columnSpacing : nestedIndent
    }
    /// Above and below every row, so a clickable row's hover wash has room
    /// and plain rows keep the same rhythm.
    static let rowVerticalPadding: CGFloat = Spacing.rowEdge
    /// Below an expanded issue's last row, half the usual space between two
    /// rows, so its indent line doesn't seem to reach the next issue.
    static let expandedIssueSpacing: CGFloat = rowVerticalPadding
    static let sectionAnimation: Animation = .snappy(duration: 0.22)
    static let panePadding: CGFloat = Spacing.s
    /// Above and below a section, and above a subgroup, which always ends
    /// its section, so a bar still ends on the section's last row.
    static let groupVerticalPadding: CGFloat = Spacing.xxs
    /// Brackets sit in the pane's padding, measured from the content edge.
    static let sectionBarX: CGFloat = 6 - panePadding
    static let nestedBarX: CGFloat = sectionBarX + 2.5
    static let bracketCornerRadius: CGFloat = 4
    static let nestedBracketCornerRadius: CGFloat = 3

    static func clampedPaneWidth(_ width: CGFloat) -> CGFloat {
        min(max(width, minimumPaneWidth), maximumPaneWidth)
    }

    /// The room a pinned pane takes from the chat's trailing edge: the pane,
    /// and the gap beyond it. The chat's own edge padding is the gap on the
    /// pane's other side.
    static func reservedWidth(paneWidth: CGFloat, gap: CGFloat) -> CGFloat {
        paneWidth + gap
    }

    /// Whether a pinned pane sits beside the chat. It opens once the chat
    /// beside it keeps its full prose column, and closes only once the chat
    /// would drop below its comfortable minimum. Between the two it stays as
    /// it is, so a window resized across one threshold doesn't flicker.
    static func showsBeside(
        availableWidth: CGFloat,
        chatColumnWidth: CGFloat,
        comfortableChatWidth: CGFloat,
        reservedWidth: CGFloat,
        isShown: Bool,
        isPinned: Bool
    ) -> Bool {
        guard isPinned else { return false }
        let chatWidth = availableWidth - reservedWidth
        if chatWidth >= chatColumnWidth { return true }
        if chatWidth < comfortableChatWidth { return false }
        return isShown
    }

    /// Where the side pane sits over a chat `width` wide, and what room the
    /// chat gives it. `comfortableChatWidth` is the narrowest the chat gets
    /// beside a pinned pane, and never less than the chat's hard minimum.
    static func side(
        width: CGFloat,
        gap: CGFloat,
        chatColumnWidth: CGFloat,
        comfortableChatWidth: CGFloat,
        paneWidth: CGFloat,
        state: InfoPaneState,
        wasShownBeside: Bool,
        collapsedHeight: CGFloat
    ) -> SideGeometry {
        let paneWidth = clampedPaneWidth(paneWidth)
        let reserved = reservedWidth(paneWidth: paneWidth, gap: gap)
        // Before the first measurement, so a pane left pinned opens pinned
        // rather than animating out of the collapsed form.
        let isMeasured = width > 0
        let fits = !isMeasured || width - reserved >= comfortableChatWidth
        let isPinned = state == .expanded && (!isMeasured || showsBeside(
            availableWidth: width,
            chatColumnWidth: chatColumnWidth,
            comfortableChatWidth: comfortableChatWidth,
            reservedWidth: reserved,
            isShown: wasShownBeside,
            isPinned: true
        ))
        let maxPaneWidth = isMeasured
            ? min(maximumPaneWidth, max(minimumPaneWidth, width - gap - comfortableChatWidth))
            : maximumPaneWidth
        return SideGeometry(
            fitsBeside: fits,
            isPinned: isPinned,
            paneWidth: paneWidth,
            maxPaneWidth: maxPaneWidth,
            trailingInset: gap,
            chatTrailingReserve: isPinned ? reserved : 0,
            chatTopInset: collapsedHeight + gap
        )
    }

    struct SideGeometry: Equatable {
        /// The chat keeps its comfortable minimum beside the pane, so pinning
        /// would place the pane beside it rather than over it.
        var fitsBeside: Bool
        /// Open beside the chat rather than over it.
        var isPinned: Bool
        var paneWidth: CGFloat
        /// The widest a drag may make the pane without pushing the chat
        /// below its comfortable minimum.
        var maxPaneWidth: CGFloat
        /// From the chat's trailing edge to the pane's.
        var trailingInset: CGFloat
        /// Taken off the chat's trailing edge, so its columns center in what
        /// is left.
        var chatTrailingReserve: CGFloat
        /// Added above the first message, so the collapsed pane never covers
        /// it at rest.
        var chatTopInset: CGFloat
        /// From 0, collapsed, to 1, open, while something else drives the
        /// change between the two.
        var openness: CGFloat?
    }
}
