import Testing
import Foundation
@testable import Plume

/// A newly mentioned issue lingers among the working issues, then settles
/// into the Mentioned section. An issue already mentioned on a task's first
/// observation settles at once.
@MainActor
struct LinearMentionTrackerTests {
    private let task = UUID()

    private func settles(_ tracker: LinearMentionTracker, _ identifier: String) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !tracker.hasSettled(identifier, tabID: task) {
            try #require(ContinuousClock.now < deadline, "linger never elapsed")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func theFirstObservationPreSettlesWhatIsAlreadyMentioned() {
        let tracker = LinearMentionTracker(linger: .neverInATest)

        tracker.observe(mentioned: ["PLUME-1"], tabID: task)

        #expect(tracker.hasSettled("PLUME-1", tabID: task))
    }

    @Test func aLaterMentionIsUnsettledThenSettlesAfterTheLinger() async throws {
        let tracker = LinearMentionTracker(linger: .milliseconds(50))
        tracker.observe(mentioned: [], tabID: task)

        tracker.observe(mentioned: ["PLUME-2"], tabID: task)
        #expect(!tracker.hasSettled("PLUME-2", tabID: task))

        try await settles(tracker, "PLUME-2")
    }

    @Test func anIssueThatLeavesAndReturnsGetsAFreshLinger() async throws {
        let tracker = LinearMentionTracker(linger: .milliseconds(50))
        tracker.observe(mentioned: [], tabID: task)
        tracker.observe(mentioned: ["PLUME-2"], tabID: task)
        try await settles(tracker, "PLUME-2")

        tracker.observe(mentioned: [], tabID: task)
        tracker.observe(mentioned: ["PLUME-2"], tabID: task)

        #expect(!tracker.hasSettled("PLUME-2", tabID: task))
    }

    @Test func aPreSettledIssueThatLeavesAndReturnsLingers() {
        let tracker = LinearMentionTracker(linger: .neverInATest)
        tracker.observe(mentioned: ["PLUME-1"], tabID: task)

        tracker.observe(mentioned: [], tabID: task)
        tracker.observe(mentioned: ["PLUME-1"], tabID: task)

        #expect(!tracker.hasSettled("PLUME-1", tabID: task))
    }

    @Test func forgettingATaskResetsItsFirstObservation() {
        let tracker = LinearMentionTracker(linger: .neverInATest)
        tracker.observe(mentioned: [], tabID: task)
        tracker.observe(mentioned: ["PLUME-2"], tabID: task)
        #expect(!tracker.hasSettled("PLUME-2", tabID: task))

        tracker.forget(tabID: task)
        tracker.observe(mentioned: ["PLUME-2"], tabID: task)
        tracker.observe(mentioned: ["PLUME-2", "PLUME-3"], tabID: task)

        #expect(tracker.hasSettled("PLUME-2", tabID: task))
        #expect(!tracker.hasSettled("PLUME-3", tabID: task))
    }

    @Test func tasksAreTrackedIndependently() {
        let tracker = LinearMentionTracker(linger: .neverInATest)
        let other = UUID()
        tracker.observe(mentioned: [], tabID: task)
        tracker.observe(mentioned: ["PLUME-2"], tabID: task)

        tracker.observe(mentioned: ["PLUME-2"], tabID: other)

        #expect(!tracker.hasSettled("PLUME-2", tabID: task))
        #expect(tracker.hasSettled("PLUME-2", tabID: other))
    }

    @Test func settleEndsTheLingerAtOnce() {
        let tracker = LinearMentionTracker(linger: .neverInATest)
        tracker.observe(mentioned: [], tabID: task)
        tracker.observe(mentioned: ["PLUME-2"], tabID: task)
        #expect(!tracker.hasSettled("PLUME-2", tabID: task))

        tracker.settle("PLUME-2", tabID: task)

        #expect(tracker.hasSettled("PLUME-2", tabID: task))
        tracker.observe(mentioned: ["PLUME-2"], tabID: task)
        #expect(tracker.hasSettled("PLUME-2", tabID: task))
    }

    @Test func aSettledIssueThatLeavesAndReturnsLingersAgain() {
        let tracker = LinearMentionTracker(linger: .neverInATest)
        tracker.observe(mentioned: [], tabID: task)
        tracker.observe(mentioned: ["PLUME-2"], tabID: task)
        tracker.settle("PLUME-2", tabID: task)

        tracker.observe(mentioned: [], tabID: task)
        tracker.observe(mentioned: ["PLUME-2"], tabID: task)

        #expect(!tracker.hasSettled("PLUME-2", tabID: task))
    }

    @Test func aTaskNeverObservedReadsAsSettled() {
        let tracker = LinearMentionTracker(linger: .neverInATest)
        #expect(tracker.hasSettled("PLUME-1", tabID: task))
    }
}
