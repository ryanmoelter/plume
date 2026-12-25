#if DEBUG
import Foundation

/// The account `agy usage --json` reports on, as the ACP fake spends it: each
/// prompt the fake answers draws down both windows and the credits.
nonisolated struct FakeAntigravityUsageServer: Equatable, Sendable {
    struct Bucket: Equatable, Sendable {
        let id: String
        let name: String
        let window: String
        let minutes: Int
        let costPerTurn: Double
        var remainingFraction: Double = 1
        var windowStart: Date?
    }

    static let creditsPerTurn: Int64 = 25

    var buckets: [Bucket] = [
        Bucket(id: "gemini-5h", name: "Gemini", window: "5h", minutes: 300, costPerTurn: 0.1),
        Bucket(id: "gemini-7d", name: "Gemini", window: "7d", minutes: 10_080, costPerTurn: 0.02),
    ]
    var remainingCredits: Int64 = 1_000
    let planName = "Fake Pro"
    var upgradeURI: String?

    /// An account that reports credits but no quota windows.
    static let creditsOnly = FakeAntigravityUsageServer(buckets: [], upgradeURI: "https://example.com/upgrade")

    /// A window starts on its first turn and refills once it has run its length.
    mutating func recordTurn(at now: Date) {
        for index in buckets.indices {
            refillIfElapsed(index, at: now)
            if buckets[index].windowStart == nil { buckets[index].windowStart = now }
            buckets[index].remainingFraction = max(0, buckets[index].remainingFraction - buckets[index].costPerTurn)
        }
        remainingCredits = max(0, remainingCredits - Self.creditsPerTurn)
    }

    mutating func usageJSON(at now: Date) -> Data {
        for index in buckets.indices { refillIfElapsed(index, at: now) }
        let formatter = ISO8601DateFormatter()
        let rawBuckets: [JSONValue] = buckets.map { bucket in
            var object: [String: JSONValue] = [
                "id": .string(bucket.id),
                "name": .string(bucket.name),
                "window": .string(bucket.window),
                "remaining_fraction": .number(bucket.remainingFraction),
            ]
            if let start = bucket.windowStart {
                object["reset_time"] = .string(formatter.string(from: start.addingTimeInterval(TimeInterval(bucket.minutes * 60))))
            }
            return .object(object)
        }
        var credits: [String: JSONValue] = [
            "remaining_credits": .number(Double(remainingCredits)),
            "plan_name": .string(planName),
        ]
        if let upgradeURI { credits["upgrade_uri"] = .string(upgradeURI) }
        let groups: [JSONValue] = rawBuckets.isEmpty
            ? []
            : [.object(["name": .string("Gemini"), "buckets": .array(rawBuckets)])]
        let payload: JSONValue = .object([
            "conversation_id": .string(""),
            "status": .string("SUCCESS"),
            "response": .string(""),
            "duration_seconds": .number(0),
            "num_turns": .number(0),
            "usage": .object([
                "input_tokens": .number(0),
                "output_tokens": .number(0),
                "thinking_tokens": .number(0),
                "cache_read_tokens": .number(0),
                "total_tokens": .number(0),
            ]),
            "command": .object([
                "name": .string("usage"),
                "data": .object([
                    "groups": .array(groups),
                    "credits": .object(credits),
                ]),
            ]),
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(payload)) ?? Data()
    }

    private mutating func refillIfElapsed(_ index: Int, at now: Date) {
        guard let start = buckets[index].windowStart,
              now.timeIntervalSince(start) >= TimeInterval(buckets[index].minutes * 60) else { return }
        buckets[index].remainingFraction = 1
        buckets[index].windowStart = nil
    }
}

/// The client side: `AntigravityUsagePoller` fetches through it when
/// `PLUME_ACP_FAKE` is set. Turns reach the account at once; the poller sees
/// them only on its next fetch, as with the real CLI.
@MainActor
final class FakeAntigravityUsage {
    static let shared = FakeAntigravityUsage()

    /// Listed in `PLUME_ACP_FAKE_FAIL` to make every fetch fail.
    static let failToken = "usage"

    private(set) var server: FakeAntigravityUsageServer
    private let now: () -> Date
    var failsFetches: Bool

    init(
        server: FakeAntigravityUsageServer = FakeAntigravityUsage.serverFromEnvironment(),
        now: @escaping () -> Date = { Date() },
        failsFetches: Bool = FakeACPKnobs.fromEnvironment()?.failingMethods.contains(FakeAntigravityUsage.failToken) ?? false
    ) {
        self.server = server
        self.now = now
        self.failsFetches = failsFetches
    }

    /// `PLUME_ACP_FAKE_USAGE=credits-only` starts the account with no quota windows.
    nonisolated static func serverFromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> FakeAntigravityUsageServer {
        environment["PLUME_ACP_FAKE_USAGE"] == "credits-only" ? .creditsOnly : FakeAntigravityUsageServer()
    }

    func recordTurn() {
        server.recordTurn(at: now())
    }

    func fetch() throws -> Data {
        if failsFetches {
            throw AntigravityUsagePoller.FetchError.nonZeroExit(1, "Error: failed to fetch usage (fake)")
        }
        return server.usageJSON(at: now())
    }
}
#endif
