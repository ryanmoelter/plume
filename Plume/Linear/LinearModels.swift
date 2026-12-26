import Foundation

/// Linear's fixed workflow categories. Every team names its own states, but
/// each one belongs to exactly one of these, which is what lets Plume tell
/// "In Progress" from "In Review" without knowing either name.
nonisolated enum LinearStateType: Sendable, Equatable, Hashable, Codable {
    case triage
    case backlog
    case unstarted
    case started
    case completed
    case canceled
    case duplicate
    case other(String)

    var isFinished: Bool {
        switch self {
        case .completed, .canceled, .duplicate: true
        case .triage, .backlog, .unstarted, .started, .other: false
        }
    }

    init(rawValue: String) {
        switch rawValue.lowercased() {
        case "triage": self = .triage
        case "backlog": self = .backlog
        case "unstarted": self = .unstarted
        case "started": self = .started
        case "completed": self = .completed
        case "canceled", "cancelled": self = .canceled
        case "duplicate": self = .duplicate
        default: self = .other(rawValue)
        }
    }

    var rawValue: String {
        switch self {
        case .triage: "triage"
        case .backlog: "backlog"
        case .unstarted: "unstarted"
        case .started: "started"
        case .completed: "completed"
        case .canceled: "canceled"
        case .duplicate: "duplicate"
        case .other(let raw): raw
        }
    }

    init(from decoder: any Decoder) throws {
        self.init(rawValue: try decoder.singleValueContainer().decode(String.self))
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

nonisolated struct LinearWorkflowState: Sendable, Equatable, Hashable, Codable {
    let id: String
    let name: String
    let type: LinearStateType
    /// A `#rrggbb` hex string, as Linear reports it.
    let color: String
    /// Order within the team's states; nil in caches written before it was fetched.
    var position: Double? = nil
}

nonisolated struct LinearTeam: Sendable, Equatable, Codable {
    let id: String
    /// The uppercase identifier prefix, `PLUME` in `PLUME-102`.
    let key: String
    let name: String
    let states: [LinearWorkflowState]
}

/// How far Linear fills a `started` state's circle, by where the state sits
/// among its team's started states.
nonisolated enum LinearStartedProgress: String, Sendable, Hashable, Codable {
    case quarter, half, threeQuarters

    /// A lone started state reads as half; two read as half and three
    /// quarters; three or more run from a quarter to three quarters.
    init(position: Double, among startedPositions: [Double]) {
        let count = startedPositions.count
        let rank = startedPositions.count { $0 < position }
        switch count {
        case ...1:
            self = .half
        case 2:
            self = rank == 0 ? .half : .threeQuarters
        default:
            let fraction = Double(min(rank, count - 1)) / Double(count - 1)
            self = fraction < 0.25 ? .quarter : fraction > 0.75 ? .threeQuarters : .half
        }
    }

    /// Read from the first of `catalogs` that defines the team. Half for any
    /// other state type, and when no catalog knows the team or the position.
    init(stateType: LinearStateType, position: Double?, teamKey: String, catalogs: [LinearCatalog]) {
        guard stateType == .started else {
            self = .half
            return
        }
        let team = catalogs.lazy.compactMap { $0.team(key: teamKey) }.first
        self = team?.startedProgress(position: position) ?? .half
    }
}

nonisolated extension LinearTeam {
    func startedProgress(position: Double?) -> LinearStartedProgress {
        guard let position else { return .half }
        return LinearStartedProgress(position: position, among: states.filter { $0.type == .started }.compactMap(\.position))
    }
}

/// One workspace's teams and their workflow states. Small and slow-changing,
/// so it is cached on disk and refreshed rarely.
nonisolated struct LinearCatalog: Sendable, Equatable, Codable {
    let orgID: String
    let teams: [LinearTeam]
    let fetchedAt: Date
    /// The API key's user in this workspace. Nil in a catalog saved before
    /// it was fetched, until the next refresh.
    var viewerID: String?

    var teamKeys: Set<String> { Set(teams.map(\.key)) }

    var hasStatePositions: Bool {
        teams.allSatisfy { $0.states.allSatisfy { $0.position != nil } }
    }

    func team(key: String) -> LinearTeam? {
        teams.first { $0.key == key.uppercased() }
    }
}

/// A connected Linear workspace. The API key lives in Keychain under
/// `orgID`; this metadata lives in UserDefaults.
nonisolated struct LinearAccount: Sendable, Equatable, Hashable, Codable, Identifiable {
    let orgID: String
    let orgName: String
    /// The workspace's URL slug, `plume-term` in `linear.app/plume-term/…`.
    let urlKey: String
    let viewerName: String
    /// Accounts saved before Plume requested the viewer ID acquire it on the next key change.
    var viewerID: String? = nil

    var id: String { orgID }
}

nonisolated struct LinearIssue: Sendable, Equatable, Codable {
    let identifier: String
    let title: String
    let url: String
    let stateName: String
    let stateType: LinearStateType
    let stateColor: String
    var statePosition: Double? = nil
    let assigneeName: String?
    let teamKey: String
    /// The description's opening lines, from `LinearIssue.summary(ofDescription:)`.
    var summary: String? = nil
    /// Linear's `TimelessDate`, `yyyy-MM-dd`.
    var dueDate: String? = nil
    /// `LinearStore` sets it from the owning workspace's catalog when it
    /// hands the issue out.
    var startedProgress: LinearStartedProgress = .half

    func resolvingProgress(in catalogs: [LinearCatalog]) -> LinearIssue {
        var issue = self
        issue.startedProgress = LinearStartedProgress(
            stateType: stateType, position: statePosition, teamKey: teamKey, catalogs: catalogs
        )
        return issue
    }
}

nonisolated extension LinearIssue {
    static let summaryLineLimit = 2
    static let summaryLengthLimit = 240

    /// The first lines of a markdown description that carry prose, with their
    /// block markers dropped. Nil when there are none.
    static func summary(ofDescription description: String?) -> String? {
        guard let description else { return nil }
        var lines: [String] = []
        for raw in description.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("---") || line.hasPrefix("+++") || line.hasPrefix("![") { continue }
            while let marker = ["#", ">", "- [ ] ", "- [x] ", "- ", "* "].first(where: { line.hasPrefix($0) }) {
                line = String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
            }
            guard !line.isEmpty else { continue }
            lines.append(line)
            if lines.count == summaryLineLimit { break }
        }
        guard !lines.isEmpty else { return nil }
        let joined = lines.joined(separator: "\n")
        guard joined.count > summaryLengthLimit else { return joined }
        return String(joined.prefix(summaryLengthLimit)).trimmingCharacters(in: .whitespaces) + "…"
    }
}

nonisolated struct LinearUser: Sendable, Equatable, Codable {
    let id: String
    /// The display name where Linear has one, else the full name.
    let name: String
}

/// One issue as the API returns it, with the ids and timestamps the sync
/// cache keys and orders by. `LinearSyncCache` splits it into its tables.
nonisolated struct LinearIssueSnapshot: Sendable, Equatable {
    let id: String
    let updatedAt: Date
    let archivedAt: Date?
    /// In the trash, which is how Linear deletes.
    let isTrashed: Bool
    let state: LinearWorkflowState
    let assignee: LinearUser?
    let teamID: String
    let issue: LinearIssue
}

/// One page of the delta query, newest first.
nonisolated struct LinearIssuePage: Sendable, Equatable {
    let issues: [LinearIssueSnapshot]
    let nextCursor: String?
}

/// What an issue line knows right now. An enum rather than an optional for the
/// same reason as `PullRequestFetchState`: offline must never read as "no
/// such issue".
nonisolated enum LinearIssueFetchState: Sendable, Equatable {
    case issue(LinearIssue)
    /// The last refresh failed; this is the last good answer.
    case stale(LinearIssue, reason: String)
    case loading
    /// The owning workspace answered and has no such issue.
    case notFound
    /// No connected workspace has this issue's team key.
    case noWorkspace
    case failed(String)
    case unauthorized
    case rateLimited(until: Date)

    var issue: LinearIssue? {
        switch self {
        case .issue(let issue), .stale(let issue, _): issue
        default: nil
        }
    }
}

nonisolated enum LinearError: LocalizedError, Equatable {
    case unauthorized
    case rateLimited(until: Date)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .unauthorized: "Linear rejected the API key."
        case .rateLimited(let until): "Linear rate limit reached until \(until.formatted(date: .omitted, time: .shortened))."
        case .failed(let message): message
        }
    }
}

