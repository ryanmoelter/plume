import Foundation
import Observation

/// Why a reply stopped before the turn was done.
enum StoppedEarlyCause: Equatable {
    /// The reply ran out of output tokens (`stop_reason: max_tokens`).
    case maxTokens
    case maxTurns
    /// A server error, or a 429 that is a throttle rather than a usage limit.
    case apiError(status: Int?)
    case modelError
    /// The CLI abandoned the stream or the tool calls it was running.
    case streamAborted
    /// `claude` exited while the turn was running.
    case exitedMidTurn
    /// Plume quit or crashed while the turn was running.
    case cutOffByRelaunch

    /// An aborted stream may be a stop made outside Plume, such as from
    /// Remote Control, which an automatic continue would undo.
    var allowsAutoContinue: Bool {
        self != .streamAborted
    }
}

/// Why a Claude turn ended in a way Plume offers a way out of.
enum TurnRecoveryReason: Equatable {
    /// The account hit a usage limit. `rateLimitType` is the wire's name for
    /// the window (`five_hour`, `seven_day`), and `resetsAt` is nil when no
    /// `rejected` rate-limit event said when the limit lifts.
    case usageLimit(rateLimitType: String?, resetsAt: Date?)
    /// Headless auto mode gave up after the classifier refused too many calls.
    case classifierAbort
    case stoppedEarly(StoppedEarlyCause)

    /// Whether the way out is sending `continuePrompt`.
    var offersContinue: Bool {
        switch self {
        case .usageLimit, .stoppedEarly: true
        case .classifierAbort: false
        }
    }

    var continuePrompt: String? {
        switch self {
        case .usageLimit: InjectedContent.limitContinuePrompt
        case .stoppedEarly: InjectedContent.stoppedEarlyContinuePrompt
        case .classifierAbort: nil
        }
    }

    var isStoppedEarly: Bool {
        if case .stoppedEarly = self { return true }
        return false
    }

    /// A usage limit is `api_error: usage_limit_reached`. A CLI too old to
    /// send that is read from a 429, or from an error naming a limit while the
    /// stream says the account is held at one. `terminal_reason:
    /// blocking_limit` is a full context window, not a usage limit.
    static func classify(
        _ result: TurnResult,
        wasInterrupted: Bool,
        rejectedLimit: RejectedLimit?
    ) -> TurnRecoveryReason? {
        guard !wasInterrupted else { return nil }
        let text = result.text?.lowercased() ?? ""
        let endedAbnormally = result.isError || (result.terminalReason ?? "completed") != "completed"
        if endedAbnormally, text.contains(classifierAbortText) { return .classifierAbort }
        let mayBeUntypedLimit = result.apiError == nil && !isServerThrottle(result)
            && (result.apiErrorStatus == 429 || (rejectedLimit != nil && text.contains("limit")))
        if result.isError, result.apiError == "usage_limit_reached" || mayBeUntypedLimit {
            return .usageLimit(rateLimitType: rejectedLimit?.rateLimitType, resetsAt: rejectedLimit?.resetsAt)
        }
        return stoppedEarlyCause(of: result).map { .stoppedEarly($0) }
    }

    /// Only stops that continuing can get past. A hook, a full context, a
    /// deferred tool or a request to background the turn stopped it on
    /// purpose, and an image error repeats on every retry.
    static func stoppedEarlyCause(of result: TurnResult) -> StoppedEarlyCause? {
        switch result.terminalReason ?? "completed" {
        case "max_turns": return .maxTurns
        case "api_error":
            // A 4xx is the request's own fault and would fail again, except a throttle.
            guard let status = result.apiErrorStatus else { return .apiError(status: nil) }
            return (500...599).contains(status) || isServerThrottle(result) ? .apiError(status: status) : nil
        case "model_error", "malformed_tool_use_exhausted": return .modelError
        case "aborted_streaming", "aborted_tools", "rapid_refill_breaker": return .streamAborted
        case "completed": return result.stopReason == "max_tokens" ? .maxTokens : nil
        default: return nil
        }
    }

    /// A 429 the server sends when it is busy, which the CLI words as "Server
    /// is temporarily limiting requests (not your usage limit)".
    private static func isServerThrottle(_ result: TurnResult) -> Bool {
        result.apiErrorStatus == 429 && result.text?.contains("not your usage limit") == true
    }

