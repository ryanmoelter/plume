import Foundation
import Testing
@testable import Plume

/// A turn ends on a usage limit when the CLI says `blocking_limit`, on a 429,
/// or on an error naming a limit while the stream holds the account at one;
/// it ends on a classifier abort when the result says so. A user's interrupt
/// is neither, whatever the result carries.
@MainActor
struct TurnRecoveryClassifyTests {
    private let rejected = RejectedLimit(rateLimitType: "five_hour", resetsAt: Date(timeIntervalSince1970: 1_797_335_400))

    private func result(
        isError: Bool = false,
        text: String? = nil,
        terminalReason: String? = nil,
        apiErrorStatus: Int? = nil
    ) -> TurnResult {
        TurnResult(
            subtype: isError ? "error_during_execution" : "success",
            isError: isError,
            text: text,
            totalCostUSD: nil,
            contextWindow: nil,
            inputTokens: nil,
            cacheReadInputTokens: nil,
            cacheCreationInputTokens: nil,
            outputTokens: nil,
            terminalReason: terminalReason,
            apiErrorStatus: apiErrorStatus
        )
    }

    @Test func blockingLimitIsAUsageLimitWithTheRejectedWindow() {
        let reason = TurnRecoveryReason.classify(
            result(isError: true, terminalReason: "blocking_limit"), wasInterrupted: false, rejectedLimit: rejected
        )
        #expect(reason == .usageLimit(rateLimitType: "five_hour", resetsAt: rejected.resetsAt))
    }

    @Test func blockingLimitWithoutARejectedEventHasNoResetTime() {
        let reason = TurnRecoveryReason.classify(
            result(terminalReason: "blocking_limit"), wasInterrupted: false, rejectedLimit: nil
        )
        #expect(reason == .usageLimit(rateLimitType: nil, resetsAt: nil))
    }

    @Test func a429ErrorIsAUsageLimit() {
        let reason = TurnRecoveryReason.classify(
            result(isError: true, text: "API Error: 429", terminalReason: "api_error", apiErrorStatus: 429),
            wasInterrupted: false, rejectedLimit: nil
        )
        #expect(reason == .usageLimit(rateLimitType: nil, resetsAt: nil))
    }

    @Test func anErrorNamingALimitCountsOnlyWhileTheAccountIsRejected() {
        let failed = result(isError: true, text: "You've hit your limit · resets 3pm")
        #expect(TurnRecoveryReason.classify(failed, wasInterrupted: false, rejectedLimit: rejected) != nil)
        #expect(TurnRecoveryReason.classify(failed, wasInterrupted: false, rejectedLimit: nil) == nil)
    }

    @Test func tooManyClassifierDenialsIsAnAbort() {
        let reason = TurnRecoveryReason.classify(
            result(isError: true, text: "Agent aborted: too many classifier denials in headless mode"),
            wasInterrupted: false, rejectedLimit: nil
        )
        #expect(reason == .classifierAbort)
        #expect(reason?.offersContinue == false)
    }

    @Test func anInterruptIsNeverALimitOrAnAbort() {
        let cases = [
            result(isError: true, terminalReason: "blocking_limit"),
            result(isError: true, apiErrorStatus: 429),
            result(isError: true, text: "Agent aborted: too many classifier denials in headless mode"),
        ]
        for interrupted in cases {
            #expect(TurnRecoveryReason.classify(interrupted, wasInterrupted: true, rejectedLimit: rejected) == nil)
        }
    }

    @Test func anOrdinaryTurnEndNeedsNoRecovery() {
        #expect(TurnRecoveryReason.classify(result(terminalReason: "completed"), wasInterrupted: false, rejectedLimit: rejected) == nil)
        #expect(TurnRecoveryReason.classify(
            result(isError: true, text: "API Error: 500", terminalReason: "api_error", apiErrorStatus: 500),
            wasInterrupted: false, rejectedLimit: nil
        ) == nil)
    }
}

/// A usage limit with a known reset continues on its own once the reset (plus
/// `autoContinueSlack`) passes; Cancel, a new turn and Continue now each end
/// the wait. The clock and the sleep are fakes, so nothing here waits.
@MainActor
struct TurnRecoverySchedulingTests {
    private final class FakeClock {
        var now = Date(timeIntervalSince1970: 1_000_000)
        var sleeps: [Duration] = []
    }

