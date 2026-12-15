#if DEBUG
import Foundation

/// Stands in for Apple Intelligence, so an agent can drive and capture the
/// turn summary lab on any Mac. Picked by `PLUME_FAKE_TURN_SUMMARY`:
///
/// - `1`: summaries derived from the digest's steps, after
///   `PLUME_FAKE_TURN_SUMMARY_DELAY` seconds (default 0.5).
/// - `unavailable`: reports Apple Intelligence off.
/// - `fail`: every request throws.
/// - `overflow`: the first request for each digest throws
///   `contextSizeExceeded`, so the trim-and-retry path runs.
///
/// Stateful: it numbers its requests and keeps every digest it was given,
/// and overflow remembers which digests it refused.
nonisolated final class FakeTurnSummaryModel: TurnSummaryModel, @unchecked Sendable {
    enum Scenario: String {
        case normal = "1"
        case unavailable
        case fail
        case overflow
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String { "fake turn summary failure" }
    }

    let scenario: Scenario
    let delay: TimeInterval
    let contextSize: Int

    private let lock = NSLock()
    private var _digests: [String] = []
    private var refused: Set<Int> = []

    init(scenario: Scenario = .normal, delay: TimeInterval = 0, contextSize: Int = 4096) {
        self.scenario = scenario
        self.delay = delay
        self.contextSize = contextSize
    }

    static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> FakeTurnSummaryModel? {
        guard let raw = environment["PLUME_FAKE_TURN_SUMMARY"], let scenario = Scenario(rawValue: raw) else { return nil }
        let delay = environment["PLUME_FAKE_TURN_SUMMARY_DELAY"].flatMap(TimeInterval.init) ?? 0.5
        return FakeTurnSummaryModel(scenario: scenario, delay: delay)
    }

    var digests: [String] { lock.withLock { _digests } }

    var availability: TurnSummaryAvailability {
        scenario == .unavailable ? .appleIntelligenceNotEnabled : .available
    }

    func tokenCount(for text: String) async throws -> Int {
        ChatTurnDigest.estimatedTokens(text)
    }

    func summarize(digest: String, mode: TurnSummaryMode, isFinished: Bool, bulletLimit: Int) async throws -> String {
        let shouldRefuse = lock.withLock {
            _digests.append(digest)
            guard scenario == .overflow else { return false }
            return refused.insert(digest.hashValue).inserted
        }
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        if shouldRefuse { throw TurnSummaryError.contextSizeExceeded }
        if scenario == .fail { throw Failure() }
        return Self.reply(to: digest, mode: mode)
    }

    /// Derived from the digest's steps alone, so equal digests answer alike.
    static func reply(to digest: String, mode: TurnSummaryMode) -> String {
        let steps = digest.split(separator: "\n").compactMap { line -> String? in
            for prefix in ["Step: ", "Done: "] where line.hasPrefix(prefix) {
                return String(line.dropFirst(prefix.count))
            }
            return nil
        }
        switch mode {
        case .off, .oneLine:
            guard let first = steps.first else { return "Answered without running anything" }
            return steps.count == 1 ? "Ran \(first)" : "Ran \(first) and \(steps.count - 1) more steps"
        case .bullets:
            let shown = steps.suffix(4).map { "- Ran \($0)" }
            return ([("- Took \(steps.count) steps")] + shown).joined(separator: "\n")
        }
    }
}
#endif