    /// From the CLI's "Agent aborted: too many classifier denials in headless mode".
    static let classifierAbortText = "too many classifier denials"
}

/// A tab's way out of a turn that ended on a usage limit, a classifier abort
/// or an early stop, shown as a banner above the composer. In memory only:
/// quitting Plume drops a pending continue, as the CLI does, and `TurnCutOff`
/// finds a turn the quit cut off from the tab instead.
///
/// A usage limit with a known reset sends `continuePrompt` on its own at the
/// reset. The wait is rechecked against the wall clock at least every
/// `recheckInterval`, so a Mac that slept through the reset continues soon
/// after it wakes.
///
/// An early stop continues on its own only with the setting on, after
/// `stoppedEarlyGrace`, and at most `maxConsecutiveAutoContinues` times
/// before a message the user sends, so a reply that keeps stopping can't
/// loop.
@MainActor
@Observable
final class TurnRecovery {
    typealias Sleep = @MainActor (Duration) async throws -> Void

    static let continuePrompt = InjectedContent.limitContinuePrompt
    static let stoppedEarlyPrompt = InjectedContent.stoppedEarlyContinuePrompt
    /// Claude's usage settings, where promotional limit resets are spent.
    static let resetURL = URL(string: "https://clau.de/reset")!
    /// The reset is the server's, and a continue sent a moment early is
    /// refused all over again.
    static let autoContinueSlack: TimeInterval = 5
    static let recheckInterval: TimeInterval = 60
    /// Long enough to read the banner and cancel.
    static let stoppedEarlyGrace: TimeInterval = 3
    static let maxConsecutiveAutoContinues = 2

    private(set) var reason: TurnRecoveryReason?
    /// When the continue goes out on its own. Nil when only "Continue now"
    /// sends it.
    private(set) var autoContinueAt: Date?
    /// The error the latest recovery explains. Kept through a cancel, so the
    /// generic error banner doesn't take the dismissed banner's place.
    private(set) var coveredError: String?
    /// Early-stop continues sent on their own since the user last sent.
    private(set) var consecutiveAutoContinues = 0

    /// False for a session with no chat to show the banner in, whose turn end
    /// is its parent's to deal with.
    @ObservationIgnored var isEnabled = true
    @ObservationIgnored var send: (String) -> Void = { _ in }
    /// Told when a turn starts, with its start, and when it ends or the user
    /// lets go of a stopped one, with nil.
    @ObservationIgnored var recordTurnInFlight: @MainActor (Date?) -> Void = { _ in }
    /// Told when a continue is scheduled to go out on its own.
    @ObservationIgnored var onSchedule: @MainActor () -> Void = {}
    /// Told when the user cancels the pending continue or dismisses the banner.
    @ObservationIgnored var onLetGo: @MainActor () -> Void = {}
    @ObservationIgnored var autoContinuesStoppedReplies: @MainActor () -> Bool = { AppSettings.shared.autoContinuesStoppedReplies }
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let sleep: Sleep
    @ObservationIgnored private(set) var autoContinueTask: Task<Void, Never>?
    @ObservationIgnored private var autoContinueCountsTowardCap = false
    /// A continue a failed relaunch could not schedule, for the next one to
    /// take over.
    @ObservationIgnored private var heldContinueAt: Date?

    init(
        now: @escaping @MainActor () -> Date = { Date() },
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
    ) {
        self.now = now
        self.sleep = sleep
    }

    func turnEnded(_ result: TurnResult, wasInterrupted: Bool, rejectedLimit: RejectedLimit?, error: String?) {
        recordTurnInFlight(nil)
        show(TurnRecoveryReason.classify(result, wasInterrupted: wasInterrupted, rejectedLimit: rejectedLimit), error: error)
    }

    /// Any turn, whoever started it, ends what this held.
    func turnBegan() {
        clear()
        recordTurnInFlight(now())
    }

    /// Anything but a continue starting a turn is the user (or a host)
    /// moving the conversation on, which resets the cap.
    func messageSent(isContinue: Bool) {
        if !isContinue { consecutiveAutoContinues = 0 }
    }

