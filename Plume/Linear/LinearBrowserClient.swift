import Foundation

nonisolated extension LinearGraphQLClient {
    private struct Page<Node: Decodable>: Decodable {
        let nodes: [Node]
        let pageInfo: LinearQuery.PageInfo
    }

    private struct Name: Decodable {
        let name: String
    }

    private struct Label: Decodable {
        let id: String
        let name: String
        let color: String
        let parent: Name?

        var option: LinearBrowserOption {
            LinearBrowserOption(id: id, name: name, color: color, group: parent?.name)
        }
    }

    private struct Cycle: Decodable {
        let id: String
        let number: Int
        let name: String?
        let isActive: Bool

        var option: LinearBrowserOption {
            LinearBrowserOption(id: id, name: name ?? "Cycle \(number)")
        }
    }

    private struct EstimateSettings: Decodable {
        struct Parent: Decodable { let id: String }
        let issueEstimationType: String
        let issueEstimationAllowZero: Bool
        let issueEstimationExtended: Bool
        let inheritIssueEstimation: Bool
        let parent: Parent?
    }

    private struct ParentResponse: Decodable {
        let team: EstimateSettings
    }

    private func estimateChoices(_ settings: EstimateSettings) async throws -> [LinearBrowserEstimate] {
        var current = settings
        var seen: Set<String> = []
        while current.inheritIssueEstimation, let id = current.parent?.id, seen.insert(id).inserted {
            let query = "query { team(id: \(LinearQuery.jsonString(id))) { \(Self.estimateFields) } }"
            current = try await request(ParentResponse.self, query).team
        }
        return LinearBrowserEstimate.choices(
            type: current.issueEstimationType, extended: current.issueEstimationExtended,
            allowZero: current.issueEstimationAllowZero
        )
    }

    private struct Relation: Decodable {
        let target: Row
    }

    private struct History: Decodable {
        typealias User = LinearQuery.IssueNode.Assignee
        struct RelationChange: Decodable { let identifier: String }

        let id: String
        let createdAt: Date
        let actor: User?
        let fromState: Name?
        let toState: Name?
        let fromAssignee: User?
        let toAssignee: User?
        let toPriority: Int?
        let fromCycle: Cycle?
        let toCycle: Cycle?
        let fromProject: Name?
        let toProject: Name?
        let fromEstimate: Double?
        let toEstimate: Double?
        let fromDueDate: String?
        let toDueDate: String?
        let toTitle: String?
        let updatedDescription: Bool?
        let addedLabels: [Name]?
        let removedLabels: [Name]?
        let relationChanges: [RelationChange]?

        func activity(estimates: [LinearBrowserEstimate]) -> LinearBrowserActivity {
            var changes: [String] = []
            if let toState {
                let previous = fromState.map { " from \($0.name)" } ?? ""
                changes.append("moved\(previous) to \(toState.name)")
            }
            if let toPriority { changes.append("set priority to \(LinearPriority.title(toPriority))") }
            if let toCycle { changes.append("moved to \(toCycle.option.name)") }
            else if fromCycle != nil { changes.append("removed the cycle") }
            if let toProject { changes.append("moved to \(toProject.name)") }
            else if fromProject != nil { changes.append("removed the project") }
            if let toEstimate {
                changes.append("set estimate to \(LinearBrowserEstimate.name(toEstimate, in: estimates))")
            } else if fromEstimate != nil { changes.append("removed the estimate") }
            if let toDueDate { changes.append("set due date to \(toDueDate)") }
            else if fromDueDate != nil { changes.append("removed the due date") }
            if let toAssignee {
                changes.append("assigned this to \(toAssignee.displayName ?? toAssignee.name ?? toAssignee.id)")
            } else if fromAssignee != nil {
                changes.append("removed the assignee")
            }
            if let toTitle { changes.append("changed the title to “\(toTitle)”") }
            if updatedDescription == true { changes.append("updated the description") }
            if let addedLabels, !addedLabels.isEmpty {
                changes.append("added \(addedLabels.map(\.name).joined(separator: ", "))")
            }
            if let removedLabels, !removedLabels.isEmpty {
                changes.append("removed \(removedLabels.map(\.name).joined(separator: ", "))")
            }
            if let relationChanges, !relationChanges.isEmpty {
                changes.append("changed links to \(relationChanges.map(\.identifier).joined(separator: ", "))")
            }
            return LinearBrowserActivity(
                id: id, author: actor?.displayName ?? actor?.name ?? "Unknown author",
                action: changes.isEmpty ? "updated this issue" : changes.joined(separator: " · "), createdAt: createdAt
            )
        }
    }

    private struct Row: Decodable {
        struct Fields: Decodable {
            let priority: Int
            let estimate: Double?
            let cycle: Cycle?
            let project: LinearBrowserOption?
            let labelIds: [String]
        }

        let node: LinearQuery.IssueNode
        let value: LinearBrowserIssue

        init(from decoder: any Decoder) throws {
            node = try LinearQuery.IssueNode(from: decoder)
            let fields = try Fields(from: decoder)
            value = LinearBrowserIssue(
                snapshot: node.snapshot, priority: fields.priority, estimate: fields.estimate,
                cycleOption: fields.cycle?.option, inCurrentCycle: fields.cycle?.isActive == true,
                projectOption: fields.project, labelIDs: fields.labelIds
            )
        }
    }

    private struct ListResponse: Decodable {
        let issues: Page<Row>
    }

    private struct Comment: Decodable {
        let id: String
        let createdAt: Date
        let body: String
        let user: LinearQuery.IssueNode.Assignee?

        var value: LinearBrowserComment {
            LinearBrowserComment(
                id: id, author: user?.displayName ?? user?.name ?? "Unknown author", body: body, createdAt: createdAt
            )
        }
    }

    private struct DetailResponse: Decodable {
        struct Info: Decodable {
            struct Team: Decodable {
                let members: Page<LinearQuery.IssueNode.Assignee>?
                let states: Page<LinearWorkflowState>?
                let cyclesEnabled: Bool
                let cycles: Page<Cycle>?
                let projects: Page<LinearBrowserOption>?
                let labels: Page<Label>?
            }
            let createdAt: Date
            let creator: LinearQuery.IssueNode.Assignee?
            let settings: EstimateSettings
            let labels: Page<Label>?
            let attachments: Page<LinearBrowserLink>?
            let comments: Page<Comment>?
            let history: Page<History>?
            let relations: Page<Relation>?
            let inverseRelations: Page<Relation>?
            let team: Team
        }

        let row: Row
        let info: Info
        let issueLabels: Page<Label>?

        enum Keys: CodingKey { case issue, issueLabels }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            row = try container.decode(Row.self, forKey: .issue)
            info = try container.decode(Info.self, forKey: .issue)
            issueLabels = try container.decodeIfPresent(Page<Label>.self, forKey: .issueLabels)
        }
    }

    private struct UpdateResponse: Decodable {
        struct Update: Decodable { let success: Bool; let issue: Row? }
        let issueUpdate: Update
    }

    private struct CommentResponse: Decodable {
        struct Create: Decodable { let success: Bool; let comment: Comment? }
        let commentCreate: Create
    }

    private struct CommentLookup: Decodable {
        let comment: Comment
    }

    private static let cycleFields = "id number name isActive"
    private static let projectFields = "id name color icon"
    private static let labelFields = "id name color parent { name }"
    private static let estimateFields = """
        issueEstimationType issueEstimationAllowZero issueEstimationExtended inheritIssueEstimation parent { id }
        """
    private static let rowFields = """
        \(LinearQuery.issueFields) priority estimate labelIds cycle { \(cycleFields) } project { \(projectFields) }
        """
    private static let historyFields = """
        id createdAt actor { id displayName name }
        fromState { name } toState { name } toPriority
        fromAssignee { id } toAssignee { id displayName name }
        fromCycle { \(cycleFields) } toCycle { \(cycleFields) } fromProject { name } toProject { name }
        fromEstimate toEstimate fromDueDate toDueDate
        toTitle updatedDescription addedLabels { name } removedLabels { name } relationChanges { identifier }
        """
    private static let commentFields = "id createdAt body user { id name displayName }"

    private func request<Response: Decodable>(
        _ type: Response.Type, _ query: String, cursor: String? = nil, isMutation: Bool = false
    ) async throws -> Response {
        try await send(query, cursor: cursor, isMutation: isMutation) { try LinearQuery.decodePayload(type, from: $0) }
    }
}

