#if DEBUG
import Foundation

/// Stands in for GitHub behind `ReviewQueueStore`'s runner, so Home's
/// Reviews section renders with no account and no network.
///
/// `PLUME_REVIEW_QUEUE_FIXTURE` picks it: `sample` for the built-in queue,
/// `empty` for one with nothing in it, `failure` for a request that always
/// fails, or a path to a JSON file holding a `gh api graphql` response in
/// the shape `ReviewQueueQuery.request` asks for.
nonisolated enum ReviewQueueFixture: Equatable, Sendable {
    case sample
    case empty
    case failure
    case file(String)

    static let environmentKey = "PLUME_REVIEW_QUEUE_FIXTURE"
    static let repository = ReviewQueueStore.Repository(root: nil, nameWithOwner: "plume-fixtures/app")

    init?(_ value: String) {
        switch value {
        case "": return nil
        case "sample": self = .sample
        case "empty": self = .empty
        case "failure": self = .failure
        default: self = .file((value as NSString).expandingTildeInPath)
        }
    }

    static func fromEnvironment() -> ReviewQueueFixture? {
        ProcessInfo.processInfo.environment[environmentKey].flatMap(ReviewQueueFixture.init)
    }

    func response() throws -> Data {
        switch self {
        case .sample: Data(Self.sampleResponse.utf8)
        case .empty: Data(#"{"data":{"requested0":{"nodes":[]},"authored0":{"nodes":[]},"team0":{"nodes":[]}}}"#.utf8)
        case .failure: throw ForgeError(message: "HTTP 502: Bad Gateway (fixture)")
        case .file(let path): try Data(contentsOf: URL(fileURLWithPath: path))
        }
    }

    @MainActor
    func store() -> ReviewQueueStore {
        let fixture = self
        return ReviewQueueStore(
            run: { _ in try fixture.response() },
            resolve: { _, _ in [Self.repository] }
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
        checks: String? = "SUCCESS"
    ) -> String {
        let rollup = checks.map {
            #"{"nodes":[{"commit":{"statusCheckRollup":{"contexts":{"nodes":[{"__typename":"CheckRun","name":"build","conclusion":"\#($0)","status":"COMPLETED","startedAt":"2026-11-30T10:00:00Z","detailsUrl":null}]}}}}]}"#
        } ?? #"{"nodes":[]}"#
        let decisionJSON = decision.map { "\"\($0)\"" } ?? "null"
        return """
            {"number":\(number),"title":"\(title)","url":"https://github.com/plume-fixtures/app/pull/\(number)",\
            "state":"OPEN","isDraft":\(isDraft),"updatedAt":"2026-11-30T1\(number % 10):00:00Z",\
            "reviewDecision":\(decisionJSON),"reviewRequests":{"totalCount":1},"latestReviews":{"totalCount":0},\
            "commits":\(rollup),"repository":{"nameWithOwner":"plume-fixtures/app"},\
            "author":{"login":"\(author)"},"headRefName":"\(head)","baseRefName":"\(base)"}
            """
    }

    /// Two direct requests, one a stack of three; two of the viewer's own;
    /// one requested of a team, beside a direct request the team search
    /// also returns.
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
            node(131, "Bump the Ghostty pin", author: "carol", head: "carol/ghostty", decision: "CHANGES_REQUESTED"),
            requested[0],
        ]
        func search(_ nodes: [String]) -> String { #"{"nodes":["# + nodes.joined(separator: ",") + "]}" }
        return #"{"data":{"requested0":\#(search(requested)),"authored0":\#(search(authored)),"team0":\#(search(team))}}"#
    }()
}
#endif
