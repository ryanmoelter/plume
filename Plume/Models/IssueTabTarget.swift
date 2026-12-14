nonisolated struct IssueTabTarget: Codable, Hashable {
    let orgID: String
    let issueID: String
    let identifier: String

    // Moving an issue to another team can change its identifier.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.orgID == rhs.orgID && lhs.issueID == rhs.issueID
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(orgID)
        hasher.combine(issueID)
    }
}
