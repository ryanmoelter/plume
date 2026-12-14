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

    private static let states = [
        LinearWorkflowState(id: "todo", name: "To Do", type: .unstarted, color: "#a3a3a3", position: 0),
        LinearWorkflowState(id: "started", name: "In Progress", type: .started, color: "#e2b340", position: 1),
        LinearWorkflowState(id: "done", name: "Done", type: .completed, color: "#6475cb", position: 2)
    ]

    private static let start = Date(timeIntervalSince1970: 1_798_000_000)

    private struct Issue {
        let number: Int
        let title: String
        let inCycle: Bool
        var priority: Int
        var state: LinearWorkflowState
        var assignee: LinearUser?
        var updatedAt = start
        var comments: [LinearBrowserComment] = []
        var history: [LinearBrowserActivity] = []

        var row: LinearBrowserIssue {
            let key = "APP-\(number)"
            let issue = LinearIssue(
                identifier: key, title: title, url: "https://linear.app/studio/issue/\(key)",
                stateName: state.name, stateType: state.type, stateColor: state.color, statePosition: state.position,
                assigneeName: assignee?.name, teamKey: "APP", dueDate: inCycle ? "2026-12-30" : nil
            )
            let snapshot = LinearIssueSnapshot(
                id: key, updatedAt: updatedAt, archivedAt: nil, isTrashed: false,
                state: state, assignee: assignee, teamID: "app", issue: issue
            )
            return LinearBrowserIssue(
                snapshot: snapshot, priority: priority, estimate: inCycle ? 3 : nil,
                cycle: inCycle ? "Cycle 24" : nil, project: inCycle ? "Integrations" : nil
            )
        }
    }

    private var records: [String: Issue]
    private let failure: String?
    private let delay: UInt64
    private let readOnly: Bool
    private var remoteComment: String?
    private var nextID = 1

    init(scenario: String, failure: String? = nil, delay: UInt64 = 0, remoteComment: String? = nil, viewerID: String? = "alex") {
        account = LinearAccount(
            orgID: "sample", orgName: "Studio", urlKey: "studio", viewerName: "Alex Chen", viewerID: viewerID
        )
        self.failure = scenario == "error" ? "list" : failure
        self.delay = delay
        self.remoteComment = remoteComment
        readOnly = scenario == "read-only"
        let issues = [
            Issue(number: 123, title: "Restore the last window size on launch", inCycle: true, priority: 2,
                  state: Self.states[1], assignee: Self.users[0], comments: [
                    LinearBrowserComment(id: "initial", author: Self.users[1].name,
                                         body: "This also happens after disconnecting a display.", createdAt: Self.start)
                  ]),
            Issue(number: 122, title: "Support keyboard navigation in search", inCycle: true, priority: 3,
                  state: Self.states[0], assignee: Self.users[1]),
            Issue(number: 121, title: "Refresh the onboarding screenshots", inCycle: true, priority: 0,
                  state: Self.states[0], assignee: nil),
            Issue(number: 120, title: "Fix duplicate notifications", inCycle: true, priority: 1,
                  state: Self.states[2], assignee: Self.users[0]),
            Issue(number: 119, title: "Add a compact sidebar layout", inCycle: false, priority: 4,
                  state: Self.states[0], assignee: Self.users[0])
        ]
        records = scenario == "empty" ? [:] : Dictionary(uniqueKeysWithValues: issues.map { ($0.row.id, $0) })
    }

    private func check(_ operation: String) async throws {
        if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
        try Task.checkCancellation()
        if failure == operation { throw LinearError.failed("The Linear \(operation) request failed.") }
        if readOnly && (operation == "update" || operation == "comment") {
            throw LinearError.failed("Linear denied this change. Check the API key’s write permissions and team access.")
        }
    }

    private func record(_ id: String) throws -> Issue {
        guard let issue = records[id] else { throw LinearError.failed("Entity not found: Issue") }
        return issue
    }

    func issues(filter: LinearBrowserFilter) async throws -> [LinearBrowserIssue] {
        try await check("list")
        return records.values.filter {
            switch filter {
            case .currentCycle: $0.inCycle
            case .assignedToMe: $0.assignee == Self.users[0]
            }
        }.sorted { ($0.updatedAt, $0.number) > ($1.updatedAt, $1.number) }.map(\.row)
    }

    func detail(issueID: String) async throws -> LinearBrowserDetail {
        try await check("detail")
        let issue = try record(issueID)
        if let remoteComment {
            self.remoteComment = nil
            _ = try appendComment(issueID: issueID, body: remoteComment, author: Self.users[1])
        }
        let rich = issue.number == 123
        var activity = [
            LinearBrowserActivity(
                id: "created", author: Self.users[0].name, action: "created this issue",
                createdAt: Self.start.addingTimeInterval(-86_400)
            )
        ]
        if rich {
            activity.append(LinearBrowserActivity(
                id: "started", author: Self.users[0].name, action: "moved from To Do to In Progress",
                createdAt: Self.start.addingTimeInterval(-3_600)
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
                """ : nil,
            labels: rich ? ["Bug", "macOS"] : [],
            links: rich ? [LinearBrowserLink(title: "Design notes", url: "https://example.com/design")] : [],
            comments: issue.comments, states: Self.states, users: Self.users,
            activity: activity + issue.history, related: related.compactMap { records[$0]?.row },
            projectIcon: issue.inCycle ? "Cpu" : nil, projectColor: issue.inCycle ? "#F2994A" : nil,
            labelColors: rich ? ["Bug": "#E34850", "macOS": "#4765D6"] : [:]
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
        }
        issue.updatedAt = Self.start.addingTimeInterval(Double(nextID))
        issue.history.append(LinearBrowserActivity(
            id: "history-\(nextID)", author: account.viewerName, action: action, createdAt: issue.updatedAt
        ))
        nextID += 1
        records[issueID] = issue
        return issue.row
    }

    func comment(issueID: String, body: String) async throws -> LinearBrowserComment {
        try await check("comment")
        return try appendComment(issueID: issueID, body: body, author: Self.users[0])
    }

    @discardableResult
    func appendComment(issueID: String, body: String, author: LinearUser) throws -> LinearBrowserComment {
        var issue = try record(issueID)
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LinearError.failed("Enter a comment.")
        }
        let comment = LinearBrowserComment(
            id: "comment-\(nextID)", author: author.name, body: body,
            createdAt: Self.start.addingTimeInterval(Double(nextID))
        )
        nextID += 1
        issue.comments.append(comment)
        issue.updatedAt = comment.createdAt
        records[issueID] = issue
        return comment
    }
}
#endif
