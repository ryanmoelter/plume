import Testing
import Foundation
@testable import Plume

/// Holding a finished subagent among the live rows for its linger, then
/// letting it settle into the completed section — including across the view
/// being unmounted, which is what selecting another task does.
///
/// Only a finish the tracker watched happen earns a linger, so most of these
/// read the tab once with the subagent still working. The pre-completed case
/// has its own section at the end.
@MainActor
struct SubagentCompletionTrackerTests {
    private let tab = UUID()

    private func subagent(_ id: String, _ status: TaskStatus) -> SubagentTranscript {
        SubagentTranscript(id: id, transcript: Transcript(), modifiedAt: nil, descriptor: nil, status: status)
    }

    /// The first read of a tab, with everything still running.
    private func startWorking(_ tracker: SubagentCompletionTracker, _ ids: String..., tabID: UUID) {
        tracker.observe(ids.map { subagent($0, .working) }, tabID: tabID)
    }

    @Test func nativeAndPlumeReadsKeepEachOthersBadges() {
        let tracker = SubagentCompletionTracker(linger: .neverInATest)

        tracker.observe([subagent("native", .working)], tabID: tab, source: .native)
        tracker.observe([subagent("plume", .working)], tabID: tab, source: .plume)
        tracker.observe([subagent("native", .working)], tabID: tab, source: .native)

        #expect(tracker.visibleBadges(forTab: tab).map(\.id.subagentID) == ["native", "plume"])
    }

    /// The Plume source reading the tab first must not turn the native
    /// source's first read of finished history into fresh lingers.
    @Test func eachSourceTreatsItsOwnFirstReadAsHistory() {
        let tracker = SubagentCompletionTracker(linger: .neverInATest)
        tracker.observe([], tabID: tab, source: .plume)

        tracker.observe([subagent("old", .done)], tabID: tab, source: .native)

        #expect(tracker.visibleBadges(forTab: tab).isEmpty)
    }

    @Test func aWorkingSubagentNeverSettles() {
        let tracker = SubagentCompletionTracker(linger: .zero)
        let working = subagent("a1", .working)

        tracker.observe([working], tabID: tab)

        #expect(!tracker.hasSettled(working, tabID: tab))
    }

    @Test func aFinishedSubagentStaysLiveForItsLinger() {
        let tracker = SubagentCompletionTracker(linger: .neverInATest)
        let done = subagent("a1", .done)
        startWorking(tracker, "a1", tabID: tab)

        tracker.observe([done], tabID: tab)

        #expect(!tracker.hasSettled(done, tabID: tab))
    }

    @Test func aFinishedSubagentSettlesOnceTheLingerElapses() async throws {
        let tracker = SubagentCompletionTracker(linger: .milliseconds(20))
        let done = subagent("a1", .done)
        startWorking(tracker, "a1", tabID: tab)

        tracker.observe([done], tabID: tab)
        try await Task.sleep(for: .milliseconds(80))

        #expect(tracker.hasSettled(done, tabID: tab))
    }

    /// A failure is finished too, so it folds away like a success.
    @Test func aFailedSubagentSettlesAsWell() async throws {
        let tracker = SubagentCompletionTracker(linger: .milliseconds(20))
        let failed = subagent("a1", .error)
        startWorking(tracker, "a1", tabID: tab)

        tracker.observe([failed], tabID: tab)
        try await Task.sleep(for: .milliseconds(80))

        #expect(tracker.hasSettled(failed, tabID: tab))
    }

    /// So is one the user killed.
    @Test func anInterruptedSubagentSettlesAsWell() async throws {
        let tracker = SubagentCompletionTracker(linger: .milliseconds(20))
        let interrupted = subagent("a1", .interrupted)
        startWorking(tracker, "a1", tabID: tab)

        tracker.observe([interrupted], tabID: tab)
        try await Task.sleep(for: .milliseconds(80))

        #expect(tracker.hasSettled(interrupted, tabID: tab))
    }

    /// The clock starts when Plume first sees the subagent finish, so
    /// re-observing an already-settled one does not restart its linger.
    @Test func reobservingDoesNotRestartTheLinger() async throws {
        let tracker = SubagentCompletionTracker(linger: .milliseconds(20))
        let done = subagent("a1", .done)
        startWorking(tracker, "a1", tabID: tab)

        tracker.observe([done], tabID: tab)
        try await Task.sleep(for: .milliseconds(80))
        tracker.observe([done], tabID: tab)

        #expect(tracker.hasSettled(done, tabID: tab))
    }

