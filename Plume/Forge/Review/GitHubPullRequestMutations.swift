import Foundation

/// The writes and lookups a review tab makes, as GraphQL requests. Builders
/// are pure; `GitHubGraphQL.send` runs them.
nonisolated enum GitHubPullRequestMutations {
    // MARK: Reviews and threads

    static func submitReview(pullRequestID: String, headOid: String?, _ submission: PullRequestReviewSubmission) -> GitHubGraphQLRequest {
        let event = switch submission.event {
        case .approve: "APPROVE"
        case .requestChanges: "REQUEST_CHANGES"
        case .comment: "COMMENT"
        }
        var input: [String: JSONValue] = [
            "pullRequestId": .string(pullRequestID),
            "event": .string(event),
            "body": .string(submission.body),
            "threads": .array(submission.comments.map(draftThread)),
        ]
        // Anchors the threads to the commit the reviewer saw, so a push in
        // between cannot shift their lines.
        if let headOid, !headOid.isEmpty { input["commitOID"] = .string(headOid) }
        return mutation(
            "addPullRequestReview(input: $input) { pullRequestReview { id state } }",
            input: input,
            type: "AddPullRequestReviewInput"
        )
    }

    static func draftThread(_ draft: PullRequestReviewSubmission.DraftThread) -> JSONValue {
        let side = JSONValue.string(draft.side == .old ? "LEFT" : "RIGHT")
        var thread: [String: JSONValue] = [
            "path": .string(draft.path),
            "line": JSONValue(draft.line),
            "side": side,
            "body": .string(draft.body),
        ]
        if let startLine = draft.startLine, startLine != draft.line {
            thread["startLine"] = JSONValue(min(startLine, draft.line))
            thread["line"] = JSONValue(max(startLine, draft.line))
            thread["startSide"] = side
        }
        return .object(thread)
    }

    static func reply(threadID: String, body: String) -> GitHubGraphQLRequest {
        mutation(
            "addPullRequestReviewThreadReply(input: $input) { comment { id } }",
            input: ["pullRequestReviewThreadId": .string(threadID), "body": .string(body)],
            type: "AddPullRequestReviewThreadReplyInput"
        )
    }

    static func setResolved(_ resolved: Bool, threadID: String) -> GitHubGraphQLRequest {
        resolved
            ? mutation("resolveReviewThread(input: $input) { thread { id isResolved } }",
                       input: ["threadId": .string(threadID)], type: "ResolveReviewThreadInput")
            : mutation("unresolveReviewThread(input: $input) { thread { id isResolved } }",
                       input: ["threadId": .string(threadID)], type: "UnresolveReviewThreadInput")
    }

    static func addComment(subjectID: String, body: String) -> GitHubGraphQLRequest {
        mutation(
            "addComment(input: $input) { commentEdge { node { id } } }",
            input: ["subjectId": .string(subjectID), "body": .string(body)],
            type: "AddCommentInput"
        )
    }

    // MARK: Labels, reviewers and assignees

    /// What turns `current` into `desired`, in `desired`'s order.
    static func diff(current: [String], desired: [String]) -> (added: [String], removed: [String]) {
        let currentSet = Set(current)
        let desiredSet = Set(desired)
        var seen: Set<String> = []
        let added = desired.filter { !currentSet.contains($0) && seen.insert($0).inserted }
        return (added, current.filter { !desiredSet.contains($0) })
    }

    static func addLabels(labelableID: String, labelIDs: [String]) -> GitHubGraphQLRequest {
        mutation(
            "addLabelsToLabelable(input: $input) { clientMutationId }",
            input: ["labelableId": .string(labelableID), "labelIds": JSONValue(labelIDs)],
            type: "AddLabelsToLabelableInput"
        )
    }

    static func removeLabels(labelableID: String, labelIDs: [String]) -> GitHubGraphQLRequest {
        mutation(
            "removeLabelsFromLabelable(input: $input) { clientMutationId }",
            input: ["labelableId": .string(labelableID), "labelIds": JSONValue(labelIDs)],
            type: "RemoveLabelsFromLabelableInput"
        )
    }

    /// Replaces every pending review request with these.
    static func requestReviews(pullRequestID: String, userIDs: [String], teamIDs: [String]) -> GitHubGraphQLRequest {
        mutation(
            "requestReviews(input: $input) { clientMutationId }",
            input: [
                "pullRequestId": .string(pullRequestID),
                "userIds": JSONValue(userIDs),
                "teamIds": JSONValue(teamIDs),
                "union": .bool(false),
            ],
            type: "RequestReviewsInput"
        )
    }

    static func addAssignees(assignableID: String, userIDs: [String]) -> GitHubGraphQLRequest {
        mutation(
            "addAssigneesToAssignable(input: $input) { clientMutationId }",
            input: ["assignableId": .string(assignableID), "assigneeIds": JSONValue(userIDs)],
            type: "AddAssigneesToAssignableInput"
        )
    }

    static func removeAssignees(assignableID: String, userIDs: [String]) -> GitHubGraphQLRequest {
        mutation(
            "removeAssigneesFromAssignable(input: $input) { clientMutationId }",
            input: ["assignableId": .string(assignableID), "assigneeIds": JSONValue(userIDs)],
            type: "RemoveAssigneesFromAssignableInput"
        )
    }

    // MARK: State

    static func merge(pullRequestID: String, method: MergeMethod, expectedHeadOid: String) -> GitHubGraphQLRequest {
        mutation(
            "mergePullRequest(input: $input) { pullRequest { id state } }",
            input: [
                "pullRequestId": .string(pullRequestID),
                "mergeMethod": .string(method.rawValue.uppercased()),
                "expectedHeadOid": .string(expectedHeadOid),
            ],
            type: "MergePullRequestInput"
        )
    }

    static func close(pullRequestID: String) -> GitHubGraphQLRequest {
        mutation("closePullRequest(input: $input) { pullRequest { id state } }",
                 input: ["pullRequestId": .string(pullRequestID)], type: "ClosePullRequestInput")
    }

    static func reopen(pullRequestID: String) -> GitHubGraphQLRequest {
        mutation("reopenPullRequest(input: $input) { pullRequest { id state } }",
                 input: ["pullRequestId": .string(pullRequestID)], type: "ReopenPullRequestInput")
    }

    private static func mutation(_ selection: String, input: [String: JSONValue], type: String) -> GitHubGraphQLRequest {
        GitHubGraphQLRequest(
            query: "mutation($input: \(type)!) { \(selection) }",
            variables: ["input": .object(input)]
        )
    }
}

