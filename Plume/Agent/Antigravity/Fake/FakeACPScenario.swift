#if DEBUG
import Foundation

/// Named starting scenarios for the stateful `#if DEBUG` Antigravity ACP fake,
/// selected via `PLUME_ACP_FAKE=<scenario>`.
nonisolated enum FakeACPScenario: String, CaseIterable, Identifiable, Sendable {
    case `default` = "default"
    case permissions = "permissions"
    case questions = "questions"
    case planApproval = "plan_approval"
    case toolsAndDiffs = "tools-and-diffs"
    case subagents = "subagents"
    case error = "error"
    case slow = "slow"

    var id: String { rawValue }

    /// Per-frame delivery delay when `PLUME_ACP_FAKE_DELAY_MS` is not set.
    var defaultDelayMS: Int {
        switch self {
        case .slow: 150
        case .default, .permissions, .questions, .planApproval, .toolsAndDiffs, .subagents, .error: 0
        }
    }

    /// `1` and `default` select `.default`. Unknown names return `nil`.
    static func named(_ raw: String) -> FakeACPScenario? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "1" || normalized == "default" {
            return .default
        }
        return FakeACPScenario(rawValue: normalized)
    }

    static var validNamesList: String {
        allCases.map(\.rawValue).joined(separator: ", ")
    }
}

/// Environment-driven configuration knobs for `FakeACPServer` and `FakeACPBackend`.
nonisolated struct FakeACPKnobs: Equatable, Hashable, Sendable {
    static let scenarioKey = "PLUME_ACP_FAKE"
    static let delayKey = "PLUME_ACP_FAKE_DELAY_MS"
    static let connectDelayKey = "PLUME_ACP_FAKE_CONNECT_DELAY_MS"
    static let failKey = "PLUME_ACP_FAKE_FAIL"
    static let failCodeKey = "PLUME_ACP_FAKE_FAIL_CODE"

    var scenario: FakeACPScenario
    var delayMS: Int
    /// How long `initialize` waits for its reply.
    var connectDelayMS = 0
    /// ACP JSON-RPC method names that should fail with `failureCode`
    /// (e.g. `"initialize"`, `"session/new"`, `"session/prompt"`, `"session/set_config_option"`).
    var failingMethods: Set<String>
    /// Internal error, unless a test needs one the protocol gives a meaning.
    var failureCode = -32603
    /// The thought level a conversation from `session/new` starts at.
    var newSessionThoughtLevel = "medium"
    /// Modes left out, as by an `agy` that predates them.
    var omittedModeIDs: Set<String> = []
    /// Set when `PLUME_ACP_FAKE` named an unrecognized scenario so `initialize`
    /// surfaces a clear error listing valid scenario names.
    var unknownScenarioName: String?

    init(
        scenario: FakeACPScenario = .default,
        delayMS: Int? = nil,
        failingMethods: Set<String> = [],
        unknownScenarioName: String? = nil
    ) {
        self.scenario = scenario
        self.delayMS = max(0, delayMS ?? scenario.defaultDelayMS)
        self.failingMethods = failingMethods
        self.unknownScenarioName = unknownScenarioName
    }

    /// Returns `nil` when `PLUME_ACP_FAKE` is unset or blank.
    static func fromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> FakeACPKnobs? {
        guard let rawScenario = environment[scenarioKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawScenario.isEmpty
        else { return nil }

        let parsedScenario = FakeACPScenario.named(rawScenario)
        let scenario = parsedScenario ?? .error
        let unknownName = parsedScenario == nil ? rawScenario : nil

        let explicitDelay: Int? = environment[delayKey]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap(Int.init)
            .map { max(0, $0) }

        let failing: Set<String> = Set(
            (environment[failKey] ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        )

        var knobs = FakeACPKnobs(
            scenario: scenario,
            delayMS: explicitDelay,
            failingMethods: failing,
            unknownScenarioName: unknownName
        )
        knobs.connectDelayMS = max(0, environment[connectDelayKey].flatMap(Int.init) ?? 0)
        if let code = environment[failCodeKey].flatMap(Int.init) { knobs.failureCode = code }
        return knobs
    }
}
#endif
