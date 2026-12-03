#if DEBUG
import Foundation

/// Stands in for GitHub behind `ReviewQueueStore`'s runner, so the review
/// queue renders with no account and no network.
///
/// `PLUME_REVIEW_QUEUE_FIXTURE` picks it: `sample` for the built-in queue,
/// `empty` for one with nothing in it, `reviewed-only` for one holding only
/// what the viewer already reviewed, `failure` for a request that always
/// fails, or a path to a JSON file holding a `gh api graphql` response in
/// the shape `ReviewQueueQuery.request` asks for.
///
/// A fixture row opens into the fake GitHub backend (`FakeGitHub`), so its
/// review tab has data too: each sample pull request names the scenario it
/// shows, and `PLUME_PR_FIXTURE`, when set, overrides that for every one.
nonisolated enum ReviewQueueFixture: Equatable, Sendable {
    case sample
    case empty
    case reviewedOnly
    case failure
    case file(String)

    static let environmentKey = "PLUME_REVIEW_QUEUE_FIXTURE"
    static let repository = ReviewQueueStore.Repository(root: nil, nameWithOwner: "plume-fixtures/app")

    init?(_ value: String) {
        switch value {
        case "": return nil
        case "sample": self = .sample
        case "empty": self = .empty
        case "reviewed-only": self = .reviewedOnly
        case "failure": self = .failure
        default: self = .file((value as NSString).expandingTildeInPath)
        }
    }

    static func fromEnvironment() -> ReviewQueueFixture? {
        ProcessInfo.processInfo.environment[environmentKey].flatMap(ReviewQueueFixture.init)
    }

    static var isActive: Bool { fromEnvironment() != nil }

    /// The fake GitHub scenario a fixture pull request opens into, or nil
    /// for any other pull request or with no fixture selected.
    static func scenarioName(for reference: PullRequestReference, environment: [String: String]) -> String? {
        guard environment[environmentKey].flatMap(ReviewQueueFixture.init) != nil,
              "\(reference.owner)/\(reference.repo)" == repository.nameWithOwner
        else { return nil }
        return scenarios[reference.number] ?? FakeGitHubScenario.defaultName
    }

    private static let scenarios = [
        101: "theirs", 111: "read-only", 112: "checks-failing", 113: "minimal",
        121: "rich", 122: "draft", 131: "conflicts", 141: "reviewed",
    ]

    func response() throws -> Data {
        switch self {
        case .sample: Data(Self.sampleResponse.utf8)
        case .empty: Data(#"{"data":{"requested0":{"nodes":[]},"authored0":{"nodes":[]},"team0":{"nodes":[]},"reviewed0":{"nodes":[]}}}"#.utf8)
        case .reviewedOnly: Data(Self.reviewedOnlyResponse.utf8)
        case .failure: throw ForgeError(message: "HTTP 502: Bad Gateway (fixture)")
        case .file(let path): try Data(contentsOf: URL(fileURLWithPath: path))
        }
    }

    @MainActor
    func store(isEnabled: @escaping @MainActor () -> Bool = { true }) -> ReviewQueueStore {
        let fixture = self
        return ReviewQueueStore(
            run: { _ in try fixture.response() },
            resolve: { _, _ in [Self.repository] },
            isEnabled: isEnabled
        )
    }

    private static func node(
        _ number: Int,
        _ title: String,
        author: String,
        head: String,
        base: String = "main",
        isDraft: Bool = false,
        decision: String? = nil,
        checks: String? = "SUCCESS",
        requests: Int = 1,
        reviews: Int = 0
    ) -> String {
        let rollup = checks.map {
            #"{"nodes":[{"commit":{"statusCheckRollup":{"state":"\#($0)"}}}]}"#
        } ?? #"{"nodes":[]}"#
        let decisionJSON = decision.map { "\"\($0)\"" } ?? "null"
        return """
            {"number":\(number),"title":"\(title)","url":"https://github.com/plume-fixtures/app/pull/\(number)",\
            "state":"OPEN","isDraft":\(isDraft),"updatedAt":"2026-11-30T1\(number % 10):00:00Z",\
            "reviewDecision":\(decisionJSON),"reviewRequests":{"totalCount":\(requests)},"latestReviews":{"totalCount":\(reviews)},\
            "commits":\(rollup),"isCrossRepository":false,\
            "repository":{"nameWithOwner":"plume-fixtures/app","defaultBranchRef":{"name":"main"}},\
            "author":{"login":"\(author)"},"headRefName":"\(head)","baseRefName":"\(base)"}
            """
    }

    /// Two direct requests, one a stack of three; two of the viewer's own;
    /// one requested of a team, beside a direct request the team search
    /// also returns; one the viewer reviewed. Each opens into the scenario
    /// `scenarios` names. #131's title truncates at any row width, ahead of
    /// its two trailing glyphs.
    static let sampleResponse: String = {
        let requested = [
            node(101, "Add the review queue to Home", author: "alice", head: "alice/review-queue"),
            node(111, "Stack: extract the sync engine", author: "bob", head: "bob/sync-1"),
            node(112, "Stack: move callers to the engine", author: "bob", head: "bob/sync-2", base: "bob/sync-1", checks: "FAILURE"),
            node(113, "Stack: delete the old sync path", author: "bob", head: "bob/sync-3", base: "bob/sync-2", checks: nil),
        ]
        let authored = [
            node(121, "Fix the stale title after a fork", author: "me", head: "me/stale-title", decision: "APPROVED"),
            node(122, "Draft: tidy settings panes", author: "me", head: "me/settings", isDraft: true),
        ]
        let team = [
            node(
                131,
                "Bump the Ghostty pin to 1.5.2, regenerate the config loader's theme fixtures, and move every surface option onto the new wrapper API",
                author: "carol", head: "carol/ghostty", isDraft: true, decision: "CHANGES_REQUESTED", checks: "FAILURE"
            ),
            requested[0],
        ]
        return response(requested: requested, authored: authored, team: team, reviewed: [reviewedNode])
    }()

    static let reviewedOnlyResponse = response(requested: [], authored: [], team: [], reviewed: [reviewedNode])

    private static let reviewedNode = node(
        141, "Cache avatar fetches per session",
        author: "dave", head: "dave/avatar-cache", decision: "APPROVED", requests: 0, reviews: 1
    )

    private static func response(requested: [String], authored: [String], team: [String], reviewed: [String]) -> String {
        func search(_ nodes: [String]) -> String { #"{"nodes":["# + nodes.joined(separator: ",") + "]}" }
        return #"{"data":{"requested0":\#(search(requested)),"authored0":\#(search(authored)),"team0":\#(search(team)),"reviewed0":\#(search(reviewed))}}"#
    }
}
#endif
