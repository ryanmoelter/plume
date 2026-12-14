import Foundation

nonisolated enum LinearBrowserFilter: Hashable, CaseIterable, Sendable {
    case currentCycle
    case assignedToMe
}

nonisolated enum LinearBrowserChange: Equatable, Sendable {
    case state(String)
    case priority(Int)
    case assignee(String?)
}

nonisolated struct LinearBrowserIssue: Identifiable, Equatable, Sendable {
    let snapshot: LinearIssueSnapshot
    let priority: Int
    let estimate: Double?
    let cycle: String?
    let project: String?

    var id: String { snapshot.id }
    var issue: LinearIssue { snapshot.issue }
    var stateID: String { snapshot.state.id }
    var assigneeID: String? { snapshot.assignee?.id }
    var updatedAt: Date { snapshot.updatedAt }
}

nonisolated struct LinearBrowserDetail: Equatable, Sendable {
    var row: LinearBrowserIssue
    let description: String?
    let labels: [String]
    let links: [LinearBrowserLink]
    var comments: [LinearBrowserComment]
    let states: [LinearWorkflowState]
    let users: [LinearUser]
    let activity: [LinearBrowserActivity]
    let related: [LinearBrowserIssue]
    let projectIcon: String?
    let projectColor: String?
    let labelColors: [String: String]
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

nonisolated protocol LinearIssueBrowsing: Sendable {
    func issues(filter: LinearBrowserFilter) async throws -> [LinearBrowserIssue]
    func detail(issueID: String) async throws -> LinearBrowserDetail
    func update(issueID: String, change: LinearBrowserChange) async throws -> LinearBrowserIssue
    func comment(issueID: String, body: String) async throws -> LinearBrowserComment
}

extension LinearStore {
    func browserIssues(orgID: String, filter: LinearBrowserFilter) async throws -> [LinearBrowserIssue] {
        try await browserRequest(orgID: orgID) { client in
            try await client.issues(filter: filter)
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

    func browserComment(orgID: String, issueID: String, body: String) async throws -> LinearBrowserComment {
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LinearError.failed("Enter a comment.")
        }
        return try await browserRequest(orgID: orgID) { client in
            try await client.comment(issueID: issueID, body: body)
        }
    }
}
