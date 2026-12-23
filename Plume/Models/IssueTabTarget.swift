import Foundation

nonisolated struct IssueTabTarget: Codable, Hashable {
    let orgID: String
    let issueID: String
    var identifier: String
    var lastStatus: Status? = nil

    nonisolated struct Status: Codable, Equatable {
        let identifier: String?
        let issueTitle: String?
        let name: String
        let type: LinearStateType
        let color: String
        let progress: LinearStartedProgress
        let updatedAt: Date

        init(_ issue: LinearIssue, updatedAt: Date) {
            identifier = issue.identifier
            issueTitle = issue.title
            name = issue.stateName
            type = issue.stateType
            color = issue.stateColor
            progress = issue.startedProgress
            self.updatedAt = updatedAt
        }

        func matchesAppearance(of other: Self) -> Bool {
            issueTitle == other.issueTitle && name == other.name && type == other.type
                && color == other.color && progress == other.progress
        }
    }

    // Moving an issue to another team can change its identifier.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.orgID == rhs.orgID && lhs.issueID == rhs.issueID
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(orgID)
        hasher.combine(issueID)
    }
}