    /// A subagent that goes back to work rejoins the live rows and earns a
    /// fresh linger when it finishes again.
    @Test func returningToWorkClearsTheCompletion() async throws {
        let tracker = SubagentCompletionTracker(linger: .milliseconds(20))
        let done = subagent("a1", .done)
        startWorking(tracker, "a1", tabID: tab)

        tracker.observe([done], tabID: tab)
        try await Task.sleep(for: .milliseconds(80))
        tracker.observe([subagent("a1", .working)], tabID: tab)

        #expect(!tracker.hasSettled(done, tabID: tab))

        tracker.observe([done], tabID: tab)
        #expect(!tracker.hasSettled(done, tabID: tab))
    }

    /// The bug this store exists to fix: selecting another task unmounts the
    /// chat, so a view that owned the tracker forgot when the row finished and
    /// restarted its countdown on the way back. A lookup from a fresh view has
    /// to find the linger already part-elapsed.
    @Test func aLingerSurvivesTheViewThatStartedIt() async throws {
        // Long enough that no scheduling delay can elapse it mid-test; the
        // point is that re-observing does not reset the clock, not the timing.
        let tracker = SubagentCompletionTracker(linger: .neverInATest)
        let done = subagent("a1", .done)
        startWorking(tracker, "a1", tabID: tab)

        tracker.observe([done], tabID: tab)
        let started = tracker.completionInstant(forSubagentID: "a1", tabID: tab)

        // Coming back to the task re-observes from scratch.
        tracker.observe([done], tabID: tab)

        #expect(tracker.completionInstant(forSubagentID: "a1", tabID: tab) == started)
        #expect(!tracker.hasSettled(done, tabID: tab))
    }

    /// The timer has to live in the store too, so a row whose linger elapsed
    /// while the task was off screen has already settled on return.
    @Test func aLingerElapsesWhileNoViewIsMounted() async throws {
        let tracker = SubagentCompletionTracker(linger: .milliseconds(20))
        let done = subagent("a1", .done)
        startWorking(tracker, "a1", tabID: tab)

        tracker.observe([done], tabID: tab)
        try await Task.sleep(for: .milliseconds(80))

        #expect(tracker.hasSettled(done, tabID: tab))
    }

    /// Two tabs can run subagents that share an id, so one tab's linger must
    /// not answer for the other's.
    @Test func lingersAreKeptPerTab() async throws {
        let tracker = SubagentCompletionTracker(linger: .milliseconds(20))
        let done = subagent("a1", .done)
        let other = UUID()
        startWorking(tracker, "a1", tabID: tab)
        startWorking(tracker, "a1", tabID: other)

        tracker.observe([done], tabID: tab)
        try await Task.sleep(for: .milliseconds(80))

        #expect(tracker.hasSettled(done, tabID: tab))
        #expect(!tracker.hasSettled(done, tabID: other))
    }

    @Test func closingATabForgetsItsRows() async throws {
        let tracker = SubagentCompletionTracker(linger: .milliseconds(20))
        let done = subagent("a1", .done)
        let other = UUID()
        startWorking(tracker, "a1", tabID: tab)
        startWorking(tracker, "a1", tabID: other)

        tracker.observe([done], tabID: tab)
        tracker.observe([done], tabID: other)
        try await Task.sleep(for: .milliseconds(80))

        tracker.forget(tabID: tab)

        #expect(!tracker.hasSettled(done, tabID: tab))
        #expect(tracker.hasSettled(done, tabID: other))
    }

    /// A subagent waiting on a person is not finished — it needs to stay
    /// visible rather than fold away.
    @Test func aSubagentNeedingInputNeverSettles() async throws {
        let tracker = SubagentCompletionTracker(linger: .milliseconds(20))
        let waiting = subagent("a1", .permissionNeeded)
        startWorking(tracker, "a1", tabID: tab)

        tracker.observe([waiting], tabID: tab)
        try await Task.sleep(for: .milliseconds(80))

        #expect(!tracker.hasSettled(waiting, tabID: tab))
    }

    // MARK: - Pre-completed

    /// Resuming a conversation observes every finished subagent in the same
    /// instant, so they belong in the completed section from the start rather
    /// than filling the live list with work that ended days ago.
    @Test func aSubagentAlreadyFinishedOnTheFirstReadIsSettledAtOnce() {
        let tracker = SubagentCompletionTracker(linger: .neverInATest)
        let done = subagent("a1", .done)

        tracker.observe([done], tabID: tab)

        #expect(tracker.hasSettled(done, tabID: tab))
        #expect(tracker.completionInstant(forSubagentID: "a1", tabID: tab) == nil)
    }