    /// An exit before the session reported itself is a launch that failed,
    /// which the chat's own error and Reconnect explain, and which no
    /// continue can fix. Any exit that shows no early stop lets go of the
    /// turn, so a relaunch doesn't offer it again.
    func processExited(midTurn: Bool, afterStarting: Bool, error: String?) {
        guard afterStarting, midTurn else {
            if !afterStarting { stopTimer() }
            recordTurnInFlight(nil)
            return
        }
        show(.stoppedEarly(.exitedMidTurn), error: error)
    }

    /// `allowsAutoContinue` false shows an early stop without continuing it,
    /// for a caller that decides that itself.
    func show(_ reason: TurnRecoveryReason?, error: String?, allowsAutoContinue: Bool = true) {
        clear()
        guard isEnabled, let reason else { return }
        self.reason = reason
        coveredError = error
        switch reason {
        case .usageLimit(_, let resetsAt?) where resetsAt > now():
            scheduleContinue(at: resetsAt.addingTimeInterval(Self.autoContinueSlack), countsTowardCap: false)
        case .stoppedEarly where allowsAutoContinue:
            autoContinueIfAllowed()
        default:
            break
        }
    }

    /// Schedules an early stop's continue, if the setting is on and the cap
    /// is not reached.
    func autoContinueIfAllowed() {
        guard case .stoppedEarly(let cause) = reason, cause.allowsAutoContinue, autoContinueTask == nil,
              consecutiveAutoContinues < Self.maxConsecutiveAutoContinues,
              autoContinuesStoppedReplies()
        else { return }
        scheduleContinue(at: now().addingTimeInterval(Self.stoppedEarlyGrace), countsTowardCap: true)
    }

    /// Drops the banner and any pending continue.
    func cancel() {
        stopTimer()
        reason = nil
    }

    /// Keeps the banner, without its pending continue. Declining an early
    /// stop's continue also lets go of the cut-off turn, so a relaunch doesn't
    /// continue it either.
    func cancelAutoContinue() {
        stopTimer()
        if reason?.isStoppedEarly == true { recordTurnInFlight(nil) }
        onLetGo()
    }

    /// The user letting go of an early stop also lets go of the cut-off turn,
    /// so a relaunch doesn't offer it again.
    func dismiss() {
        let wasStoppedEarly = reason?.isStoppedEarly == true
        cancel()
        if wasStoppedEarly { recordTurnInFlight(nil) }
        onLetGo()
    }

    /// Stops the pending continue but keeps what `inherit(from:)` needs to
    /// take it over, for a session closing to restart.
    func suspend() {
        autoContinueTask?.cancel()
        autoContinueTask = nil
    }

    /// A new turn, or the session closing, ends everything this held.
    func clear() {
        cancel()
        coveredError = nil
    }

    func continueNow() {
        guard let prompt = reason?.continuePrompt else { return }
        cancel()
        send(prompt)
    }

    func covers(error: String?) -> Bool {
        error != nil && error == coveredError
    }

    /// Takes over the banner, its pending continue and the cap's count from
    /// the session this one replaces. The previous one's timer is stopped, so
    /// only this one sends. A session that `canContinue` false can't send, so
    /// it only holds the pending continue.
    func inherit(from previous: TurnRecovery, canContinue: Bool = true) {
        consecutiveAutoContinues = previous.consecutiveAutoContinues
        guard reason == nil, let inherited = previous.reason else { return }
        let pendingAt = previous.autoContinueAt ?? previous.heldContinueAt
        let countsTowardCap = previous.autoContinueCountsTowardCap
        previous.suspend()
        reason = inherited
        coveredError = previous.coveredError
        guard let pendingAt else { return }
        if canContinue {
            scheduleContinue(at: pendingAt, countsTowardCap: countsTowardCap)
        } else {
            heldContinueAt = pendingAt
            autoContinueCountsTowardCap = countsTowardCap
        }
    }

    private func scheduleContinue(at date: Date, countsTowardCap: Bool) {
        autoContinueAt = date
        autoContinueCountsTowardCap = countsTowardCap
        onSchedule()
        autoContinueTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                let remaining = date.timeIntervalSince(self.now())
                if remaining <= 0 {
                    if countsTowardCap { self.consecutiveAutoContinues += 1 }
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
        heldContinueAt = nil
    }
}
