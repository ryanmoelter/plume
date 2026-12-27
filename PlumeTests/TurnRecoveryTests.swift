import Foundation
import Testing
@testable import Plume

/// A turn ends on a usage limit on a 429, or on an error naming a limit while
/// the stream holds the account at one; it ends on a classifier abort when the
/// result says so. A user's interrupt is neither, whatever the result carries.
@MainActor
struct TurnRecoveryClassifyTests {
    private let rejected = RejectedLimit(rateLimitType: "five_hour", resetsAt: Date(timeIntervalSince1970: 1_797_335_400))

    private func result(
        isError: Bool = false,
        text: String? = nil,
        stopReason: String? = nil,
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
            stopReason: stopReason,
            terminalReason: terminalReason,
            apiErrorStatus: apiErrorStatus
        )
    }

    /// `blocking_limit` is the context window being full, which continuing
    /// would only hit again.
    @Test func blockingLimitIsNeitherAUsageLimitNorAnEarlyStop() {
        let reason = TurnRecoveryReason.classify(
            result(isError: true, terminalReason: "blocking_limit"), wasInterrupted: false, rejectedLimit: rejected
        )
        #expect(reason == nil)
    }

    @Test func a429TakesTheRejectedWindow() {
        let reason = TurnRecoveryReason.classify(
            result(isError: true, terminalReason: "api_error", apiErrorStatus: 429), wasInterrupted: false, rejectedLimit: rejected
        )
        #expect(reason == .usageLimit(rateLimitType: "five_hour", resetsAt: rejected.resetsAt))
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
            result(isError: true, text: "You've hit your limit"),
            result(isError: true, apiErrorStatus: 429),
            result(isError: true, text: "Agent aborted: too many classifier denials in headless mode"),
        ]
        for interrupted in cases {
            #expect(TurnRecoveryReason.classify(interrupted, wasInterrupted: true, rejectedLimit: rejected) == nil)
        }
    }

    @Test func aSuccessfulReplyQuotingTheAbortIsNotAnAbort() {
        let quoting = result(
            text: "The CLI prints \"Agent aborted: too many classifier denials in headless mode\" when it gives up.",
            terminalReason: "completed"
        )
        #expect(TurnRecoveryReason.classify(quoting, wasInterrupted: false, rejectedLimit: nil) == nil)
    }

    @Test func anOrdinaryTurnEndNeedsNoRecovery() {
        #expect(TurnRecoveryReason.classify(result(terminalReason: "completed"), wasInterrupted: false, rejectedLimit: rejected) == nil)
        #expect(TurnRecoveryReason.classify(
            result(stopReason: "end_turn", terminalReason: "completed"), wasInterrupted: false, rejectedLimit: nil
        ) == nil)
        #expect(TurnRecoveryReason.classify(result(), wasInterrupted: false, rejectedLimit: nil) == nil)
    }

    @Test func eachStopContinuingCanGetPastIsAnEarlyStop() {
        let cases: [(TurnResult, StoppedEarlyCause)] = [
            (result(stopReason: "max_tokens", terminalReason: "completed"), .maxTokens),
            (result(stopReason: "max_tokens"), .maxTokens),
            (result(isError: true, terminalReason: "max_turns"), .maxTurns),
            (result(isError: true, text: "API Error: 529", terminalReason: "api_error", apiErrorStatus: 529), .apiError(status: 529)),
            (result(isError: true, terminalReason: "api_error"), .apiError(status: nil)),
            (result(isError: true, terminalReason: "model_error"), .modelError),
            (result(isError: true, terminalReason: "malformed_tool_use_exhausted"), .modelError),
            (result(isError: true, terminalReason: "aborted_streaming"), .streamAborted),
            (result(isError: true, terminalReason: "aborted_tools"), .streamAborted),
            (result(isError: true, terminalReason: "rapid_refill_breaker"), .streamAborted),
        ]
        for (ended, cause) in cases {
            let reason = TurnRecoveryReason.classify(ended, wasInterrupted: false, rejectedLimit: nil)
            #expect(reason == .stoppedEarly(cause), "\(String(describing: ended.terminalReason))")
            #expect(reason?.offersContinue == true)
            #expect(reason?.continuePrompt == TurnRecovery.stoppedEarlyPrompt)
        }
    }

    @Test func aDeliberateOrUnfixableStopIsNotAnEarlyStop() {
        let reasons = [
            "prompt_too_long", "hook_stopped", "stop_hook_prevented", "tool_deferred", "background_requested", "image_error",
        ]
        for reason in reasons {
            // Even with max_tokens, since the CLI's own reason is why the turn ended.
            let ended = result(isError: true, stopReason: "max_tokens", terminalReason: reason)
            #expect(TurnRecoveryReason.classify(ended, wasInterrupted: false, rejectedLimit: nil) == nil, "\(reason)")
        }
    }

    @Test func aClientErrorIsNotAnEarlyStop() {
        for status in [400, 401, 404, 413] {
            let ended = result(isError: true, terminalReason: "api_error", apiErrorStatus: status)
            #expect(TurnRecoveryReason.classify(ended, wasInterrupted: false, rejectedLimit: nil) == nil, "\(status)")
        }
        let overloaded = result(isError: true, terminalReason: "api_error", apiErrorStatus: 503)
        #expect(TurnRecoveryReason.classify(overloaded, wasInterrupted: false, rejectedLimit: nil) == .stoppedEarly(.apiError(status: 503)))
    }

    @Test func a429APIErrorStaysAUsageLimit() {
        let reason = TurnRecoveryReason.classify(
            result(isError: true, terminalReason: "api_error", apiErrorStatus: 429), wasInterrupted: false, rejectedLimit: nil
        )
        #expect(reason == .usageLimit(rateLimitType: nil, resetsAt: nil))
    }

    @Test func anInterruptIsNeverAnEarlyStop() {
        let cases = [
            result(stopReason: "max_tokens"),
            result(isError: true, terminalReason: "aborted_streaming"),
            result(isError: true, terminalReason: "api_error", apiErrorStatus: 500),
        ]
        for interrupted in cases {
            #expect(TurnRecoveryReason.classify(interrupted, wasInterrupted: true, rejectedLimit: nil) == nil)
        }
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

/// An early stop continues on its own only with the setting on, after
/// `stoppedEarlyGrace`, and at most twice before something other than a
/// continue is sent. Letting go of it clears the tab's turn-in-flight flag.
@MainActor
struct TurnRecoveryStoppedEarlyTests {
    private final class Harness {
        var now = Date(timeIntervalSince1970: 1_000_000)
        var sleeps: [Duration] = []
        var sent: [String] = []
        var inFlight: [Date?] = []
        var autoContinues = true
    }

    private func makeRecovery(_ harness: Harness) -> TurnRecovery {
        let recovery = TurnRecovery(
            now: { harness.now },
            sleep: { duration in
                harness.sleeps.append(duration)
                harness.now = harness.now.addingTimeInterval(Double(duration.components.seconds))
            }
        )
        recovery.send = { harness.sent.append($0) }
        recovery.recordTurnInFlight = { harness.inFlight.append($0) }
        recovery.autoContinuesStoppedReplies = { harness.autoContinues }
        return recovery
    }

    /// What the session does as a sent continue starts its turn.
    private func stopAndAutoContinue(_ recovery: TurnRecovery) async {
        recovery.show(.stoppedEarly(.maxTokens), error: nil)
        await recovery.autoContinueTask?.value
        recovery.messageSent(isContinue: true)
        recovery.turnBegan()
    }

    @Test func withTheSettingOffItWaitsForResume() {
        let harness = Harness()
        harness.autoContinues = false
        let recovery = makeRecovery(harness)

        recovery.show(.stoppedEarly(.maxTokens), error: nil)

        #expect(recovery.reason == .stoppedEarly(.maxTokens))
        #expect(recovery.autoContinueAt == nil)
        recovery.continueNow()
        #expect(harness.sent == [TurnRecovery.stoppedEarlyPrompt])
        #expect(recovery.reason == nil)
    }

    @Test func withTheSettingOnItContinuesAfterTheGrace() async {
        let harness = Harness()
        let recovery = makeRecovery(harness)
        let shownAt = harness.now

        recovery.show(.stoppedEarly(.apiError(status: 529)), error: "API Error: 529")
        #expect(recovery.autoContinueAt == shownAt.addingTimeInterval(TurnRecovery.stoppedEarlyGrace))
        await recovery.autoContinueTask?.value

        #expect(harness.sleeps == [.seconds(3)])
        #expect(harness.sent == [TurnRecovery.stoppedEarlyPrompt])
        #expect(recovery.consecutiveAutoContinues == 1)
    }

    @Test func autoContinuesStopAfterTwoUntilTheUserSends() async {
        let harness = Harness()
        let recovery = makeRecovery(harness)

        await stopAndAutoContinue(recovery)
        await stopAndAutoContinue(recovery)
        recovery.show(.stoppedEarly(.maxTokens), error: nil)

        #expect(harness.sent.count == 2)
        #expect(recovery.reason == .stoppedEarly(.maxTokens))
        #expect(recovery.autoContinueTask == nil)

        recovery.messageSent(isContinue: false)
        recovery.turnBegan()
        recovery.show(.stoppedEarly(.maxTokens), error: nil)

        #expect(recovery.consecutiveAutoContinues == 0)
        #expect(recovery.autoContinueTask != nil)
    }

    @Test func aContinueTheUserSendsAlsoKeepsTheCount() async {
        let harness = Harness()
        let recovery = makeRecovery(harness)
        await stopAndAutoContinue(recovery)

        recovery.show(.stoppedEarly(.maxTokens), error: nil)
        recovery.cancelAutoContinue()
        recovery.continueNow()
        recovery.messageSent(isContinue: true)

        #expect(recovery.consecutiveAutoContinues == 1)
    }

    @Test func cancelKeepsTheBannerWithoutItsContinue() async {
        let harness = Harness()
        let recovery = makeRecovery(harness)
        recovery.show(.stoppedEarly(.exitedMidTurn), error: "claude exited")
        let task = recovery.autoContinueTask

        recovery.cancelAutoContinue()
        await task?.value

        #expect(harness.sent.isEmpty)
        #expect(recovery.reason == .stoppedEarly(.exitedMidTurn))
        #expect(recovery.autoContinueAt == nil)
        #expect(recovery.covers(error: "claude exited"))
    }

    @Test func aShowThatHoldsTheDecisionBackDoesNotContinue() {
        let harness = Harness()
        let recovery = makeRecovery(harness)

        recovery.show(.stoppedEarly(.cutOffByRelaunch), error: nil, allowsAutoContinue: false)
        #expect(recovery.autoContinueTask == nil)

        recovery.autoContinueIfAllowed()
        #expect(recovery.autoContinueTask != nil)
    }

    @Test func theSettingLeavesAUsageLimitAlone() {
        let harness = Harness()
        harness.autoContinues = false
        let recovery = makeRecovery(harness)

        recovery.show(.usageLimit(rateLimitType: nil, resetsAt: harness.now.addingTimeInterval(60)), error: nil)

        #expect(recovery.autoContinueTask != nil)
    }

    @Test func turnsRecordTheMarkerAndDismissingAnEarlyStopClearsIt() {
        let harness = Harness()
        harness.autoContinues = false
        let recovery = makeRecovery(harness)

        recovery.turnBegan()
        recovery.show(.stoppedEarly(.exitedMidTurn), error: nil)
        #expect(harness.inFlight == [harness.now])

        recovery.dismiss()
        #expect(harness.inFlight == [harness.now, nil])
        #expect(recovery.reason == nil)
    }

    @Test func anAbortedStreamWaitsForResume() {
        let harness = Harness()
        let recovery = makeRecovery(harness)

        recovery.show(.stoppedEarly(.streamAborted), error: nil)

        #expect(recovery.reason == .stoppedEarly(.streamAborted))
        #expect(recovery.autoContinueTask == nil)
    }

    @Test func cancellingAnEarlyStopsContinueLetsGoOfTheTurn() {
        let harness = Harness()
        let recovery = makeRecovery(harness)
        recovery.show(.stoppedEarly(.cutOffByRelaunch), error: nil)

        recovery.cancelAutoContinue()

        #expect(recovery.reason == .stoppedEarly(.cutOffByRelaunch))
        #expect(harness.inFlight == [nil])
    }

    @Test func anExitThatShowsNoEarlyStopLetsGoOfTheTurn() {
        let harness = Harness()
        let recovery = makeRecovery(harness)

        recovery.processExited(midTurn: false, afterStarting: true, error: nil)
        recovery.processExited(midTurn: true, afterStarting: false, error: "bad flag")

        #expect(recovery.reason == nil)
        #expect(harness.inFlight == [nil, nil])
    }

    @Test func dismissingAnotherBannerLeavesTheMarker() {
        let harness = Harness()
        let recovery = makeRecovery(harness)
        recovery.show(.classifierAbort, error: nil)

        recovery.dismiss()

        #expect(harness.inFlight.isEmpty)
    }

    @Test func aRelaunchedSessionKeepsCounting() async {
        let harness = Harness()
        let previous = makeRecovery(harness)
        previous.show(.stoppedEarly(.exitedMidTurn), error: nil)
        await previous.autoContinueTask?.value

        let next = makeRecovery(harness)
        next.inherit(from: previous)
        next.messageSent(isContinue: true)

        #expect(next.consecutiveAutoContinues == 1)
    }

    @Test func aRestartTakesOverTheBannerAndItsPendingContinue() async {
        let harness = Harness()
        let previous = makeRecovery(harness)
        let resetsAt = harness.now.addingTimeInterval(120)
        previous.show(.usageLimit(rateLimitType: "five_hour", resetsAt: resetsAt), error: "limit")
        let pendingAt = previous.autoContinueAt
        let previousTask = previous.autoContinueTask
        previous.suspend()

        let next = makeRecovery(harness)
        next.inherit(from: previous)

        #expect(next.reason == .usageLimit(rateLimitType: "five_hour", resetsAt: resetsAt))
        #expect(next.covers(error: "limit"))
        #expect(next.autoContinueAt == pendingAt)
        #expect(previous.autoContinueTask == nil)

        await previousTask?.value
        await next.autoContinueTask?.value
        #expect(harness.sent == [TurnRecovery.continuePrompt])
    }

    @Test func anExitBeforeTheSessionStartedShowsNothingAndContinuesNothing() async {
        let harness = Harness()
        let recovery = makeRecovery(harness)
        recovery.show(.stoppedEarly(.cutOffByRelaunch), error: nil)
        let task = recovery.autoContinueTask

        recovery.processExited(midTurn: true, afterStarting: false, error: "claude: bad flag")
        await task?.value

        #expect(recovery.reason == .stoppedEarly(.cutOffByRelaunch))
        #expect(recovery.autoContinueTask == nil)
        #expect(harness.sent.isEmpty)
    }
}

/// A tab's first resume after a relaunch shows a turn the relaunch cut off,
/// read from its turn-in-flight marker, and only that first resume does. The
/// marker follows the session's turns; only a deliberate close or the user
/// letting go of an early stop removes it outside a turn.
@MainActor
struct TurnCutOffTests {
    private let markers = TurnInFlightMarkers(
        directory: FileManager.default.temporaryDirectory.appending(path: "turns-in-flight-\(UUID().uuidString)")
    )

    private func makeSession(tab: TaskTab) -> HeadlessSession {
        let session = HeadlessSession(tabID: tab.id, taskID: UUID(), statusEngine: StatusEngine(), quotaStore: QuotaStore())
        session.debugLineSink = { _ in }
        session.turnRecovery.autoContinuesStoppedReplies = { false }
        return session
    }

    private func completed() -> TurnResult {
        TurnResult(
            subtype: "success", isError: false, text: "Done.", totalCostUSD: nil, contextWindow: nil, inputTokens: nil,
            cacheReadInputTokens: nil, cacheCreationInputTokens: nil, outputTokens: nil, terminalReason: "completed"
        )
    }

    @Test func recentIsMeasuredFromTheLaterOfTheMarkerAndTheTranscript() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let minutes: (Double) -> Date = { now.addingTimeInterval(-$0 * 60) }
        #expect(TurnCutOff.isRecent(turnStarted: minutes(10), transcriptModified: nil, now: now))
        #expect(TurnCutOff.isRecent(turnStarted: minutes(30), transcriptModified: nil, now: now))
        #expect(!TurnCutOff.isRecent(turnStarted: minutes(31), transcriptModified: nil, now: now))
        #expect(TurnCutOff.isRecent(turnStarted: minutes(120), transcriptModified: minutes(5), now: now))
        #expect(!TurnCutOff.isRecent(turnStarted: minutes(120), transcriptModified: minutes(45), now: now))
        #expect(TurnCutOff.isRecent(turnStarted: minutes(5), transcriptModified: minutes(300), now: now))
    }

    @Test func aMarkerReadsBackItsStartUntilRemoved() async {
        let tabID = UUID()
        let since = Date(timeIntervalSince1970: 1_797_335_400)

        markers.record(since, tabID: tabID)
        #expect(await markers.start(tabID: tabID) == since)

        markers.record(nil, tabID: tabID)
        #expect(await markers.start(tabID: tabID) == nil)
    }

    @Test func theFirstResumeShowsTheCutOffTurnAndALaterOneDoesNot() async {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        markers.record(Date().addingTimeInterval(-60), tabID: tab.id)

        let first = makeSession(tab: tab)
        await TurnCutOff.attach(to: first, tab: tab, isResuming: true, markers: markers)?.value
        #expect(first.turnRecovery.reason == .stoppedEarly(.cutOffByRelaunch))

        let second = makeSession(tab: tab)
        #expect(TurnCutOff.attach(to: second, tab: tab, isResuming: true, markers: markers) == nil)
        #expect(second.turnRecovery.reason == nil)
    }

    @Test func aFailedLaunchLeavesTheCutOffTurnForTheNextOne() async {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        markers.record(Date().addingTimeInterval(-60), tabID: tab.id)
        let failed = makeSession(tab: tab)
        failed.debugLineSink = nil
        failed.turnRecovery.autoContinuesStoppedReplies = { true }
        failed.failToLaunch(reason: "missing")

        #expect(TurnCutOff.attach(to: failed, tab: tab, isResuming: true, markers: markers) == nil)
        #expect(failed.turnRecovery.reason == nil)
        #expect(failed.turnRecovery.autoContinueTask == nil)
        failed.submit(text: "waiting")

        let started = makeSession(tab: tab)
        await TurnCutOff.attach(to: started, tab: tab, isResuming: true, markers: markers)?.value
        #expect(started.turnRecovery.reason == .stoppedEarly(.cutOffByRelaunch))
    }

    @Test func aLaunchCarryingAMessageShowsNothing() {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        markers.record(Date().addingTimeInterval(-60), tabID: tab.id)
        let session = makeSession(tab: tab)

        #expect(TurnCutOff.attach(to: session, tab: tab, isResuming: false, markers: markers) == nil)
        #expect(session.turnRecovery.reason == nil)
    }

    @Test func aTabWithNoMarkerShowsNothing() async {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        let session = makeSession(tab: tab)

        await TurnCutOff.attach(to: session, tab: tab, isResuming: true, markers: markers)?.value

        #expect(session.turnRecovery.reason == nil)
    }

    @Test func theMarkerIsWrittenForATurnAndRemovedAtItsEnd() async {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        let session = makeSession(tab: tab)
        TurnCutOff.attach(to: session, tab: tab, isResuming: false, markers: markers)

        session.submit(text: "go")
        #expect(await markers.start(tabID: tab.id) != nil)

        session.handle(.result(completed()))
        #expect(await markers.start(tabID: tab.id) == nil)
    }

    @Test func anExitMidTurnKeepsTheMarkerUntilDismissed() async {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        let session = makeSession(tab: tab)
        TurnCutOff.attach(to: session, tab: tab, isResuming: false, markers: markers)
        session.begin()
        session.submit(text: "go")
        session.handle(.result(completed()))
        session.submit(text: "again")

        session.debugExit(status: 1, errorLine: "boom")
        #expect(session.turnRecovery.reason == .stoppedEarly(.exitedMidTurn))
        #expect(await markers.start(tabID: tab.id) != nil)

        session.turnRecovery.dismiss()
        #expect(await markers.start(tabID: tab.id) == nil)
    }

    @Test func stoppingTheSessionKeepsTheMarker() async {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        let session = makeSession(tab: tab)
        TurnCutOff.attach(to: session, tab: tab, isResuming: false, markers: markers)
        session.submit(text: "go")

        session.stop()

        #expect(await markers.start(tabID: tab.id) != nil)
    }

    private final class Relaunches {
        var count = 0
    }

    private func sessionThatExitedMidTurn(tab: TaskTab, relaunches: Relaunches) -> HeadlessSession {
        let session = makeSession(tab: tab)
        TurnCutOff.attach(to: session, tab: tab, isResuming: false, markers: markers, relaunch: { _ in relaunches.count += 1 })
        session.begin()
        session.submit(text: "go")
        session.handle(.result(completed()))
        session.submit(text: "again")
        session.debugExit(status: 1, errorLine: "boom")
        return session
    }

    @Test func resumingAfterAnExitQueuesTheContinueForTheRelaunch() {
        let relaunches = Relaunches()
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        let session = sessionThatExitedMidTurn(tab: tab, relaunches: relaunches)
        #expect(session.queue.isEmpty)

        session.turnRecovery.continueNow()

        #expect(relaunches.count == 1)
        #expect(session.queue.map(\.isRecoveryContinue) == [true])
        withExtendedLifetime(tab) {}
    }

    @Test func resumingAfterAnExitSendsTheUsersQueuedMessageInstead() {
        let relaunches = Relaunches()
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        let session = sessionThatExitedMidTurn(tab: tab, relaunches: relaunches)
        session.requeue([QueuedMessage(parts: [.user([.text("next")])])])

        session.turnRecovery.continueNow()

        #expect(relaunches.count == 1)
        #expect(session.queue.map(\.isRecoveryContinue) == [false])
        withExtendedLifetime(tab) {}
    }

    @Test func aSendThatFailsLeavesNoMarker() async {
        let tab = TaskTab(kind: .agent, orderIndex: 0)
        let session = HeadlessSession(tabID: tab.id, taskID: UUID(), statusEngine: StatusEngine(), quotaStore: QuotaStore())
        TurnCutOff.attach(to: session, tab: tab, isResuming: false, markers: markers)

        session.submit(text: "go")

        #expect(!session.isWorking)
        #expect(await markers.start(tabID: tab.id) == nil)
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
            cacheCreationInputTokens: nil, outputTokens: nil, terminalReason: "api_error", apiErrorStatus: 429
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

    private func makeStatusSession() -> (HeadlessSession, () -> TaskStatus) {
        let store = QuotaStore()
        store.record(RateLimitInfo(
            fiveHour: nil, sevenDay: nil, isUsingOverage: false,
            status: .rejected, rateLimitType: "five_hour", resetsAt: Date().addingTimeInterval(3600)
        ))
        let engine = StatusEngine()
        let session = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: engine, quotaStore: store)
        session.debugLineSink = { _ in }
        return (session, { engine.ownStatus(forTab: session.tabID) })
    }

    @Test func aTabDueToContinueReadsMonitoringUntilCancelled() {
        let (session, status) = makeStatusSession()
        session.submit(text: "go")

        session.handle(.result(limitResult()))
        #expect(status() == .monitoring)

        session.turnRecovery.cancelAutoContinue()
        #expect(status() == .awaitingReply)
        #expect(session.turnRecovery.reason?.offersContinue == true)
        #expect(session.turnRecovery.autoContinueAt == nil)

        session.turnRecovery.continueNow()
        #expect(status() == .working)
    }

    private func makeSession(replacing old: HeadlessSession, engine: StatusEngine) -> HeadlessSession {
        let session = HeadlessSession(tabID: old.tabID, taskID: old.taskID, statusEngine: engine, quotaStore: QuotaStore())
        session.debugLineSink = { _ in }
        return session
    }

    private func limited(_ engine: StatusEngine) -> HeadlessSession {
        let store = QuotaStore()
        store.record(RateLimitInfo(
            fiveHour: nil, sevenDay: nil, isUsingOverage: false,
            status: .rejected, rateLimitType: "five_hour", resetsAt: Date().addingTimeInterval(3600)
        ))
        let session = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: engine, quotaStore: store)
        session.debugLineSink = { _ in }
        session.submit(text: "go")
        session.handle(.result(limitResult()))
        return session
    }

    @Test func aFailedRelaunchHoldsTheContinueForTheNextOne() {
        let engine = StatusEngine()
        let session = limited(engine)
        let due = session.turnRecovery.autoContinueAt

        let failed = makeSession(replacing: session, engine: engine)
        failed.failToLaunch(reason: "claude: command not found")
        failed.inherit(from: session)
        #expect(engine.ownStatus(forTab: session.tabID) == .error)
        #expect(failed.turnRecovery.autoContinueAt == nil)
        #expect(failed.turnRecovery.reason?.offersContinue == true)

        let resumed = makeSession(replacing: session, engine: engine)
        resumed.inherit(from: failed)
        #expect(due != nil)
        #expect(resumed.turnRecovery.autoContinueAt == due)
        #expect(engine.ownStatus(forTab: session.tabID) == .monitoring)
        resumed.turnRecovery.clear()
    }

    @Test func aMessageNoProcessTakesDoesNotReadAsWorking() {
        let engine = StatusEngine()
        let session = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: engine, quotaStore: QuotaStore())
        session.failToLaunch(reason: "claude: command not found")

        session.submit(text: "go")

        #expect(engine.ownStatus(forTab: session.tabID) == .error)
    }

    @Test func aCancelDuringARestartSettlesTheTab() {
        let engine = StatusEngine()
        let session = limited(engine)
        session.stop()
        engine.setStatus(.monitoring, taskID: session.taskID, tabID: session.tabID)

        makeSession(replacing: session, engine: engine).inherit(from: session)

        #expect(engine.ownStatus(forTab: session.tabID) == .awaitingReply)
    }

    @Test func stoppingSubagentsStopsTheContinue() {
        let engine = StatusEngine()
        let session = limited(engine)
        engine.setSubagentActivity(tabID: session.tabID, working: true)

        session.interrupt()

        #expect(session.turnRecovery.autoContinueAt == nil)
        #expect(engine.ownStatus(forTab: session.tabID) == .interrupted)
    }

    @Test func anExitDueToContinueReadsMonitoring() {
        let (session, status) = makeStatusSession()
        session.turnRecovery.autoContinuesStoppedReplies = { true }
        session.begin()
        session.submit(text: "go")
        session.handle(.result(completed()))
        session.submit(text: "again")

        session.debugExit(status: 1, errorLine: "boom")

        #expect(status() == .monitoring)
        session.turnRecovery.clear()
    }

    @Test func anErrorWithNothingScheduledStaysUntilDismissed() {
        let (session, status) = makeStatusSession()
        session.turnRecovery.autoContinuesStoppedReplies = { false }
        session.begin()
        session.submit(text: "go")
        session.handle(.result(completed()))
        session.submit(text: "again")

        session.debugExit(status: 1, errorLine: "boom")
        #expect(status() == .error)

        session.turnRecovery.dismiss()
        #expect(status() == .awaitingReply)
    }

    @Test func aContinuedTurnReportsToTheParentThatStartedIt() {
        let (session, _) = makeSession()
        var outcomes: [AgentTurnOutcome] = []
        session.onTurnFinished = { outcomes.append($0) }
        session.submitFromHost(blocks: [.text("framed")], origin: .fromParent(text: "Run the tests"))
        session.handle(.result(limitResult()))

        session.turnRecovery.continueNow()
        session.handle(.result(completed()))
        session.submit(text: "thanks")
        session.handle(.result(completed()))

        #expect(outcomes.map(\.isParentDriven) == [true, true, false])
    }

    @Test func aMessageInPlaceOfTheContinueDoesNotReportToTheParent() {
        let (session, _) = makeSession()
        var outcomes: [AgentTurnOutcome] = []
        session.onTurnFinished = { outcomes.append($0) }
        session.submitFromHost(blocks: [.text("framed")], origin: .fromParent(text: "Run the tests"))
        session.handle(.result(limitResult()))

        session.submit(text: "do something else")
        session.handle(.result(completed()))

        #expect(outcomes.map(\.isParentDriven) == [true, false])
    }

    @Test func aSessionWithNoChatShowsAndSchedulesNothing() {
        let (session, _) = makeSession()
        session.turnRecovery.isEnabled = false
        session.submit(text: "go")

        session.handle(.result(limitResult()))

        #expect(session.turnRecovery.reason == nil)
        #expect(session.turnRecovery.autoContinueTask == nil)
        #expect(session.lastError != nil)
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

    @Test func aRelaunchCarriesAPendingLimitContinueThroughTheClose() {
        let (session, _) = makeSession()
        session.submit(text: "go")
        session.handle(.result(limitResult()))
        let banner = session.turnRecovery.reason

        session.carryTurnRecoveryToRelaunch()
        session.stop()
        let resumed = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: StatusEngine(), quotaStore: QuotaStore())
        resumed.inherit(from: session)

        #expect(banner != nil)
        #expect(resumed.turnRecovery.reason == banner)
        #expect(resumed.turnRecovery.autoContinueTask != nil)
        resumed.turnRecovery.clear()
    }

    /// A resumed session reports `init` only on its first turn.
    private func resumedWithInheritedCountdown() -> HeadlessSession {
        let (session, _) = makeSession()
        session.submit(text: "go")
        session.handle(.result(limitResult()))
        _ = session.stopForRestart()
        let resumed = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: StatusEngine(), quotaStore: QuotaStore())
        resumed.debugLineSink = { _ in }
        resumed.inherit(from: session)
        return resumed
    }

    @Test func anIdleResumedProcessExitingKeepsAnInheritedCountdown() {
        let resumed = resumedWithInheritedCountdown()
        resumed.debugAnswerInitialize()

        resumed.debugExit(status: 0, errorLine: nil)

        #expect(resumed.turnRecovery.autoContinueTask != nil)
        resumed.turnRecovery.clear()
    }

    @Test func aResumedProcessThatNeverStartsDropsAnInheritedCountdown() {
        let resumed = resumedWithInheritedCountdown()

        resumed.debugExit(status: 1, errorLine: "error: unknown option '--bogus'")

        #expect(resumed.turnRecovery.autoContinueTask == nil)
    }

    @Test func aContinueNeverBecomesTheOpeningMessage() {
        let (session, _) = makeSession(rejected: false)
        session.submit(QueuedMessage(parts: [.user([.text(TurnRecovery.stoppedEarlyPrompt)])], isRecoveryContinue: true))
        #expect(session.openingMessage == nil)
        #expect(!session.hasUserSubmitted)

        session.handle(.result(completed()))
        session.submit(text: "go")

        #expect(session.openingMessage == "go")
        #expect(session.hasUserSubmitted)
    }

    private func completed() -> TurnResult {
        TurnResult(
            subtype: "success", isError: false, text: "Done.", totalCostUSD: nil, contextWindow: nil, inputTokens: nil,
            cacheReadInputTokens: nil, cacheCreationInputTokens: nil, outputTokens: nil, terminalReason: "completed"
        )
    }

    @Test func anExitMidTurnIsAnEarlyStopThatCoversTheError() {
        let (session, _) = makeSession(rejected: false)
        session.turnRecovery.autoContinuesStoppedReplies = { false }
        session.begin()
        session.submit(text: "go")
        session.handle(.result(completed()))
        session.submit(text: "again")

        session.debugExit(status: 1, errorLine: "boom")

        #expect(session.turnRecovery.reason == .stoppedEarly(.exitedMidTurn))
        #expect(session.turnRecovery.covers(error: session.lastError))
    }

    @Test func aLaunchThatDiesBeforeStartingIsNotAnEarlyStop() {
        let (session, _) = makeSession(rejected: false)
        session.turnRecovery.autoContinuesStoppedReplies = { false }
        session.submit(text: "go")

        session.debugExit(status: 1, errorLine: "error: unknown option '--bogus'")

        #expect(session.turnRecovery.reason == nil)
        #expect(session.lastError == "error: unknown option '--bogus'")
        #expect(!session.turnRecovery.covers(error: session.lastError))
    }

    @Test func aRestartCarriesTheBannerToTheNewSession() {
        let (session, _) = makeSession()
        session.submit(text: "go")
        session.handle(.result(limitResult()))
        let banner = session.turnRecovery.reason

        _ = session.stopForRestart()
        let resumed = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: StatusEngine(), quotaStore: QuotaStore())
        resumed.inherit(from: session)

        #expect(banner != nil)
        #expect(resumed.turnRecovery.reason == banner)
        #expect(resumed.turnRecovery.autoContinueTask != nil)
        #expect(session.turnRecovery.autoContinueTask == nil)
        resumed.turnRecovery.clear()
    }

    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_000_000)
    }

    /// A count of one, from an automatic continue on another recovery.
    private func countOneAutoContinue(into session: HeadlessSession) async {
        let clock = Clock()
        let counted = TurnRecovery(
            now: { clock.now },
            sleep: { clock.now = clock.now.addingTimeInterval(Double($0.components.seconds)) }
        )
        counted.autoContinuesStoppedReplies = { true }
        counted.show(.stoppedEarly(.maxTokens), error: nil)
        await counted.autoContinueTask?.value
        session.turnRecovery.inherit(from: counted)
    }

    @Test func aQueuedContinueKeepsTheCountWhenItsTurnStarts() async {
        let (session, _) = makeSession(rejected: false)
        session.turnRecovery.autoContinuesStoppedReplies = { false }
        session.queuedMessageDelivery = { .endOfTurn }
        session.submit(text: "go")
        await countOneAutoContinue(into: session)

        session.submit(QueuedMessage(parts: [.user([.text(TurnRecovery.stoppedEarlyPrompt)])], isRecoveryContinue: true))
        session.handle(.result(completed()))

        #expect(session.isWorking)
        #expect(session.turnRecovery.consecutiveAutoContinues == 1)
    }

    @Test func aQueuedMessageFromTheUserResetsTheCount() async {
        let (session, _) = makeSession(rejected: false)
        session.turnRecovery.autoContinuesStoppedReplies = { false }
        session.queuedMessageDelivery = { .endOfTurn }
        session.submit(text: "go")
        await countOneAutoContinue(into: session)

        session.submit(text: "and then this")
        session.handle(.result(completed()))

        #expect(session.isWorking)
        #expect(session.turnRecovery.consecutiveAutoContinues == 0)
    }

    @Test func anExitAfterAnInterruptShowsNoRecovery() {
        let (session, _) = makeSession(rejected: false)
        session.turnRecovery.autoContinuesStoppedReplies = { false }
        session.submit(text: "go")
        session.interrupt()

        session.debugExit(status: 1, errorLine: nil)

        #expect(session.turnRecovery.reason == nil)
    }

    @Test func aContinueThatCannotBeSentStaysMarkedInTheQueue() {
        let session = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: StatusEngine(), quotaStore: QuotaStore())

        session.submit(QueuedMessage(parts: [.user([.text(TurnRecovery.stoppedEarlyPrompt)])], isRecoveryContinue: true))

        #expect(!session.isWorking)
        #expect(session.queue.count == 1)
        #expect(session.queue.first?.isRecoveryContinue == true)
    }

    @Test func anOutputLimitOffersResumeWithItsOwnPrompt() {
        let (session, userTurns) = makeSession(rejected: false)
        session.turnRecovery.autoContinuesStoppedReplies = { false }
        session.submit(text: "go")
        session.handle(.result(TurnResult(
            subtype: "success", isError: false, text: "Half a reply", totalCostUSD: nil, contextWindow: nil,
            inputTokens: nil, cacheReadInputTokens: nil, cacheCreationInputTokens: nil, outputTokens: nil,
            stopReason: "max_tokens", terminalReason: "completed"
        )))
        #expect(session.turnRecovery.reason == .stoppedEarly(.maxTokens))

        session.turnRecovery.continueNow()

        #expect(userTurns().last?.contains("Your previous reply stopped before it finished.") == true)
        #expect(session.isWorking)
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
        #expect(TurnRecoveryText.duration((26 * 60 + 5) * 60) == "1d 2h")
    }

    /// 9 AM today, so a short wait stays on the same day.
    private let morning = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date(timeIntervalSince1970: 1_000_000))!

    private func time(_ date: Date) -> String {
        date.formatted(.dateTime.hour().minute())
    }

    @Test func titleNamesTheWindow() {
        #expect(TurnRecoveryText.usageLimitTitle(limit: "5-hour limit") == "5-hour limit reached")
        #expect(TurnRecoveryText.usageLimitTitle(limit: "weekly limit") == "Weekly limit reached")
        #expect(TurnRecoveryText.usageLimitTitle(limit: nil) == "Usage limit reached")
    }

    @Test func statusNamesTheResetAndTheWait() {
        let reset = morning.addingTimeInterval(83 * 60)
        #expect(TurnRecoveryText.usageLimitStatus(continuesAt: reset, now: morning) == "Continues at \(time(reset)), in 1h 23m")
        #expect(TurnRecoveryText.usageLimitStatus(continuesAt: morning, now: morning) == "Continuing…")
    }

    @Test func aLimitWithNothingScheduledStillNamesItsReset() {
        let reset = morning.addingTimeInterval(83 * 60)
        #expect(TurnRecoveryText.resetStatus(resetsAt: reset, now: morning) == "Resets at \(time(reset))")
        #expect(TurnRecoveryText.resetStatus(resetsAt: morning, now: morning) == "The limit has reset.")
        #expect(TurnRecoveryText.resetStatus(resetsAt: nil, now: morning).contains("unknown"))
    }

    @Test func aCancelledLimitReadsAsResetOnlyOnceItHas() {
        let reset = morning.addingTimeInterval(83 * 60)
        let readings = TurnRecoveryText.resetStatusDates(resetsAt: reset, now: morning)
            .map { TurnRecoveryText.resetStatus(resetsAt: reset, now: $0) }
        #expect(readings == ["Resets at \(time(reset))", "The limit has reset."])
        #expect(TurnRecoveryText.resetStatusDates(resetsAt: morning, now: reset) == [reset])
    }

    @Test func nowNamesOnlyAContinueThatWouldHappenAnyway() {
        #expect(TurnRecoveryText.continueLabel(isScheduled: true) == "Continue now")
        #expect(TurnRecoveryText.continueLabel(isScheduled: false) == "Continue")
    }

    @Test func theLastMinuteCountsSeconds() {
        let reset = morning.addingTimeInterval(45)
        #expect(TurnRecoveryText.usageLimitStatus(continuesAt: reset, now: morning) == "Continues at \(time(reset)), in 45s")
    }

    @Test func aResetOnAnotherDayNamesTheWeekday() {
        let reset = morning.addingTimeInterval((26 * 60 + 5) * 60)
        let weekday = reset.formatted(.dateTime.weekday(.abbreviated))
        #expect(TurnRecoveryText.usageLimitStatus(continuesAt: reset, now: morning) == "Continues \(weekday) at \(time(reset)), in 1d 2h")
    }

    @Test func controlValueDescribesTheState() {
        let resets = Date(timeIntervalSince1970: 1_797_335_400)
        #expect(TurnRecoveryText.controlValue(.usageLimit(rateLimitType: nil, resetsAt: resets), autoContinueAt: resets.addingTimeInterval(5))
            == "usage-limit resets=1797335400 auto-continue=1797335405")
        #expect(TurnRecoveryText.controlValue(.usageLimit(rateLimitType: nil, resetsAt: nil), autoContinueAt: nil)
            == "usage-limit resets=unknown")
        #expect(TurnRecoveryText.controlValue(.classifierAbort, autoContinueAt: nil) == "classifier-abort")
    }

    @Test func anEarlyStopNamesItsCauseUnlessTheErrorDoes() {
        #expect(TurnRecoveryText.stoppedEarlyTitle(cause: .maxTokens, hasDetail: true) == "Reply stopped early · output limit")
        #expect(TurnRecoveryText.stoppedEarlyTitle(cause: .apiError(status: 529), hasDetail: false) == "Reply stopped early · API error 529")
        #expect(TurnRecoveryText.stoppedEarlyTitle(cause: .apiError(status: 529), hasDetail: true) == "Reply stopped early")
        #expect(TurnRecoveryText.stoppedEarlyTitle(cause: .exitedMidTurn, hasDetail: true) == "Reply stopped early")
    }

    @Test func anEarlyStopCountsDownToItsResume() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        #expect(TurnRecoveryText.stoppedEarlyStatus(continuesAt: now.addingTimeInterval(3), now: now) == "Continues in 3s")
        #expect(TurnRecoveryText.stoppedEarlyStatus(continuesAt: now, now: now) == "Continuing…")
    }

    @Test func anEarlyStopsControlValueNamesItsCause() {
        let at = Date(timeIntervalSince1970: 1_797_335_400)
        #expect(TurnRecoveryText.controlValue(.stoppedEarly(.maxTokens), autoContinueAt: nil) == "stopped-early cause=max-tokens")
        #expect(TurnRecoveryText.controlValue(.stoppedEarly(.apiError(status: 529)), autoContinueAt: at)
            == "stopped-early cause=api-error-529 auto-continue=1797335400")
        #expect(TurnRecoveryText.controlValue(.stoppedEarly(.cutOffByRelaunch), autoContinueAt: nil)
            == "stopped-early cause=cut-off-by-relaunch")
    }

    /// What the countdown reads at each of the schedule's ticks, from
    /// `start` seconds before the target: the wait, or `now` once it is over.
    private func readings(from start: TimeInterval) -> [String] {
        let target = Date(timeIntervalSince1970: 1_000_000)
        var entries = CountdownSchedule.Entries(upcoming: target.addingTimeInterval(-start), target: target)
        var readings: [String] = []
        while let tick = entries.next(), readings.count < 400 {
            let status = TurnRecoveryText.stoppedEarlyStatus(continuesAt: target, now: tick)
            readings.append(status == "Continuing…" ? "now" : String(status.split(separator: " ").last ?? ""))
        }
        return readings
    }

    private let lastMinute = (1...59).reversed().map { "\($0)s" } + ["now"]

    @Test func theScheduleTicksOnEachMinuteThenEachSecond() {
        #expect(readings(from: 300.3) == ["5m", "5m", "4m", "3m", "2m", "1m"] + lastMinute)
        #expect(readings(from: 120.25) == ["2m", "2m", "1m"] + lastMinute)
        #expect(readings(from: 60.25) == ["1m", "1m"] + lastMinute)
        #expect(readings(from: 45.3) == ["45s"] + lastMinute.suffix(46))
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

    @Test func theEarlyStopPromptIsAContinueToo() {
        let kind = InjectedContent.classify(text: InjectedContent.stoppedEarlyContinuePrompt, isMeta: false)
        #expect(kind == .limitContinue)
        #expect(kind.markerLabel == "Continue")
    }

    @Test func otherTextMentioningContinueStaysTheUsers() {
        #expect(InjectedContent.classify(text: "continue", isMeta: false) == .userMessage)
        #expect(InjectedContent.classify(text: "You can continue now.", isMeta: false) == .userMessage)
        #expect(InjectedContent.classify(text: "Your previous reply stopped before it finished.", isMeta: false) == .userMessage)
    }

    @Test func onlyAFailedCallWhoseResultOpensWithTheRefusalIsBlocked() {
        let refusal = "Permission for this action was denied by the Claude Code auto mode classifier. Reason: force-push"
        #expect(AutoModeDenial.blocks(result: refusal, isError: true))
        #expect(AutoModeDenial.blocks(result: "<tool_use_error>\(refusal)</tool_use_error>", isError: true))
        // A Read of a file that quotes the refusal.
        #expect(!AutoModeDenial.blocks(result: "   12\t\(refusal)", isError: false))
        #expect(!AutoModeDenial.blocks(result: refusal, isError: false))
        #expect(!AutoModeDenial.blocks(result: "Command failed. Log said: \(refusal)", isError: true))
    }

    @Test func aClassifierDenialIsRecognizedFromItsResult() {
        #expect(AutoModeDenial.matches(
            "Permission for this action was denied by the Claude Code auto mode classifier. Reason: force-push to main"
        ))
        #expect(!AutoModeDenial.matches("Permission for this action has been denied. Reason: deny rule"))
        #expect(!AutoModeDenial.matches(nil))
    }
}

private extension HeadlessSession {
    /// Feeds the CLI's `init`, which is what makes an exit a turn cut off
    /// rather than a chat that never started.
    func begin() {
        handle(.initialized(SessionInit(
            sessionID: "s1", cwd: nil, model: nil, permissionMode: nil, tools: [], slashCommands: []
        )))
    }
}