    /// The first read is per tab and lives in the shared store, so coming back
    /// to a task does not count as one — a row mid-linger keeps its linger.
    @Test func remountingIsNotAFirstRead() {
        let tracker = SubagentCompletionTracker(linger: .neverInATest)
        let done = subagent("a1", .done)
        startWorking(tracker, "a1", tabID: tab)
        tracker.observe([done], tabID: tab)

        tracker.observe([done], tabID: tab)

        #expect(!tracker.hasSettled(done, tabID: tab))
    }

    /// A subagent still working on the first read earns the full linger when
    /// it finishes, which is the whole point of the distinction.
    @Test func aSubagentStillWorkingOnTheFirstReadStillLingers() {
        let tracker = SubagentCompletionTracker(linger: .neverInATest)
        let done = subagent("a1", .done)

        tracker.observe([subagent("a1", .working), subagent("a2", .done)], tabID: tab)
        tracker.observe([done, subagent("a2", .done)], tabID: tab)

        #expect(!tracker.hasSettled(done, tabID: tab))
        #expect(tracker.hasSettled(subagent("a2", .done), tabID: tab))
    }

    /// A resumed agent that goes back to work loses its pre-completion, and
    /// finishing again is then a transition worth watching land.
    @Test func aPreCompletedSubagentThatResumesEarnsALinger() {
        let tracker = SubagentCompletionTracker(linger: .neverInATest)
        let done = subagent("a1", .done)

        tracker.observe([done], tabID: tab)
        tracker.observe([subagent("a1", .working)], tabID: tab)
        #expect(!tracker.hasSettled(done, tabID: tab))

        tracker.observe([done], tabID: tab)
        #expect(!tracker.hasSettled(done, tabID: tab))
        #expect(tracker.completionInstant(forSubagentID: "a1", tabID: tab) != nil)
    }
}

/// A transcript move re-reads the tab with its subagents briefly missing. A
/// subagent that had finished before the move must stay settled when it
/// reappears, not start a linger as if it had just finished.
@MainActor
struct SubagentCompletionAcrossAMoveTests {
    private let tab = UUID()

    private func subagent(_ id: String, _ status: TaskStatus) -> SubagentTranscript {
        SubagentTranscript(id: id, transcript: Transcript(), modifiedAt: nil, descriptor: nil, status: status)
    }

    @Test func aPreCompletedSubagentMissingFromOneReadStaysSettled() {
        let tracker = SubagentCompletionTracker(linger: .neverInATest)
        let done = subagent("a1", .done)

        tracker.observe([done], tabID: tab)
        #expect(tracker.hasSettled(done, tabID: tab))

        tracker.observe([], tabID: tab)
        tracker.observe([done], tabID: tab)

        #expect(tracker.hasSettled(done, tabID: tab))
        #expect(tracker.completionInstant(forSubagentID: "a1", tabID: tab) == nil)
    }
}

/// The sidebar shows a task's live subagents using the same tracker the chat
/// does. Neither view observes — `TranscriptStore` does — so a subagent folds
/// away in both places at the same moment, whether or not either is mounted.
@MainActor
struct SidebarSubagentVisibilityTests {
    private let tab = UUID()

    private func subagent(_ id: String, _ status: TaskStatus) -> SubagentTranscript {
        SubagentTranscript(id: id, transcript: Transcript(), modifiedAt: nil, descriptor: nil, status: status)
    }

    /// Reading alone never promotes anything, so a view that renders before
    /// the store has observed cannot settle a row behind its back.
    @Test func readingAloneDoesNotSettleASubagent() {
        let tracker = SubagentCompletionTracker(linger: .zero)
        let done = subagent("a1", .done)

        #expect(!tracker.hasSettled(done, tabID: tab))
        #expect(tracker.completionInstant(forSubagentID: "a1", tabID: tab) == nil)
    }

    /// The sidebar and the chat ask the same question of the same tracker, so
    /// one cannot show a subagent the other has folded away.
    @Test func bothViewsAgreeOnWhatIsVisible() {
        let tracker = SubagentCompletionTracker(linger: .zero)
        let working = subagent("a1", .working)
        tracker.observe([working], tabID: tab)
        #expect(!tracker.hasSettled(working, tabID: tab))
        #expect(tracker.visibleBadges(forTab: tab).map(\.id.subagentID) == ["a1"])

        let done = subagent("a1", .done)
        tracker.observe([done], tabID: tab)

        #expect(tracker.hasSettled(done, tabID: tab))
        #expect(tracker.visibleBadges(forTab: tab).isEmpty)
    }
}
