import Foundation

nonisolated enum LinearBrowserFilter: Hashable, CaseIterable, Sendable {
    case currentCycle
    case assignedToMe
}

nonisolated enum LinearBrowserChange: Equatable, Sendable {
    case state(String)
    case priority(Int)
    case assignee(String?)
    case estimate(Double?)
    case cycle(String?)
    case project(String?)
    case addLabel(String)
    case removeLabel(String)
    case dueDate(String?)
}

nonisolated struct LinearBrowserOption: Identifiable, Equatable, Sendable, Decodable {
    let id: String
    let name: String
    var color: String?
    var icon: String?
    var group: String?
}

nonisolated struct LinearBrowserEstimate: Equatable, Sendable {
    let value: Double
    let name: String

    static func choices(type: String, extended: Bool, allowZero: Bool) -> [Self] {
        let values: [Int]
        switch type {
        case "tShirt", "fibonacci": values = [1, 2, 3, 5, 8, 13, 21]
        case "linear": values = [1, 2, 3, 4, 5, 6, 7]
        case "exponential": values = [1, 2, 4, 8, 16, 32, 64]
        default: return []
        }
        let sizes = ["XS", "S", "M", "L", "XL", "XXL", "XXXL"]
        var choices = allowZero ? [Self(value: 0, name: "0")] : []
        for (index, value) in values.prefix(extended ? 7 : 5).enumerated() {
            choices.append(Self(value: Double(value), name: type == "tShirt" ? sizes[index] : String(value)))
        }
        return choices
    }

    static func name(_ value: Double, in choices: [Self]) -> String {
        choices.first { $0.value == value }?.name ?? value.formatted()
    }
}

nonisolated struct LinearBrowserIssue: Identifiable, Equatable, Sendable {
    let snapshot: LinearIssueSnapshot
    let priority: Int
    let estimate: Double?
    let cycleOption: LinearBrowserOption?
    let inCurrentCycle: Bool
    let projectOption: LinearBrowserOption?
    let labelIDs: [String]

    var cycle: String? { cycleOption?.name }
    var cycleID: String? { cycleOption?.id }
    var project: String? { projectOption?.name }
    var projectID: String? { projectOption?.id }

    var id: String { snapshot.id }
    var issue: LinearIssue { snapshot.issue }
    var stateID: String { snapshot.state.id }
    var assigneeID: String? { snapshot.assignee?.id }
    var updatedAt: Date { snapshot.updatedAt }
}

nonisolated struct LinearBrowserDetail: Equatable, Sendable {
    var row: LinearBrowserIssue
    let description: String?
    let availableLabels: [LinearBrowserOption]
    let estimates: [LinearBrowserEstimate]
    let cycles: [LinearBrowserOption]
    let projects: [LinearBrowserOption]
    let links: [LinearBrowserLink]
    var comments: [LinearBrowserComment]
    let states: [LinearWorkflowState]
    let users: [LinearUser]
    let activity: [LinearBrowserActivity]
    let related: [LinearBrowserIssue]
    var projectIcon: String? { row.projectOption?.icon }
    var projectColor: String? { row.projectOption?.color }
    var estimateName: String? { row.estimate.map { LinearBrowserEstimate.name($0, in: estimates) } }
    var selectedLabels: [LinearBrowserOption] {
        row.labelIDs.compactMap { id in availableLabels.first { $0.id == id } }
    }
}

nonisolated struct LinearBrowserActivity: Identifiable, Equatable, Sendable {
    let id: String
    let author: String
    let action: String
    let createdAt: Date
}

nonisolated enum LinearPriority {
    static let names = ["No priority", "Urgent", "High", "Medium", "Low"]

    static func title(_ priority: Int) -> String {
        names.indices.contains(priority) ? names[priority] : "Unknown"
    }
}

nonisolated struct LinearBrowserLink: Decodable, Equatable, Sendable {
    let title: String
    let url: String
}

nonisolated struct LinearBrowserComment: Identifiable, Equatable, Sendable {
    let id: String
    let author: String
    let body: String
    let createdAt: Date
}

nonisolated struct LinearBrowserPage: Sendable {
    let issues: [LinearBrowserIssue]
    let nextCursor: String?
}

nonisolated protocol LinearIssueBrowsing: Sendable {
    /// One page, newest update first.
    func issues(filter: LinearBrowserFilter, cursor: String?) async throws -> LinearBrowserPage
    func detail(issueID: String) async throws -> LinearBrowserDetail
    func update(issueID: String, change: LinearBrowserChange) async throws -> LinearBrowserIssue
    /// Returns the existing comment if one already has this `id`, so a retry never posts twice.
    func comment(issueID: String, id: String, body: String) async throws -> LinearBrowserComment
}

extension LinearStore {
    func browserStates(orgID: String, teamID: String) -> [LinearWorkflowState] {
#if DEBUG
        if let browserFixture {
            return browserFixture.account.orgID == orgID && teamID == "app" ? LinearBrowserFixture.states : []
        }
#endif
        return catalog(orgID: orgID)?.teams.first { $0.id == teamID }?.states ?? []
    }

    func browserIssues(orgID: String, filter: LinearBrowserFilter, cursor: String?) async throws -> LinearBrowserPage {
        try await browserRequest(orgID: orgID) { client in
            try await client.issues(filter: filter, cursor: cursor)
        }
    }

    func browserDetail(orgID: String, issueID: String) async throws -> LinearBrowserDetail {
        try await browserRequest(orgID: orgID, snapshots: { [$0.row.snapshot] }) { client in
            try await client.detail(issueID: issueID)
        }
    }

    func browserUpdate(orgID: String, issueID: String, change: LinearBrowserChange) async throws -> LinearBrowserIssue {
        try await browserRequest(orgID: orgID, snapshots: { [$0.snapshot] }) { client in
            try await client.update(issueID: issueID, change: change)
        }
    }

    func browserComment(orgID: String, issueID: String, id: String, body: String) async throws -> LinearBrowserComment {
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LinearError.failed("Enter a comment.")
        }
        return try await browserRequest(orgID: orgID) { client in
            try await client.comment(issueID: issueID, id: id, body: body)
        }
    }
}
