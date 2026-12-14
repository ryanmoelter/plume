import Foundation

nonisolated extension LinearGraphQLClient {
    private struct Page<Node: Decodable>: Decodable {
        let nodes: [Node]
        let pageInfo: LinearQuery.PageInfo
    }

    private struct Name: Decodable {
        let name: String
        let color: String?
        let icon: String?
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
        let toTitle: String?
        let updatedDescription: Bool?
        let addedLabels: [Name]?
        let removedLabels: [Name]?
        let relationChanges: [RelationChange]?

        var activity: LinearBrowserActivity {
            var changes: [String] = []
            if let toState {
                let previous = fromState.map { " from \($0.name)" } ?? ""
                changes.append("moved\(previous) to \(toState.name)")
            }
            if let toPriority { changes.append("set priority to \(LinearPriority.title(toPriority))") }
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
            struct Cycle: Decodable { let number: Int; let name: String? }
            let priority: Int
            let estimate: Double?
            let cycle: Cycle?
            let project: Name?
        }

        let node: LinearQuery.IssueNode
        let value: LinearBrowserIssue

        init(from decoder: any Decoder) throws {
            node = try LinearQuery.IssueNode(from: decoder)
            let fields = try Fields(from: decoder)
            value = LinearBrowserIssue(
                snapshot: node.snapshot, priority: fields.priority, estimate: fields.estimate,
                cycle: fields.cycle.map { $0.name ?? "Cycle \($0.number)" }, project: fields.project?.name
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
            }
            let createdAt: Date
            let creator: LinearQuery.IssueNode.Assignee?
            let project: Name?
            let labels: Page<Name>?
            let attachments: Page<LinearBrowserLink>?
            let comments: Page<Comment>?
            let history: Page<History>?
            let relations: Page<Relation>?
            let inverseRelations: Page<Relation>?
            let team: Team
        }

        let row: Row
        let info: Info

        enum Keys: CodingKey { case issue }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            row = try container.decode(Row.self, forKey: .issue)
            info = try container.decode(Info.self, forKey: .issue)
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

    private static let rowFields = "\(LinearQuery.issueFields) priority estimate cycle { number name } project { name }"
    private static let historyFields = """
        id createdAt actor { id displayName name }
        fromState { name } toState { name } toPriority
        fromAssignee { id } toAssignee { id displayName name }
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
    nonisolated func issues(filter: LinearBrowserFilter) async throws -> [LinearBrowserIssue] {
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
        var seen: Set<String> = []
        var rows: [LinearBrowserIssue] = []
        var cursor: String?
        repeat {
            try Task.checkCancellation()
            let page = try await request(ListResponse.self, query, cursor: cursor).issues
            for row in page.nodes where !row.value.snapshot.isTrashed && seen.insert(row.value.id).inserted {
                rows.append(row.value)
            }
            cursor = page.pageInfo.next
        } while cursor != nil
        return rows
    }

    nonisolated func detail(issueID: String) async throws -> LinearBrowserDetail {
        var pages = DetailPages()
        var response: DetailResponse
        repeat {
            try Task.checkCancellation()
            let query = """
                query {
                  issue(id: \(LinearQuery.jsonString(issueID))) {
                    \(Self.rowFields)
                    createdAt creator { id displayName name } project { icon color }
                    \(pages.labels.field("labels", "name color"))
                    \(pages.history.field("history", Self.historyFields, first: 25))
                    \(pages.relations.field("relations", "target: relatedIssue { \(Self.rowFields) }", first: 25))
                    \(pages.inverseRelations.field("inverseRelations", "target: issue { \(Self.rowFields) }", first: 25))
                    \(pages.attachments.field("attachments", "title url"))
                    \(pages.comments.field("comments", Self.commentFields))
                    team {
                      id
                      \(pages.states.field("states", "id name type color position"))
                      \(pages.members.field("members", "id name displayName"))
                    }
                  }
                }
                """
            response = try await request(DetailResponse.self, query)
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
        var labelColors: [String: String] = [:]
        for label in pages.labels.nodes { labelColors[label.name] = label.color }
        return LinearBrowserDetail(
            row: response.row.value,
            description: response.row.node.description,
            labels: pages.labels.nodes.map(\.name),
            links: pages.attachments.nodes,
            comments: pages.comments.nodes.map(\.value).sorted { $0.createdAt < $1.createdAt },
            states: pages.states.nodes.sorted { ($0.position ?? 0) < ($1.position ?? 0) },
            users: pages.members.nodes.map { LinearUser(id: $0.id, name: $0.displayName ?? $0.name ?? $0.id) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending },
            activity: [created] + pages.history.nodes.map(\.activity),
            related: related, projectIcon: response.info.project?.icon, projectColor: response.info.project?.color,
            labelColors: labelColors
        )
    }

    nonisolated func update(issueID: String, change: LinearBrowserChange) async throws -> LinearBrowserIssue {
        let input = switch change {
        case .state(let id): "stateId: \(LinearQuery.jsonString(id))"
        case .priority(let priority): "priority: \(priority)"
        case .assignee(let id): "assigneeId: \(id.map(LinearQuery.jsonString) ?? "null")"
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

    nonisolated func comment(issueID: String, body: String) async throws -> LinearBrowserComment {
        let query = """
            mutation {
              commentCreate(input: { issueId: \(LinearQuery.jsonString(issueID)), body: \(LinearQuery.jsonString(body)) }) {
                success comment { \(Self.commentFields) }
              }
            }
            """
        let result = try await request(CommentResponse.self, query, isMutation: true).commentCreate
        guard result.success, let comment = result.comment else { throw LinearError.failed("Linear declined the comment.") }
        return comment.value
    }
}

nonisolated extension LinearGraphQLClient {
    private struct Connection<Node: Decodable> {
        var nodes: [Node] = []
        var cursor: String?

        private var finished = false

        func field(_ name: String, _ fields: String, first: Int = 100) -> String {
            if finished { return "" }
            let after = cursor.map { ", after: \(LinearQuery.jsonString($0))" } ?? ""
            return "\(name)(first: \(first)\(after)) { nodes { \(fields) } pageInfo { hasNextPage endCursor } }"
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
        var labels = Connection<Name>()
        var attachments = Connection<LinearBrowserLink>()
        var comments = Connection<Comment>()
        var states = Connection<LinearWorkflowState>()
        var members = Connection<LinearQuery.IssueNode.Assignee>()

        var hasMore: Bool {
            labels.cursor != nil || attachments.cursor != nil || comments.cursor != nil
                || states.cursor != nil || members.cursor != nil
                || history.cursor != nil || relations.cursor != nil || inverseRelations.cursor != nil
        }

        mutating func append(_ info: DetailResponse.Info) {
            history.append(info.history)
            relations.append(info.relations)
            inverseRelations.append(info.inverseRelations)
            labels.append(info.labels)
            attachments.append(info.attachments)
            comments.append(info.comments)
            states.append(info.team.states)
            members.append(info.team.members)
        }
    }
}