nonisolated extension LinearIssueFetchState {
    static func failing(_ error: any Error) -> LinearIssueFetchState {
        switch error as? LinearError {
        case .unauthorized: .unauthorized
        case .rateLimited(let until): .rateLimited(until: until)
        case .failed(let message): .failed(message)
        case nil: .failed(error.localizedDescription)
        }
    }
}

/// Linear's budget for one API key, from the `X-RateLimit-Requests-*` headers.
nonisolated struct LinearRateLimit: Sendable, Equatable {
    let limit: Int
    let remaining: Int
    let resetAt: Date
}

/// A link persisted on a task.
nonisolated struct LinearIssueRef: Sendable, Equatable, Hashable, Codable {
    let identifier: String

    init(identifier: String) {
        self.identifier = identifier.uppercased()
    }
}

nonisolated struct LinearSubagentRef: Sendable, Equatable, Hashable {
    let id: String
    let label: String
}

/// Where a tool call stands, from its result.
nonisolated enum LinearCallOutcome: Sendable, Equatable, Hashable {
    /// The call has no result yet, so a write may not have landed.
    case pending
    case succeeded
    case failed
}

/// One Linear tool call an agent made, reduced to what classification needs.
nonisolated struct LinearEvidence: Sendable, Equatable, Hashable {
    let identifier: String
    /// The MCP tool's own name, `save_issue` in `mcp__linear__save_issue`.
    let tool: String
    /// The `state` a `save_issue` call asked for: a name, a type or an id.
    let requestedState: String?
    let subagent: LinearSubagentRef?
    let outcome: LinearCallOutcome
    /// A `save_issue` call whose input named no existing issue, so it created
    /// one rather than updating it.
    var isCreate: Bool = false

    var isWrite: Bool { tool == "save_issue" || tool == "update_issue" }
}

nonisolated enum LinearLinkRole: Sendable, Equatable, Comparable {
    case working
    case mentioned
}

/// Why an issue is linked. Declaration order is display order.
nonisolated enum LinearLinkSource: Sendable, Equatable, Hashable, Comparable {
    case manual
    case branch
    case promoted
    case agentStarted
    /// Named by a pull request the info pane shows.
    case pullRequest
    case agent
    /// Named in the conversation's prose, by URL or by identifier.
    case conversation
    /// The user unlinked it, which overrides every other source.
    case unlinked
}

/// One issue as a task shows it, after every source has been folded together.
nonisolated struct LinkedLinearIssue: Sendable, Equatable, Identifiable {
    let identifier: String
    let role: LinearLinkRole
    let sources: Set<LinearLinkSource>
    /// Subagents that touched the issue, in first-seen order.
    let subagents: [LinearSubagentRef]
    let touchedByMainAgent: Bool
    /// True when an agent's own `save_issue` call created this issue during
    /// the conversation, rather than it already existing.
    var createdByAgent: Bool = false

    var id: String { identifier }
}
