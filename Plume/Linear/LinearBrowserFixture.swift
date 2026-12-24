#if DEBUG
import Foundation

actor LinearBrowserFixture: LinearIssueBrowsing {
    nonisolated let account: LinearAccount

    nonisolated static func fromEnvironment() -> LinearBrowserFixture? {
        let env = ProcessInfo.processInfo.environment
        guard let scenario = env["PLUME_ISSUES_FIXTURE"] else { return nil }
        return LinearBrowserFixture(
            scenario: scenario, failure: env["PLUME_ISSUES_FAIL"],
            delay: UInt64(env["PLUME_ISSUES_DELAY_MS"] ?? "") ?? 0,
            remoteComment: env["PLUME_ISSUES_REMOTE_COMMENT"]
        )
    }

    private static let users = [
        LinearUser(id: "alex", name: "Alex Chen"),
        LinearUser(id: "maya", name: "Maya Rivera"),
        LinearUser(id: "sam", name: "Sam Ellis")
    ]

    static let states = [
        LinearWorkflowState(id: "todo", name: "To Do", type: .unstarted, color: "#a3a3a3", position: 0),
        LinearWorkflowState(id: "started", name: "In Progress", type: .started, color: "#e2b340", position: 1),
        LinearWorkflowState(id: "review", name: "In Review", type: .started, color: "#e2b340", position: 1.5),
        LinearWorkflowState(id: "done", name: "Done", type: .completed, color: "#6475cb", position: 2),
        LinearWorkflowState(id: "canceled", name: "Canceled", type: .canceled, color: "#95999C", position: 3)
    ]

    static let pageSize = 100
    private static let start = Date(timeIntervalSince1970: 1_798_000_000)
    private static let cycles = [
        LinearBrowserOption(id: "c24", name: "Cycle 24"),
        LinearBrowserOption(id: "c25", name: "Cycle 25")
    ]
    private static let projects = [
        LinearBrowserOption(id: "integrations", name: "Integrations", color: "#F2994A", icon: "Cpu"),
        LinearBrowserOption(id: "desktop", name: "Desktop", color: "#4765D6", icon: "Monitor")
    ]
    private static let labels = [
        LinearBrowserOption(id: "bug", name: "Bug", color: "#E34850"),
        LinearBrowserOption(id: "mac", name: "macOS", color: "#4765D6", group: "Platform"),
        LinearBrowserOption(id: "design", name: "Design", color: "#42A280")
    ]
    private let estimates: [LinearBrowserEstimate]

    private struct Issue {
        let number: Int
        var teamKey = "APP"
        let title: String
        var priority: Int
        var state: LinearWorkflowState
        var assignee: LinearUser?
        var cycle: LinearBrowserOption? = cycles[0]
        var project: LinearBrowserOption? = projects[0]
        var estimate: Double? = 3
        var dueDate: String? = "2026-12-30"
        var labelIDs: [String] = []
        var updatedAt = start
        var comments: [LinearBrowserComment] = []
        var history: [LinearBrowserActivity] = []

        var row: LinearBrowserIssue {
            let key = "\(teamKey)-\(number)"
            let issue = LinearIssue(
                identifier: key, title: title, url: "https://linear.app/studio/issue/\(key)",
                stateName: state.name, stateType: state.type, stateColor: state.color, statePosition: state.position,
                assigneeName: assignee?.name, teamKey: teamKey, dueDate: dueDate
            )
            let snapshot = LinearIssueSnapshot(
                id: key, updatedAt: updatedAt, archivedAt: nil, isTrashed: false,
                state: state, assignee: assignee, teamID: "app", issue: issue
            )
            return LinearBrowserIssue(
                snapshot: snapshot, priority: priority, estimate: estimate,
                cycleOption: cycle, inCurrentCycle: cycle?.id == "c24", projectOption: project, labelIDs: labelIDs
            )
        }
    }

    private var records: [String: Issue]
    private var failures: Set<String>
    private let delay: UInt64
    private let readOnly: Bool
    private let referenceDate: Date
    private var remoteComment: String?
    private var nextID = 1

    init(scenario: String, failure: String? = nil, delay: UInt64 = 0, remoteComment: String? = nil, viewerID: String? = "alex") {
        account = LinearAccount(
            orgID: "sample", orgName: "Studio", urlKey: "studio", viewerName: "Alex Chen", viewerID: viewerID
        )
        failures = Self.failures(scenario == "error" ? "list" : failure)
        self.delay = delay
        self.remoteComment = remoteComment
        readOnly = scenario == "read-only"
        let longList = scenario == "long-list"
        let referenceDate = longList ? Date.now : Self.start
        self.referenceDate = referenceDate
        estimates = LinearBrowserEstimate.choices(
            type: scenario == "no-estimates" ? "notUsed" : scenario == "fibonacci" ? "fibonacci" : "tShirt",
            extended: scenario != "fibonacci", allowZero: scenario != "fibonacci"
        )
        var issues = [
            Issue(number: 123, title: "Restore the last window size on launch", priority: 2,
                  state: Self.states[1], assignee: Self.users[0], labelIDs: ["bug", "mac"], comments: [
                    LinearBrowserComment(id: "initial", author: Self.users[1].name,
                                         body: "This also happens after disconnecting a display. See https://example.com/video",
                                         createdAt: referenceDate.addingTimeInterval(longList ? -300 : 0))
                  ]),
            Issue(number: 122, title: "Support keyboard navigation in search", priority: 3,
                  state: Self.states[2], assignee: Self.users[1]),
            Issue(number: 121, title: "Refresh the onboarding screenshots", priority: 0,
                  state: Self.states[0], assignee: nil),
            Issue(number: 120, title: "Fix duplicate notifications", priority: 1,
                  state: Self.states[3], assignee: Self.users[0]),
            Issue(number: 119, title: "Add a compact sidebar layout", priority: 4,
                  state: Self.states[0], assignee: Self.users[0], cycle: nil, project: nil, estimate: nil, dueDate: nil)
        ]
        if longList {
            for index in issues.indices {
                issues[index].updatedAt = referenceDate.addingTimeInterval(-300 * Double(index + 1))
            }
            issues += (200..<240).map { number in
                Issue(
                    number: number, title: "Review sync diagnostics for workspace \(number - 199)",
                    priority: number % 5, state: Self.states[number % Self.states.count],
                    assignee: Self.users[number % Self.users.count],
                    updatedAt: referenceDate.addingTimeInterval(-1_800 * Double(number - 199))
                )
            }
        }
        if scenario == "assigned-history" {
            issues += (1000..<1450).map { number in
                Issue(
                    number: number, title: "Archive finished work \(number - 999)", priority: 3, state: Self.states[3],
                    assignee: Self.users[0], cycle: nil, updatedAt: referenceDate.addingTimeInterval(-3_600 * Double(number - 999))
                )
            }
        }
        records = scenario == "empty" ? [:] : Dictionary(uniqueKeysWithValues: issues.map { ($0.row.id, $0) })
    }

    private func check(_ operation: String) async throws {
        if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
        try Task.checkCancellation()
        if failures.contains(operation) { throw LinearError.failed("The Linear \(operation) request failed.") }
        if readOnly && (operation == "update" || operation == "comment") {
            throw LinearError.failed("Linear denied this change. Check the API key’s write permissions and team access.")
        }
    }

    /// The write has landed, but its answer never arrives.
    private func loseReply(_ operation: String) throws {
        if failures.contains(operation + "-reply") { throw LinearError.failed("The request timed out.") }
    }

    func setFailure(_ operations: String?) { failures = Self.failures(operations) }

    private nonisolated static func failures(_ operations: String?) -> Set<String> {
        Set((operations ?? "").split(separator: ",").map(String.init))
    }

    nonisolated static func linkedSnapshot(_ issue: LinearIssue) -> LinearIssueSnapshot? {
        linked(issue)?.row.snapshot
    }

    /// An issue another Debug fixture links, outside both lists.
    private nonisolated static func linked(_ issue: LinearIssue) -> Issue? {
        guard let number = issue.identifier.split(separator: "-").last.flatMap({ Int($0) }) else { return nil }
        let state = LinearWorkflowState(
            id: issue.stateName, name: issue.stateName, type: issue.stateType, color: issue.stateColor
        )
        return Issue(
            number: number, teamKey: issue.teamKey, title: issue.title, priority: 0, state: state,
            assignee: nil, cycle: nil, project: nil, estimate: nil, dueDate: nil
        )
    }

    func addLinked(_ issue: LinearIssue) {
        guard let record = Self.linked(issue) else { return }
        records[record.row.id] = record
    }

    private func record(_ id: String) throws -> Issue {
        guard let issue = records[id] else { throw LinearError.failed("Entity not found: Issue") }
        return issue
    }

    func issues(filter: LinearBrowserFilter, cursor: String?) async throws -> LinearBrowserPage {
        try await check("list")
        let rows = records.values.filter {
            switch filter {
            case .currentCycle: $0.row.inCurrentCycle
            case .assignedToMe: $0.assignee == Self.users[0]
            }
        }.sorted { ($0.updatedAt, $0.number) > ($1.updatedAt, $1.number) }.map(\.row)
        let start = cursor.flatMap { Int($0) } ?? 0
        let end = min(start + Self.pageSize, rows.count)
        return LinearBrowserPage(issues: Array(rows[start..<end]), nextCursor: end < rows.count ? String(end) : nil)
    }

    func detail(issueID: String) async throws -> LinearBrowserDetail {
        try await check("detail")
        let issue = try record(issueID)
        if let remoteComment {
            self.remoteComment = nil
            _ = try appendComment(issueID: issueID, body: remoteComment, author: Self.users[1])
        }
        let rich = issueID == "APP-123"
        var activity = [
            LinearBrowserActivity(
                id: "created", author: Self.users[0].name, action: "created this issue",
                createdAt: referenceDate.addingTimeInterval(-86_400)
            )
        ]
        if rich {
            activity.append(LinearBrowserActivity(
                id: "started", author: Self.users[0].name, action: "moved from To Do to In Progress",
                createdAt: referenceDate.addingTimeInterval(-3_600)
            ))
        }
        let related = rich ? ["APP-122", "APP-121"] : ["APP-122", "APP-121"].contains(issueID) ? ["APP-123"] : []
        return LinearBrowserDetail(
            row: issue.row,
            description: rich ? """
                After restarting the app, the window opens at its default size.

                **Expected behavior**

                - Restore the last window frame.
                - Keep the title bar on a connected display.

                See the [window layout guide](https://example.com/layout).
                """ : nil,
            availableLabels: Self.labels, estimates: estimates, cycles: Self.cycles, projects: Self.projects,
            links: rich ? [LinearBrowserLink(title: "Design notes", url: "https://example.com/design")] : [],
            comments: issue.comments, states: Self.states, users: Self.users,
            activity: activity + issue.history, related: related.compactMap { records[$0]?.row }
        )
    }

    func update(issueID: String, change: LinearBrowserChange) async throws -> LinearBrowserIssue {
        try await check("update")
        var issue = try record(issueID)
        let action: String
        switch change {
        case .state(let id):
            guard let state = Self.states.first(where: { $0.id == id }) else { throw LinearError.failed("Invalid state.") }
            action = "moved from \(issue.state.name) to \(state.name)"
            issue.state = state
        case .priority(let priority):
            guard (0...4).contains(priority) else { throw LinearError.failed("Invalid priority.") }
            action = "set priority to \(LinearPriority.title(priority))"
            issue.priority = priority
        case .assignee(let id):
            let user = Self.users.first { $0.id == id }
            guard id == nil || user != nil else { throw LinearError.failed("Invalid assignee.") }
            action = user.map { "assigned this to \($0.name)" } ?? "removed the assignee"
            issue.assignee = user
        case .estimate(let value):
            let choice = estimates.first { $0.value == value }
            guard !estimates.isEmpty, value == nil || choice != nil else { throw LinearError.failed("Invalid estimate.") }
            action = choice.map { "set estimate to \($0.name)" } ?? "removed the estimate"
            issue.estimate = value
        case .cycle(let id):
            let cycle = Self.cycles.first { $0.id == id }
            guard id == nil || cycle != nil else { throw LinearError.failed("Invalid cycle.") }
            action = cycle.map { "moved to \($0.name)" } ?? "removed the cycle"
            issue.cycle = cycle
        case .project(let id):
            let project = Self.projects.first { $0.id == id }
            guard id == nil || project != nil else { throw LinearError.failed("Invalid project.") }
            action = project.map { "moved to \($0.name)" } ?? "removed the project"
            issue.project = project
        case .addLabel(let id), .removeLabel(let id):
            guard let label = Self.labels.first(where: { $0.id == id }) else { throw LinearError.failed("Invalid label.") }
            if case .addLabel = change {
                guard !issue.labelIDs.contains(id) else { return issue.row }
                issue.labelIDs.append(id)
                action = "added \(label.name)"
            } else {
                guard issue.labelIDs.contains(id) else { return issue.row }
                issue.labelIDs.removeAll { $0 == id }
                action = "removed \(label.name)"
            }
        case .dueDate(let date):
            if let date {
                let format = Date.ISO8601FormatStyle().year().month().day()
                guard let day = try? format.parse(date), format.format(day) == date else {
                    throw LinearError.failed("Invalid due date.")
                }
            }
            action = date.map { "set due date to \($0)" } ?? "removed the due date"
            issue.dueDate = date
        }
        issue.updatedAt = referenceDate.addingTimeInterval(Double(nextID))
        issue.history.append(LinearBrowserActivity(
            id: "history-\(nextID)", author: account.viewerName, action: action, createdAt: issue.updatedAt
        ))
        nextID += 1
        records[issueID] = issue
        try loseReply("update")
        return issue.row
    }

    func comment(issueID: String, id: String, body: String) async throws -> LinearBrowserComment {
        try await check("comment")
        if let existing = try record(issueID).comments.first(where: { $0.id == id }) { return existing }
        let comment = try appendComment(issueID: issueID, id: id, body: body, author: Self.users[0])
        try loseReply("comment")
        return comment
    }

    @discardableResult
    func appendComment(issueID: String, id: String? = nil, body: String, author: LinearUser) throws -> LinearBrowserComment {
        var issue = try record(issueID)
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LinearError.failed("Enter a comment.")
        }
        let comment = LinearBrowserComment(
            id: id ?? "comment-\(nextID)", author: author.name, body: body,
            createdAt: referenceDate.addingTimeInterval(Double(nextID))
        )
        nextID += 1
        issue.comments.append(comment)
        issue.updatedAt = comment.createdAt
        records[issueID] = issue
        return comment
    }
}
#endif
