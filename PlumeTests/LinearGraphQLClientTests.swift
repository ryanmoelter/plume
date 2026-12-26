import Foundation
import Synchronization
import Testing
@testable import Plume

/// Serves canned responses to a session built on it. Each test makes its own
/// handler key by host path, so suites running in parallel do not share state.
final class LinearStubProtocol: URLProtocol, @unchecked Sendable {
    struct Stub {
        let status: Int
        let headers: [String: String]
        let body: Data
    }

    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> Stub)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else { return }
        let stub = handler(request)
        let response = HTTPURLResponse(
            url: request.url!, statusCode: stub.status, httpVersion: nil, headerFields: stub.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: stub.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Serialized: the stub handler is process-global.
@Suite(.serialized)
struct LinearGraphQLClientTests {
    private let viewerBody = Data("""
        {"data":{"viewer":{"name":"R","displayName":"ryan"},
        "organization":{"id":"o","name":"Plume","urlKey":"plume"}}}
        """.utf8)

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LinearStubProtocol.self]
        return URLSession(configuration: configuration)
    }

    private let browserFields = """
        "id":"i","identifier":"APP-1","title":"Restore windows","url":"https://linear.app/studio/issue/APP-1",
        "updatedAt":"2026-11-12T12:00:00Z","state":{"id":"s","name":"Done","type":"completed","color":"#445566"},
        "priority":2,"cycle":{"id":"c7","number":7,"isActive":true},"estimate":3,"labelIds":["bug"],
        "project":{"id":"desktop","name":"Desktop","icon":"Cpu","color":"#abc123"},"description":"Full **markdown**"
        """

    @Test(arguments: LinearBrowserFilter.allCases)
    func issueBrowserPaginatesByFilter(_ filter: LinearBrowserFilter) async throws {
        let calls = Mutex<[String]>([])
        LinearStubProtocol.handler = { request in
            let body = request.httpBodyStreamData()
            let first = calls.withLock { calls in
                calls.append(body)
                return calls.count == 1
            }
            let row = "{\(browserFields),\"team\":{\"id\":\"app\",\"key\":\"APP\"}}"
            let nodes = first ? row : row.replacingOccurrences(of: "\"i\"", with: "\"j\"")
            return .init(status: 200, headers: [:], body: Data("""
                {"data":{"issues":{"nodes":[\(nodes)],"pageInfo":{"hasNextPage":\(first),"endCursor":"next"}}}}
                """.utf8))
        }
        let results = try await client().issues(filter: filter)
        #expect(results.map(\.id) == ["i", "j"])
        #expect(results.first?.cycle == "Cycle 7")
        #expect(results.first?.inCurrentCycle == true)
        #expect(results.first?.projectID == "desktop")
        #expect(results.first?.issue.stateType == .completed)
        let bodies = calls.withLock { $0 }
        #expect(bodies.count == 2)
        let expected = filter == .currentCycle ? "cycle: { isActive:" : "assignee: { isMe:"
        #expect(bodies.allSatisfy { $0.contains(expected) })
        #expect(bodies.last?.contains("\"cursor\":\"next\"") == true)
    }

    @Test func issueBrowserLoadsDetailsAndOlderComments() async throws {
        let calls = Mutex<[String]>([])
        LinearStubProtocol.handler = { request in
            let body = request.httpBodyStreamData()
            let first = calls.withLock { calls in
                calls.append(body)
                return calls.count == 1
            }
            let end = #""pageInfo":{"hasNextPage":false}"#
            let day = first ? "12" : "11"
            let related = browserFields.replacingOccurrences(of: #""id":"i""#, with: #""id":"j""#)
            let other = browserFields.replacingOccurrences(of: #""id":"i""#, with: #""id":"k""#)
            let team = #""team":{"id":"app","key":"APP"}"#
            let action = first ? """
                "actor":{"id":"alex","displayName":"Alex"},"fromState":{"name":"To Do"},"toState":{"name":"Done"},
                "toPriority":1,"toAssignee":{"id":"sam","name":"Sam"},"toEstimate":3,"toDueDate":"2028-02-29",
                "toProject":{"name":"Desktop"},"toCycle":{"id":"c7","number":7,"isActive":true}
                """ : """
                "fromAssignee":{"id":"alex"},"fromEstimate":0,"fromDueDate":"2028-02-29","fromProject":{"name":"Desktop"},
                "fromCycle":{"id":"c7","number":7,"isActive":true}
                """
            let relations = first ? """
                "relations":{"nodes":[{"target":{\(related),\(team)}}],\(end)},
                "inverseRelations":{"nodes":[{"target":{\(related),\(team)}},{"target":{\(other),\(team)}}],\(end)},
                """ : ""
            return .init(status: 200, headers: [:], body: Data("""
                {"data":{"issueLabels":{"nodes":[{"id":"bug","name":"Bug","color":"#ffaabb"}],\(end)},
                "issue":{\(browserFields),
                "settings":{"issueEstimationType":"tShirt","issueEstimationExtended":false,
                "inheritIssueEstimation":false,"issueEstimationAllowZero":true},
                "team":{"id":"app","key":"APP","states":{"nodes":[],\(end)},"cyclesEnabled":true,
                "cycles":{"nodes":[{"id":"c\(day)","number":\(day),"isActive":false}],
                "pageInfo":{"hasNextPage":\(first),"endCursor":"next-cycle"}},
                "projects":{"nodes":[{"id":"p\(day)","name":"Project \(day)"}],
                "pageInfo":{"hasNextPage":\(first),"endCursor":"next-project"}},
                "labels":{"nodes":[{"id":"design","name":"Bug","parent":{"name":"Design"},"color":"#ffffff"}],\(end)},
                "members":{"nodes":[{"id":"alex","name":"Alex"}],\(end)}},
                "createdAt":"2026-11-10T12:00:00Z","creator":{"id":"m","name":"Maya"},
                \(relations)
                "history":{"nodes":[{"id":"h\(day)","createdAt":"2026-11-\(day)T09:00:00Z",\(action)}],
                "pageInfo":{"hasNextPage":\(first),"endCursor":"next-history"}},
                "labels":{"nodes":[{"id":"bug","name":"Bug","color":"#ffaabb"}],\(end)},
                "attachments":{"nodes":[{"title":"Notes","url":"https://example.com"}],\(end)},
                "comments":{"nodes":[{"id":"\(day)","createdAt":"2026-11-\(day)T12:00:00Z","body":"Test"}],
                "pageInfo":{"hasNextPage":\(first),"endCursor":"older"}}}}}
                """.utf8))
        }
        let detail = try await client().detail(issueID: "i")
        #expect(detail.description == "Full **markdown**")
        #expect(detail.selectedLabels.map(\.name) == ["Bug"])
        #expect(detail.selectedLabels.first?.color == "#ffaabb")
        #expect(detail.availableLabels.count == 2)
        #expect(detail.availableLabels.first { $0.id == "design" }?.group == "Design")
        #expect(detail.estimateName == "M")
        #expect(detail.cycles.map(\.id) == ["c11", "c12"])
        #expect(detail.projects.map(\.id) == ["p11", "p12"])
        #expect(detail.projectIcon == "Cpu")
        #expect(detail.projectColor == "#abc123")
        #expect(detail.related.map(\.id) == ["j", "k"])
        #expect(detail.activity.map(\.author) == ["Maya", "Alex", "Unknown author"])
        #expect(detail.activity.map(\.action) == [
            "created this issue",
            "moved from To Do to Done · set priority to Urgent · moved to Cycle 7 · moved to Desktop · set estimate to M · set due date to 2028-02-29 · assigned this to Sam",
            "removed the cycle · removed the project · removed the estimate · removed the due date · removed the assignee"
        ])
        #expect(detail.links.map(\.title) == ["Notes"])
        #expect(detail.comments.map(\.id) == ["11", "12"])
        #expect(detail.users.map(\.name) == ["Alex"])
        let requests = calls.withLock { $0 }
        #expect(requests.count == 2)
        #expect(requests.last?.contains("older") == true)
        #expect(requests.first?.contains("target: relatedIssue") == true)
        #expect(requests.first?.contains("target: issue") == true)
        #expect(requests.last?.contains("next-history") == true)
        #expect(requests.last?.contains("next-cycle") == true)
        #expect(requests.last?.contains("next-project") == true)
        #expect(requests.first?.contains("team: { null: true }") == true)
        #expect(requests.last?.contains("issueLabels(") == false)
        #expect(requests.last?.contains("inverseRelations(") == false)
    }

    @Test func issueBrowserFollowsInheritedEstimateSettings() async throws {
        LinearStubProtocol.handler = { request in
            if request.httpBodyStreamData().contains("team(id:") {
                return .init(status: 200, headers: [:], body: Data("""
                    {"data":{"team":{"issueEstimationType":"exponential","issueEstimationExtended":true,
                    "inheritIssueEstimation":false,"issueEstimationAllowZero":false}}}
                    """.utf8))
            }
            return .init(status: 200, headers: [:], body: Data("""
                {"data":{"issue":{\(browserFields),"createdAt":"2026-11-10T12:00:00Z",
                "team":{"id":"app","key":"APP","cyclesEnabled":false},
                "settings":{"issueEstimationType":"notUsed","issueEstimationExtended":false,
                "inheritIssueEstimation":true,"issueEstimationAllowZero":true,"parent":{"id":"p"}}}}}
                """.utf8))
        }
        let detail = try await client().detail(issueID: "i")
        #expect(detail.estimates.map(\.value) == [1, 2, 4, 8, 16, 32, 64])
    }

    @Test func browserEditsOnlyTheSelectedProperty() async throws {
        let calls = Mutex<[String]>([])
        LinearStubProtocol.handler = { request in
            let data = Data(request.httpBodyStreamData().utf8)
            let body = try? JSONDecoder().decode([String: String].self, from: data)
            calls.withLock { $0.append(body?["query"] ?? "") }
            return .init(status: 200, headers: [:], body: Data("""
                {"data":{"issueUpdate":{"success":true,"issue":{\(browserFields),"team":{"id":"app","key":"APP"}}}}}
                """.utf8))
        }
        let inputs: [(LinearBrowserChange, String)] = [
            (.estimate(0), "estimate: 0"), (.estimate(13), "estimate: 13"), (.estimate(nil), "estimate: null"),
            (.cycle("c7"), #"cycleId: "c7""#), (.cycle(nil), "cycleId: null"),
            (.project("p"), #"projectId: "p""#), (.project(nil), "projectId: null"),
            (.addLabel("bug"), #"addedLabelIds: ["bug"]"#), (.removeLabel("bug"), #"removedLabelIds: ["bug"]"#),
            (.dueDate("2028-02-29"), #"dueDate: "2028-02-29""#), (.dueDate(nil), "dueDate: null")
        ]
        let client = client()
        for (change, expected) in inputs {
            let row = try await client.update(issueID: "i", change: change)
            let query = calls.withLock { $0.last }
            #expect(query?.contains("input: { \(expected) }") == true)
            #expect(row.inCurrentCycle)
            #expect(row.labelIDs == ["bug"])
            #expect(row.projectOption?.icon == "Cpu")
        }
        await #expect(throws: LinearError.self) { try await client.update(issueID: "i", change: .estimate(0.5)) }
        #expect(calls.withLock { $0.count } == inputs.count)
    }

    @Test func issueBrowserUsesTheServerResponseAfterEdits() async throws {
        let calls = Mutex<[String]>([])
        LinearStubProtocol.handler = { request in
            let body = request.httpBodyStreamData()
            calls.withLock { $0.append(body) }
            let result = body.contains("commentCreate") ? """
                {"data":{"commentCreate":{"success":true,"comment":{
                "id":"c","createdAt":"2026-11-13T12:00:00Z","body":"Accepted","user":{"id":"a","name":"Alex"}}}}}
                """ : """
                {"data":{"issueUpdate":{"success":true,"issue":{\(browserFields),"team":{"id":"app","key":"APP"}}}}}
                """
            return .init(status: 200, headers: [:], body: Data(result.utf8))
        }
        let model = try await client().update(issueID: "i", change: .assignee(nil))
        #expect(model.assigneeID == nil)
        #expect(model.priority == 2)
        let text = "A \"quote\"\nthen a newline."
        let comment = try await client().comment(issueID: "i", id: "draft-1", body: text)
        #expect(comment.body == "Accepted")
        #expect(comment.author == "Alex")
        let bodies = calls.withLock { $0 }
        #expect(bodies.first?.contains("assigneeId: null") == true)
        let last = try #require(bodies.last)
        let request = try JSONDecoder().decode([String: String].self, from: Data(last.utf8))
        #expect(request["query"]?.contains(LinearQuery.jsonString(text)) == true)
        #expect(request["query"]?.contains(#"id: "draft-1""#) == true)
    }

    @Test(arguments: [true, false])
    func aRefusedCommentSucceedsOnlyIfItsIDExists(exists: Bool) async throws {
        LinearStubProtocol.handler = { request in
            let isCreate = request.httpBodyStreamData().contains("commentCreate")
            let found = #"{"data":{"comment":{"id":"draft-1","createdAt":"2026-11-13T12:00:00Z","body":"Landed"}}}"#
            let body = isCreate ? #"{"errors":[{"message":"Refused"}]}"#
                : exists ? found : #"{"errors":[{"message":"Entity not found: Comment"}]}"#
            return .init(status: isCreate || !exists ? 400 : 200, headers: [:], body: Data(body.utf8))
        }
        if exists {
            let comment = try await client().comment(issueID: "i", id: "draft-1", body: "Landed")
            #expect(comment.id == "draft-1")
        } else {
            await #expect(throws: LinearError.failed("Refused")) {
                try await client().comment(issueID: "i", id: "draft-1", body: "Landed")
            }
        }
    }

    @MainActor
    @Test func pendingCommentCannotUseAReplacementKey() async throws {
        let authorization = Mutex<String?>(nil)
        LinearStubProtocol.handler = { request in
            let key = request.value(forHTTPHeaderField: "Authorization")
            if request.httpBodyStreamData().contains("commentCreate") {
                authorization.withLock { $0 = key }
                return .init(status: 200, headers: [:], body: Data("""
                    {"data":{"commentCreate":{"success":true,"comment":{
                    "id":"c","createdAt":"2026-11-13T12:00:00Z","body":"Draft"}}}}
                    """.utf8))
            }
            let empty = #"{"nodes":[],"pageInfo":{"hasNextPage":false}}"#
            return .init(status: 200, headers: [:], body: Data("""
                {"data":{"viewer":{"id":"\(key ?? "")","name":"\(key ?? "")"},
                "organization":{"id":"o","name":"Studio","urlKey":"studio"},
                "teams":\(empty),"workflowStates":\(empty)}}
                """.utf8))
        }
        let session = makeSession()
        let accounts = LinearAccounts(
            defaults: LinearTestFixtures.scratchDefaults(), secrets: InMemorySecretStore()
        ) { key, limit in
            LinearGraphQLClient(apiKey: key, session: session, onRateLimit: limit)
        }
        try await accounts.add(apiKey: "original")
        let store = LinearStore(accounts: accounts, cacheDirectory: nil)
        store.browserFixture = nil

        await #expect(throws: CancellationError.self) {
            try await store.browserRequest(orgID: "o") { client in
                try await accounts.add(apiKey: "replacement")
                return try await client.comment(issueID: "i", body: "Draft")
            }
        }
        await store.settle()
        #expect(authorization.withLock { $0 } == "original")
    }

    @Test func writePermissionFailureDoesNotRejectTheKey() async {
        LinearStubProtocol.handler = { _ in .init(status: 403, headers: [:], body: Data()) }
        await #expect(throws: LinearError.failed("Linear denied this change. Check the API key’s write permissions and team access.")) {
            try await client().update(issueID: "i", change: .priority(1))
        }
    }

    private func client(
        key: String? = "lin_api_key",
        onRateLimit: @escaping @Sendable (LinearRateLimit) -> Void = { _ in }
    ) -> LinearGraphQLClient {
        LinearGraphQLClient(apiKey: { key }, session: makeSession(), onRateLimit: onRateLimit)
    }

    @Test func sendsKeyWithoutBearerAndJSONBody() async throws {
        let captured = Mutex<URLRequest?>(nil)
        LinearStubProtocol.handler = { request in
            captured.withLock { $0 = request }
            return .init(status: 200, headers: [:], body: viewerBody)
        }
        let account = try await client().fetchViewer()
        #expect(account.orgID == "o")
        let request = try #require(captured.withLock { $0 })
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://api.linear.app/graphql")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "lin_api_key")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.timeoutInterval == 20)
    }

    @Test func missingKeyIsUnauthorizedWithoutARequest() async {
        let called = Mutex(false)
        LinearStubProtocol.handler = { _ in
            called.withLock { $0 = true }
            return .init(status: 200, headers: [:], body: viewerBody)
        }
        await #expect(throws: LinearError.unauthorized) { try await client(key: nil).fetchViewer() }
        await #expect(throws: LinearError.unauthorized) { try await client(key: "").fetchViewer() }
        #expect(called.withLock { $0 } == false)
    }

    @Test(arguments: [401, 403])
    func authStatusesAreUnauthorized(_ status: Int) async {
        LinearStubProtocol.handler = { _ in .init(status: status, headers: [:], body: Data()) }
        await #expect(throws: LinearError.unauthorized) { try await client().fetchViewer() }
    }

    @Test func status429UsesResetHeader() async {
        LinearStubProtocol.handler = { _ in
            .init(status: 429, headers: ["X-RateLimit-Requests-Reset": "1700000000000"], body: Data())
        }
        await #expect(throws: LinearError.rateLimited(until: Date(timeIntervalSince1970: 1_700_000_000))) {
            try await client().fetchViewer()
        }
    }

    @Test func status429WithoutHeaderFallsBackToAMinute() async throws {
        LinearStubProtocol.handler = { _ in .init(status: 429, headers: [:], body: Data()) }
        let before = Date()
        do {
            _ = try await client().fetchViewer()
            Issue.record("expected a throw")
        } catch LinearError.rateLimited(let until) {
            let delta = until.timeIntervalSince(before)
            #expect(delta > 55 && delta < 65)
        }
    }

    @Test func otherStatusesFail() async {
        LinearStubProtocol.handler = { _ in .init(status: 500, headers: [:], body: Data()) }
        await #expect(throws: LinearError.failed("Linear returned HTTP 500.")) {
            try await client().fetchViewer()
        }
    }

    @Test func surfacesRateLimitHeaders() async throws {
        LinearStubProtocol.handler = { _ in
            .init(status: 200, headers: [
                "X-RateLimit-Requests-Limit": "1500",
                "X-RateLimit-Requests-Remaining": "1499",
                "X-RateLimit-Requests-Reset": "1700000000000",
            ], body: viewerBody)
        }
        let seen = Mutex<[LinearRateLimit]>([])
        _ = try await client(onRateLimit: { limit in seen.withLock { $0.append(limit) } }).fetchViewer()
        #expect(seen.withLock { $0 } == [
            LinearRateLimit(limit: 1500, remaining: 1499, resetAt: Date(timeIntervalSince1970: 1_700_000_000))
        ])
    }

    @Test func incompleteRateLimitHeadersAreIgnored() async throws {
        LinearStubProtocol.handler = { _ in
            .init(status: 200, headers: ["X-RateLimit-Requests-Limit": "1500"], body: viewerBody)
        }
        let seen = Mutex(0)
        _ = try await client(onRateLimit: { _ in seen.withLock { $0 += 1 } }).fetchViewer()
        #expect(seen.withLock { $0 } == 0)
    }

    @Test func fetchIssuesChunksRequestsAndDedupes() async throws {
        let requests = Mutex(0)
        LinearStubProtocol.handler = { request in
            requests.withLock { $0 += 1 }
            let body = request.httpBodyStreamData()
            let count = body.components(separatedBy: " issue(id:").count - 1
            let fields = (0..<count).map { "\"i\($0)\":null" }.joined(separator: ",")
            return .init(status: 200, headers: [:], body: Data("{\"data\":{\(fields)}}".utf8))
        }
        let ids = (0..<60).map { "P-\($0)" } + ["p-0"]
        let result = try await client().fetchIssues(ids)
        #expect(requests.withLock { $0 } == 2)
        #expect(result.count == 60)
        #expect(result.values.allSatisfy { $0 == .notFound })
    }

    private func teamsBody(ids: [String], next: String?) -> Data {
        let nodes = ids.map { "{\"id\":\"\($0)\",\"key\":\"\($0)\",\"name\":\"\($0)\"}" }.joined(separator: ",")
        let page = next.map { "\"hasNextPage\":true,\"endCursor\":\"\($0)\"" } ?? "\"hasNextPage\":false,\"endCursor\":null"
        return Data("{\"data\":{\"organization\":{\"id\":\"org\"},\"teams\":{\"nodes\":[\(nodes)],\"pageInfo\":{\(page)}}}}".utf8)
    }

    private func statesBody(_ states: [(id: String, team: String)], next: String?) -> Data {
        let nodes = states.map {
            "{\"id\":\"\($0.id)\",\"name\":\"\($0.id)\",\"type\":\"started\",\"color\":\"#000000\",\"team\":{\"id\":\"\($0.team)\"}}"
        }.joined(separator: ",")
        let page = next.map { "\"hasNextPage\":true,\"endCursor\":\"\($0)\"" } ?? "\"hasNextPage\":false,\"endCursor\":null"
        return Data("{\"data\":{\"workflowStates\":{\"nodes\":[\(nodes)],\"pageInfo\":{\(page)}}}}".utf8)
    }

    @Test func fetchCatalogFollowsPagesAndGroupsStates() async throws {
        let bodies = Mutex<[String]>([])
        LinearStubProtocol.handler = { request in
            let body = request.httpBodyStreamData()
            bodies.withLock { $0.append(body) }
            let hasCursor = body.contains("\"cursor\":\"c1\"")
            if body.contains("workflowStates") {
                return hasCursor
                    ? .init(status: 200, headers: [:], body: self.statesBody([("s3", "T2")], next: nil))
                    : .init(status: 200, headers: [:], body: self.statesBody([("s1", "T1"), ("s2", "T2")], next: "c1"))
            }
            return hasCursor
                ? .init(status: 200, headers: [:], body: self.teamsBody(ids: ["T2"], next: nil))
                : .init(status: 200, headers: [:], body: self.teamsBody(ids: ["T1"], next: "c1"))
        }
        let catalog = try await client().fetchCatalog()
        #expect(bodies.withLock { $0.count } == 4)
        #expect(catalog.orgID == "org")
        #expect(catalog.team(key: "T1")?.states.map(\.id) == ["s1"])
        #expect(catalog.team(key: "T2")?.states.map(\.id) == ["s2", "s3"])
    }

    @Test func fetchCatalogStopsAtThePageCap() async throws {
        let requests = Mutex(0)
        LinearStubProtocol.handler = { request in
            requests.withLock { $0 += 1 }
            if request.httpBodyStreamData().contains("workflowStates") {
                return .init(status: 200, headers: [:], body: self.statesBody([], next: "again"))
            }
            return .init(status: 200, headers: [:], body: self.teamsBody(ids: [], next: "again"))
        }
        _ = try await client().fetchCatalog()
        #expect(requests.withLock { $0 } == 2 * LinearQuery.maxCatalogPages)
    }

    @Test func fetchCatalogFailsWhenAnyPageFails() async {
        LinearStubProtocol.handler = { request in
            if request.httpBodyStreamData().contains("workflowStates") {
                return .init(status: 500, headers: [:], body: Data())
            }
            return .init(status: 200, headers: [:], body: self.teamsBody(ids: ["T1"], next: nil))
        }
        await #expect(throws: LinearError.self) { try await client().fetchCatalog() }
    }

    @Test func http400RateLimitedBodyIsRateLimited() async {
        LinearStubProtocol.handler = { _ in
            .init(
                status: 400,
                headers: ["X-RateLimit-Requests-Reset": "1700000000000"],
                body: Data(#"{"errors":[{"message":"Rate limit exceeded","extensions":{"code":"RATELIMITED"}}]}"#.utf8)
            )
        }
        await #expect(throws: LinearError.rateLimited(until: Date(timeIntervalSince1970: 1_700_000_000))) {
            try await client().fetchViewer()
        }
    }

    @Test func http400AuthenticationBodyIsUnauthorized() async {
        LinearStubProtocol.handler = { _ in
            .init(status: 400, headers: [:], body: Data(
                #"{"errors":[{"message":"Authentication required","extensions":{"code":"AUTHENTICATION_ERROR"}}]}"#.utf8))
        }
        await #expect(throws: LinearError.unauthorized) { try await client().fetchViewer() }
    }

    @Test func http400UsesTheBodysErrorMessage() async {
        LinearStubProtocol.handler = { _ in
            .init(status: 400, headers: [:], body: Data(#"{"errors":[{"message":"Query too complex"}]}"#.utf8))
        }
        await #expect(throws: LinearError.failed("Query too complex")) { try await client().fetchViewer() }
    }

    @Test func http401WithAnUncodedBodyIsStillUnauthorized() async {
        LinearStubProtocol.handler = { _ in
            .init(status: 401, headers: [:], body: Data(#"{"errors":[{"message":"Bad key"}]}"#.utf8))
        }
        await #expect(throws: LinearError.unauthorized) { try await client().fetchViewer() }
    }

    @Test func http400WithOnlyNotFoundAliasesStillAnswers() async throws {
        LinearStubProtocol.handler = { _ in
            .init(status: 400, headers: [:], body: Data("""
                {"data":{"i0":null},
                 "errors":[{"message":"Entity not found: Issue","path":["i0"],"extensions":{"code":"INVALID_INPUT"}}]}
                """.utf8))
        }
        let result = try await client().fetchIssues(["P-1"])
        #expect(result == ["P-1": .notFound])
    }
}

private extension URLRequest {
    func httpBodyStreamData() -> String {
        guard let stream = httpBodyStream else { return String(data: httpBody ?? Data(), encoding: .utf8) ?? "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