extension LinearGraphQLClient: LinearIssueBrowsing {
    nonisolated func issues(filter: LinearBrowserFilter, cursor: String?) async throws -> LinearBrowserPage {
        let predicate = switch filter {
        case .currentCycle: "cycle: { isActive: { eq: true } }"
        case .assignedToMe: "assignee: { isMe: { eq: true } }"
        }
        let query = """
            query($cursor: String) {
              issues(first: 100, after: $cursor, orderBy: updatedAt, filter: { \(predicate) }) {
                nodes { \(Self.rowFields) } pageInfo { hasNextPage endCursor }
              }
            }
            """
        let page = try await request(ListResponse.self, query, cursor: cursor).issues
        return LinearBrowserPage(
            issues: page.nodes.map(\.value).filter { !$0.snapshot.isTrashed }, nextCursor: page.pageInfo.next
        )
    }

    nonisolated func detail(issueID: String) async throws -> LinearBrowserDetail {
        var pages = DetailPages()
        var teamID: String?
        var response: DetailResponse
        repeat {
            try Task.checkCancellation()
            let query = """
                query {
                  \(pages.workspaceLabels.field("issueLabels", Self.labelFields, filter: "isGroup: { eq: false }, team: { null: true }"))
                  issue(id: \(LinearQuery.jsonString(issueID))) {
                    \(Self.rowFields)
                    createdAt creator { id displayName name } settings: team { \(Self.estimateFields) }
                    \(pages.labels.field("labels", Self.labelFields))
                    \(pages.history.field("history", Self.historyFields, first: 25))
                    \(pages.relations.field("relations", "target: relatedIssue { \(Self.rowFields) }", first: 25))
                    \(pages.inverseRelations.field("inverseRelations", "target: issue { \(Self.rowFields) }", first: 25))
                    \(pages.attachments.field("attachments", "title url"))
                    \(pages.comments.field("comments", Self.commentFields))
                    team {
                      id cyclesEnabled
                      \(pages.cycles.field("cycles", Self.cycleFields, filter: "or: [{ isActive: { eq: true } }, { isFuture: { eq: true } }]"))
                      \(pages.projects.field("projects", Self.projectFields))
                      \(pages.teamLabels.field("labels", Self.labelFields, filter: "isGroup: { eq: false }"))
                      \(pages.states.field("states", "id name type color position"))
                      \(pages.members.field("members", "id name displayName"))
                    }
                  }
                }
                """
            response = try await request(DetailResponse.self, query)
            if let teamID, teamID != response.row.node.team.id {
                throw LinearError.failed("The issue moved to another team. Reload to see its properties.")
            }
            teamID = response.row.node.team.id
            pages.workspaceLabels.append(response.issueLabels)
            pages.append(response.info)
        } while pages.hasMore
        let creator = response.info.creator
        let created = LinearBrowserActivity(
            id: "created", author: creator?.displayName ?? creator?.name ?? "Unknown author",
            action: "created this issue", createdAt: response.info.createdAt
        )
        var seen: Set<String> = [response.row.value.id]
        let related = (pages.relations.nodes + pages.inverseRelations.nodes).map(\.target.value)
            .filter { !$0.snapshot.isTrashed && seen.insert($0.id).inserted }
        let estimates = try await estimateChoices(response.info.settings)
        var seenLabels: Set<String> = []
        let labels = (pages.labels.nodes + pages.teamLabels.nodes + pages.workspaceLabels.nodes)
            .filter { seenLabels.insert($0.id).inserted }.map(\.option)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return LinearBrowserDetail(
            row: response.row.value,
            description: response.row.node.description,
            availableLabels: labels,
            estimates: estimates,
            cycles: response.info.team.cyclesEnabled ? pages.cycles.nodes.sorted { $0.number < $1.number }.map(\.option) : [],
            projects: pages.projects.nodes.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
            links: pages.attachments.nodes,
            comments: pages.comments.nodes.map(\.value).sorted { $0.createdAt < $1.createdAt },
            states: pages.states.nodes.sorted { ($0.position ?? 0) < ($1.position ?? 0) },
            users: pages.members.nodes.map { LinearUser(id: $0.id, name: $0.displayName ?? $0.name ?? $0.id) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
            activity: [created] + pages.history.nodes.map { $0.activity(estimates: estimates) },
            related: related
        )
    }

    nonisolated func update(issueID: String, change: LinearBrowserChange) async throws -> LinearBrowserIssue {
        let input = switch change {
        case .state(let id): "stateId: \(LinearQuery.jsonString(id))"
        case .priority(let priority): "priority: \(priority)"
        case .assignee(let id): "assigneeId: \(id.map(LinearQuery.jsonString) ?? "null")"
        case .cycle(let id): "cycleId: \(id.map(LinearQuery.jsonString) ?? "null")"
        case .project(let id): "projectId: \(id.map(LinearQuery.jsonString) ?? "null")"
        case .estimate(nil): "estimate: null"
        case .estimate(let value?):
            if let points = Int(exactly: value), (0...64).contains(points) {
                "estimate: \(points)"
            } else {
                throw LinearError.failed("Invalid estimate.")
            }
        case .addLabel(let id): "addedLabelIds: [\(LinearQuery.jsonString(id))]"
        case .removeLabel(let id): "removedLabelIds: [\(LinearQuery.jsonString(id))]"
        case .dueDate(let date): "dueDate: \(date.map(LinearQuery.jsonString) ?? "null")"
        }
        let query = """
            mutation {
              issueUpdate(id: \(LinearQuery.jsonString(issueID)), input: { \(input) }) {
                success issue { \(Self.rowFields) }
              }
            }
            """
        let result = try await request(UpdateResponse.self, query, isMutation: true).issueUpdate
        guard result.success, let issue = result.issue else { throw LinearError.failed("Linear declined the issue change.") }
        return issue.value
    }

    nonisolated func comment(issueID: String, id: String, body: String) async throws -> LinearBrowserComment {
        let input = "id: \(LinearQuery.jsonString(id)), issueId: \(LinearQuery.jsonString(issueID)), body: \(LinearQuery.jsonString(body))"
        let query = """
            mutation {
              commentCreate(input: { \(input) }) {
                success comment { \(Self.commentFields) }
              }
            }
            """
        do {
            let result = try await request(CommentResponse.self, query, isMutation: true).commentCreate
            guard result.success, let comment = result.comment else { throw LinearError.failed("Linear declined the comment.") }
            return comment.value
        } catch LinearError.failed(let message) {
            // Linear documents no error code for an ID already in use, so look for the comment itself.
            let lookup = "query { comment(id: \(LinearQuery.jsonString(id))) { \(Self.commentFields) } }"
            guard let existing = try? await request(CommentLookup.self, lookup) else { throw LinearError.failed(message) }
            return existing.comment.value
        }
    }
}

nonisolated extension LinearGraphQLClient {
    private struct Connection<Node: Decodable> {
        var nodes: [Node] = []
        var cursor: String?

        private var finished = false

        func field(_ name: String, _ fields: String, first: Int = 100, filter: String? = nil) -> String {
            if finished { return "" }
            let after = cursor.map { ", after: \(LinearQuery.jsonString($0))" } ?? ""
            let predicate = filter.map { ", filter: { \($0) }" } ?? ""
            return "\(name)(first: \(first)\(after)\(predicate)) { nodes { \(fields) } pageInfo { hasNextPage endCursor } }"
        }

        mutating func append(_ page: Page<Node>?) {
            guard let page, !finished else { return }
            nodes.append(contentsOf: page.nodes)
            cursor = page.pageInfo.next
            finished = cursor == nil
        }
    }

    private struct DetailPages {
        var history = Connection<History>()
        var relations = Connection<Relation>()
        var inverseRelations = Connection<Relation>()
        var labels = Connection<Label>()
        var workspaceLabels = Connection<Label>()
        var teamLabels = Connection<Label>()
        var cycles = Connection<Cycle>()
        var projects = Connection<LinearBrowserOption>()
        var attachments = Connection<LinearBrowserLink>()
        var comments = Connection<Comment>()
        var states = Connection<LinearWorkflowState>()
        var members = Connection<LinearQuery.IssueNode.Assignee>()

        var hasMore: Bool {
            labels.cursor != nil || attachments.cursor != nil || comments.cursor != nil
                || workspaceLabels.cursor != nil || teamLabels.cursor != nil
                || cycles.cursor != nil || projects.cursor != nil
                || states.cursor != nil || members.cursor != nil
                || history.cursor != nil || relations.cursor != nil || inverseRelations.cursor != nil
        }

        mutating func append(_ info: DetailResponse.Info) {
            history.append(info.history)
            relations.append(info.relations)
            inverseRelations.append(info.inverseRelations)
            labels.append(info.labels)
            teamLabels.append(info.team.labels)
            cycles.append(info.team.cycles)
            projects.append(info.team.projects)
            attachments.append(info.attachments)
            comments.append(info.comments)
            states.append(info.team.states)
            members.append(info.team.members)
        }
    }
}