    private func makeRecovery(_ clock: FakeClock) -> (TurnRecovery, () -> [String]) {
        let recovery = TurnRecovery(
            now: { clock.now },
            sleep: { duration in
                clock.sleeps.append(duration)
                clock.now = clock.now.addingTimeInterval(Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
            }
        )
        var sent: [String] = []
        recovery.send = { sent.append($0) }
        return (recovery, { sent })
    }

    @Test func continuesAtTheResetAfterRecheckingEachMinute() async {
        let clock = FakeClock()
        let (recovery, sent) = makeRecovery(clock)
        let resetsAt = clock.now.addingTimeInterval(150)

        recovery.show(.usageLimit(rateLimitType: "five_hour", resetsAt: resetsAt), error: "limit")
        #expect(recovery.autoContinueAt == resetsAt.addingTimeInterval(TurnRecovery.autoContinueSlack))
        await recovery.autoContinueTask?.value

        #expect(sent() == [TurnRecovery.continuePrompt])
        // 155 s to wait, in sleeps of at most a minute: 60 + 60 + 35.
        #expect(clock.sleeps == [.seconds(60), .seconds(60), .seconds(35)])
        #expect(recovery.reason == nil)
        #expect(recovery.autoContinueAt == nil)
    }

    @Test func aMacThatSleptPastTheResetContinuesOnWaking() async {
        let clock = FakeClock()
        let recovery = TurnRecovery(
            now: { clock.now },
            sleep: { _ in clock.now = clock.now.addingTimeInterval(3 * 3600) }
        )
        var sent: [String] = []
        recovery.send = { sent.append($0) }

        recovery.show(.usageLimit(rateLimitType: nil, resetsAt: clock.now.addingTimeInterval(3600)), error: nil)
        await recovery.autoContinueTask?.value

        #expect(sent == [TurnRecovery.continuePrompt])
    }

    @Test func cancelStopsTheContinueButKeepsTheErrorCovered() async {
        let clock = FakeClock()
        let (recovery, sent) = makeRecovery(clock)
        recovery.show(.usageLimit(rateLimitType: nil, resetsAt: clock.now.addingTimeInterval(600)), error: "limit")
        let task = recovery.autoContinueTask

        recovery.cancel()
        await task?.value

        #expect(sent().isEmpty)
        #expect(recovery.reason == nil)
        #expect(recovery.covers(error: "limit"))
    }

    @Test func clearForgetsTheCoveredError() {
        let (recovery, _) = makeRecovery(FakeClock())
        recovery.show(.classifierAbort, error: "Agent aborted")
        #expect(recovery.covers(error: "Agent aborted"))

        recovery.clear()

        #expect(!recovery.covers(error: "Agent aborted"))
        #expect(recovery.reason == nil)
    }

    @Test func anUnknownResetShowsTheBannerWithoutAContinue() {
        let (recovery, sent) = makeRecovery(FakeClock())
        recovery.show(.usageLimit(rateLimitType: nil, resetsAt: nil), error: nil)

        #expect(recovery.reason != nil)
        #expect(recovery.autoContinueAt == nil)
        #expect(recovery.autoContinueTask == nil)
        #expect(sent().isEmpty)
    }

    @Test func continueNowSendsOnceAndEndsTheWait() {
        let clock = FakeClock()
        let (recovery, sent) = makeRecovery(clock)
        recovery.show(.usageLimit(rateLimitType: nil, resetsAt: clock.now.addingTimeInterval(600)), error: nil)

        recovery.continueNow()
        recovery.continueNow()

        #expect(sent() == [TurnRecovery.continuePrompt])
        #expect(recovery.autoContinueTask == nil)
    }

    @Test func aClassifierAbortNeverContinues() {
        let (recovery, sent) = makeRecovery(FakeClock())
        recovery.show(.classifierAbort, error: nil)

        recovery.continueNow()

        #expect(sent().isEmpty)
        #expect(recovery.reason == .classifierAbort)
    }
}

/// The session shows a recovery from the turn's `result` and the quota's
/// rejected limit, sends the continue as an ordinary user turn, and drops the
/// recovery when the next turn starts or the session closes.
@MainActor
struct HeadlessSessionTurnRecoveryTests {
    private func makeSession(rejected: Bool = true) -> (HeadlessSession, () -> [String]) {
        let store = QuotaStore()
        if rejected {
            store.record(RateLimitInfo(
                fiveHour: nil, sevenDay: nil, isUsingOverage: false,
                status: .rejected, rateLimitType: "five_hour", resetsAt: Date().addingTimeInterval(3600)
            ))
        }
        let session = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: StatusEngine(), quotaStore: store)
        var lines: [String] = []
        session.debugLineSink = { lines.append($0) }
        return (session, { lines.filter { $0.contains(#""type":"user""#) } })
    }

    private func limitResult() -> TurnResult {
        TurnResult(
            subtype: "error_during_execution", isError: true, text: "You've hit your limit",
            totalCostUSD: nil, contextWindow: nil, inputTokens: nil, cacheReadInputTokens: nil,
            cacheCreationInputTokens: nil, outputTokens: nil, terminalReason: "blocking_limit"
        )
    }

    @Test func aLimitShowsACountdownAndCoversTheError() {
        let (session, _) = makeSession()
        session.submit(text: "go")

        session.handle(.result(limitResult()))

        guard case .usageLimit(let type, let resetsAt?) = session.turnRecovery.reason, type == "five_hour" else {
            Issue.record("expected a five-hour usage limit, got \(String(describing: session.turnRecovery.reason))")
            return
        }
        #expect(session.turnRecovery.autoContinueAt == resetsAt.addingTimeInterval(TurnRecovery.autoContinueSlack))
        #expect(session.turnRecovery.covers(error: session.lastError))
        session.stop()
    }

    @Test func continueNowSendsTheCLIResumePromptAsAUserTurn() {
        let (session, userTurns) = makeSession()
        session.submit(text: "go")
        session.handle(.result(limitResult()))

        session.turnRecovery.continueNow()

        #expect(userTurns().count == 2)
        #expect(userTurns().last?.contains("You can continue now.") == true)
        #expect(session.turnRecovery.reason == nil)
        #expect(session.isWorking)
    }

    @Test func theUserSendingAMessageClearsTheRecovery() {
        let (session, _) = makeSession()
        session.submit(text: "go")
        session.handle(.result(limitResult()))

        session.submit(text: "something else")

        #expect(session.turnRecovery.reason == nil)
        #expect(session.turnRecovery.autoContinueTask == nil)
    }

    @Test func stoppingTheSessionClearsTheRecovery() {
        let (session, _) = makeSession()
        session.submit(text: "go")
        session.handle(.result(limitResult()))

        session.stop()

        #expect(session.turnRecovery.reason == nil)
    }

    @Test func anInterruptedTurnShowsNoRecovery() {
        let (session, _) = makeSession()
        session.submit(text: "go")
        session.interrupt()

        session.handle(.result(limitResult()))

        #expect(session.turnRecovery.reason == nil)
    }
}

@MainActor
struct TurnRecoveryTextTests {
    @Test func countdownRoundsUp() {
        #expect(TurnRecoveryText.duration(0.2) == "1s")
        #expect(TurnRecoveryText.duration(59.4) == "60s")
        #expect(TurnRecoveryText.duration(60) == "1m")
        #expect(TurnRecoveryText.duration(61) == "2m")
        #expect(TurnRecoveryText.duration(83 * 60) == "1h 23m")
    }

    @Test func titleNamesTheWindowAndTheWait() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(TurnRecoveryText.usageLimitTitle(limit: "5-hour limit", continuesAt: now.addingTimeInterval(83 * 60), now: now)
            == "5-hour limit reached · Continues in 1h 23m")
        #expect(TurnRecoveryText.usageLimitTitle(limit: nil, continuesAt: nil, now: now) == "Usage limit reached")
        #expect(TurnRecoveryText.usageLimitTitle(limit: "weekly limit", continuesAt: now, now: now)
            == "Weekly limit reached · Continuing…")
    }

    @Test func aResetMoreThanTwelveHoursOutReadsAsAClockTime() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let title = TurnRecoveryText.usageLimitTitle(limit: nil, continuesAt: now.addingTimeInterval(13 * 3600), now: now)
        #expect(title.hasPrefix("Usage limit reached · Continues "))
        #expect(!title.contains(" in "))
    }

