import Foundation
import Observation

/// Why a Claude turn ended in a way Plume offers a way out of.
enum TurnRecoveryReason: Equatable {
    /// The account hit a usage limit. `rateLimitType` is the wire's name for
    /// the window (`five_hour`, `seven_day`), and `resetsAt` is nil when no
    /// `rejected` rate-limit event said when the limit lifts.
    case usageLimit(rateLimitType: String?, resetsAt: Date?)
    /// Headless auto mode gave up after the classifier refused too many calls.
    case classifierAbort

    /// Whether the way out is sending `TurnRecovery.continuePrompt`.
    var offersContinue: Bool {
        switch self {
        case .usageLimit: true
        case .classifierAbort: false
        }
    }

    /// The CLI has no limit-reached `result` subtype, so a limit is read from
    /// `terminal_reason`, from a 429, or from an error naming a limit while
    /// the stream says the account is held at one.
    static func classify(
        _ result: TurnResult,
        wasInterrupted: Bool,
        rejectedLimit: RejectedLimit?
    ) -> TurnRecoveryReason? {
        guard !wasInterrupted else { return nil }
        let text = result.text?.lowercased() ?? ""
        if text.contains(classifierAbortText) { return .classifierAbort }
        let isLimit = result.terminalReason == "blocking_limit"
            || (result.isError && result.apiErrorStatus == 429)
            || (result.isError && rejectedLimit != nil && text.contains("limit"))
        guard isLimit else { return nil }
        return .usageLimit(rateLimitType: rejectedLimit?.rateLimitType, resetsAt: rejectedLimit?.resetsAt)
    }

    /// From the CLI's "Agent aborted: too many classifier denials in headless mode".
    static let classifierAbortText = "too many classifier denials"
}

/// A tab's way out of a turn that ended on a usage limit or a classifier
/// abort, shown as a banner above the composer. In memory only: a relaunch
/// drops a pending continue, as the CLI does.
///
/// A usage limit with a known reset sends `continuePrompt` on its own at the
/// reset. The wait is rechecked against the wall clock at least every
/// `recheckInterval`, so a Mac that slept through the reset continues soon
/// after it wakes.
@MainActor
@Observable
final class TurnRecovery {
    typealias Sleep = @MainActor (Duration) async throws -> Void

    static let continuePrompt = InjectedContent.limitContinuePrompt
    /// Claude's usage settings, where promotional limit resets are spent.
    static let resetURL = URL(string: "https://clau.de/reset")!
    /// The reset is the server's, and a continue sent a moment early is
    /// refused all over again.
    static let autoContinueSlack: TimeInterval = 5
    static let recheckInterval: TimeInterval = 60

    private(set) var reason: TurnRecoveryReason?
    /// When the continue goes out on its own. Nil when only "Continue now"
    /// sends it.
    private(set) var autoContinueAt: Date?
    /// The error the latest recovery explains. Kept through a cancel, so the
    /// generic error banner doesn't take the dismissed banner's place.
    private(set) var coveredError: String?

    @ObservationIgnored var send: (String) -> Void = { _ in }
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let sleep: Sleep
    @ObservationIgnored private(set) var autoContinueTask: Task<Void, Never>?

    init(
        now: @escaping @MainActor () -> Date = { Date() },
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
    ) {
        self.now = now
        self.sleep = sleep
    }

    func turnEnded(_ result: TurnResult, wasInterrupted: Bool, rejectedLimit: RejectedLimit?, error: String?) {
        show(TurnRecoveryReason.classify(result, wasInterrupted: wasInterrupted, rejectedLimit: rejectedLimit), error: error)
    }

    func show(_ reason: TurnRecoveryReason?, error: String?) {
        clear()
        guard let reason else { return }
        self.reason = reason
        coveredError = error
        if case .usageLimit(_, let resetsAt?) = reason, resetsAt > now() {
            scheduleContinue(at: resetsAt.addingTimeInterval(Self.autoContinueSlack))
        }
    }

    /// Drops the banner and any pending continue.
    func cancel() {
        stopTimer()
        reason = nil
    }

    /// A new turn, or the session closing, ends everything this held.
    func clear() {
        cancel()
        coveredError = nil
    }

    func continueNow() {
        guard reason?.offersContinue == true else { return }
        cancel()
        send(Self.continuePrompt)
    }

    func covers(error: String?) -> Bool {
        error != nil && error == coveredError
    }

    private func scheduleContinue(at date: Date) {
        autoContinueAt = date
        autoContinueTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                let remaining = date.timeIntervalSince(self.now())
                if remaining <= 0 {
                    self.continueNow()
                    return
                }
                do {
                    try await self.sleep(.seconds(min(remaining, Self.recheckInterval)))
                } catch {
                    return
                }
            }
        }
    }

    private func stopTimer() {
        autoContinueTask?.cancel()
        autoContinueTask = nil
        autoContinueAt = nil
    }
}