// MARK: - Lookups

nonisolated extension GitHubPullRequestMutations {
    /// One aliased `user` field per login, since no field takes a list.
    static func userIDs(logins: [String]) -> GitHubGraphQLRequest {
        let parameters = logins.indices.map { "$l\($0): String!" }.joined(separator: ", ")
        let fields = logins.indices.map { "u\($0): user(login: $l\($0)) { id login }" }.joined(separator: " ")
        var variables: [String: JSONValue] = [:]
        for (index, login) in logins.enumerated() { variables["l\(index)"] = .string(login) }
        return GitHubGraphQLRequest(query: "query(\(parameters)) { \(fields) }", variables: variables)
    }

    /// Node ids by login, lowercased, since GitHub matches logins without case.
    static func decodeUserIDs(_ data: Data) throws -> [String: String] {
        struct User: Decodable { let id: String; let login: String }
        struct Response: Decodable { let data: [String: User?]? }
        let response = try JSONDecoder().decode(Response.self, from: data)
        var ids: [String: String] = [:]
        for case let user? in (response.data ?? [:]).values { ids[user.login.lowercased()] = user.id }
        return ids
    }

    static func repositoryLabels(owner: String, name: String, after cursor: String?) -> GitHubGraphQLRequest {
        GitHubGraphQLRequest(
            query: "query($owner: String!, $name: String!, $after: String) { repository(owner: $owner, name: $name) { "
                + "labels(first: 100, after: $after, orderBy: {field: NAME, direction: ASC}) "
                + "{ pageInfo { hasNextPage endCursor } nodes { id name color description } } } }",
            variables: ["owner": .string(owner), "name": .string(name), "after": JSONValue(cursor)]
        )
    }

    struct LabelsResponse: Decodable, Sendable {
        struct Repository: Decodable, Sendable {
            let labels: GitHubPullRequestDetailQuery.Page<GitHubPullRequestDetailQuery.LabelNode>?
        }
        struct Payload: Decodable, Sendable { let repository: Repository? }
        let data: Payload?
    }

    static func assignableUsers(owner: String, name: String, query: String) -> GitHubGraphQLRequest {
        GitHubGraphQLRequest(
            query: "query($owner: String!, $name: String!, $query: String) { repository(owner: $owner, name: $name) { "
                + "assignableUsers(query: $query, first: 20) { nodes { __typename login name avatarUrl } } } }",
            variables: ["owner": .string(owner), "name": .string(name), "query": .string(query)]
        )
    }

    struct AssignableUsersResponse: Decodable, Sendable {
        struct Repository: Decodable, Sendable {
            let assignableUsers: GitHubPullRequestDetailQuery.Page<GitHubPullRequestDetailQuery.ActorNode>?
        }
        struct Payload: Decodable, Sendable { let repository: Repository? }
        let data: Payload?
    }
}