    @Test func controlValueDescribesTheState() {
        let resets = Date(timeIntervalSince1970: 1_797_335_400)
        #expect(TurnRecoveryText.controlValue(.usageLimit(rateLimitType: nil, resetsAt: resets), autoContinueAt: resets.addingTimeInterval(5))
            == "usage-limit resets=1797335400 auto-continue=1797335405")
        #expect(TurnRecoveryText.controlValue(.usageLimit(rateLimitType: nil, resetsAt: nil), autoContinueAt: nil)
            == "usage-limit resets=unknown")
        #expect(TurnRecoveryText.controlValue(.classifierAbort, autoContinueAt: nil) == "classifier-abort")
    }

    @Test func theScheduleTicksPerMinuteThenPerSecond() {
        #expect(CountdownSchedule.Entries.step(remaining: 150) == 30)
        #expect(CountdownSchedule.Entries.step(remaining: 120) == 60)
        #expect(CountdownSchedule.Entries.step(remaining: 45) == 1)
    }
}

/// The continue Plume sends is recognized in the transcript, so it reads as a
/// short "Continue" after a relaunch too, and a tool call auto mode refused is
/// recognized from the result the CLI writes for it.
struct TurnRecoveryTranscriptTests {
    @Test func theResumePromptIsALimitContinue() {
        let kind = InjectedContent.classify(text: "\n\(InjectedContent.limitContinuePrompt)\n", isMeta: false)
        #expect(kind == .limitContinue)
        #expect(kind.isSentByUser)
        #expect(!kind.isUserProse)
        #expect(kind.markerLabel == "Continue")
    }

    @Test func otherTextMentioningContinueStaysTheUsers() {
        #expect(InjectedContent.classify(text: "continue", isMeta: false) == .userMessage)
        #expect(InjectedContent.classify(text: "You can continue now.", isMeta: false) == .userMessage)
    }

    @Test func aClassifierDenialIsRecognizedFromItsResult() {
        #expect(AutoModeDenial.matches(
            "Permission for this action was denied by the Claude Code auto mode classifier. Reason: force-push to main"
        ))
        #expect(!AutoModeDenial.matches("Permission for this action has been denied. Reason: deny rule"))
        #expect(!AutoModeDenial.matches(nil))
    }
}
