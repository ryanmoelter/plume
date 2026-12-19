import Foundation
import SwiftUI
import Testing
@testable import Plume

@MainActor
struct ElapsedTimeTests {
    @Test(arguments: [
        (0.0, "0s"),
        (1.4, "1s"),
        (59.0, "59s"),
        (60.0, "1m"),
        (3599.0, "59m"),
        (3600.0, "1h"),
        (5400.0, "1h 30m"),
    ])
    func readsCoarsely(elapsed: TimeInterval, expected: String) {
        #expect(ElapsedTime.formatted(elapsed) == expected)
    }

    /// A turn's duration counts whole seconds the way its live clock does,
    /// so the label never reads a second past the clock's last tick.
    @Test(arguments: [0.0, 0.4, 21.0, 22.7, 59.9])
    func theDurationMatchesTheClocksLastTick(elapsed: TimeInterval) {
        let lastTick = ElapsedTime.formatted(elapsed.rounded(.down))
        #expect(ElapsedTime.formatted(elapsed) == lastTick)
        #expect(ChatTurnCollapse.formatted(elapsed) == lastTick)
    }

    /// A tick computed as a whole second from the start can land a hair
    /// short of it.
    @Test func aTickAHairShortOfASecondReadsThatSecond() {
        #expect(ElapsedTime.formatted(22 - 1e-9) == "22s")
    }

    /// A clock that has not started yet must not count backwards.
    @Test func negativeElapsedReadsAsZero() {
        #expect(ElapsedTime.formatted(-5) == "0s")
    }

    /// Once the text only changes by the minute, so should the redraw.
    @Test func theTickSlowsOnceSecondsStopShowing() {
        #expect(ElapsedTime.tickInterval(for: 10) == 1)
        #expect(ElapsedTime.tickInterval(for: 120) == 60)
    }
}

@MainActor
struct ElapsedLabelChangeTests {
    private let start = Date(timeIntervalSinceReferenceDate: 0)

    @Test func ticksEverySecondInTheFirstMinute() {
        #expect(ElapsedTime.nextLabelChange(since: start, after: start) == start.addingTimeInterval(1))
        #expect(ElapsedTime.nextLabelChange(since: start, after: start.addingTimeInterval(12.4)) == start.addingTimeInterval(13))
        #expect(ElapsedTime.nextLabelChange(since: start, after: start.addingTimeInterval(58.5)) == start.addingTimeInterval(59))
    }

    @Test func ticksOnTheMinuteAfterward() {
        #expect(ElapsedTime.nextLabelChange(since: start, after: start.addingTimeInterval(59)) == start.addingTimeInterval(60))
        #expect(ElapsedTime.nextLabelChange(since: start, after: start.addingTimeInterval(60)) == start.addingTimeInterval(120))
        #expect(ElapsedTime.nextLabelChange(since: start, after: start.addingTimeInterval(95)) == start.addingTimeInterval(120))
    }
}

@MainActor
struct ElapsedScheduleTests {
    /// The schedule has to slow down as the clock ages. A fixed-rate
    /// `.periodic` would keep a label that started young redrawing every
    /// second forever.
    @Test func theRateDropsOnceTheTextStopsCountingSeconds() {
        let since = Date(timeIntervalSinceReferenceDate: 0)
        let schedule = ElapsedSchedule(since: since)

        var entries = schedule.entries(from: since, mode: .normal)
        let early = (0..<3).compactMap { _ in entries.next() }
        #expect(early[1].timeIntervalSince(early[0]) == 1)

        var later = schedule.entries(from: since.addingTimeInterval(600), mode: .normal)
        let aged = (0..<3).compactMap { _ in later.next() }
        #expect(aged[1].timeIntervalSince(aged[0]) == 60)
    }

    /// The working word changes on its own schedule, so its view needs a tick
    /// even once the elapsed figure has gone quiet.
    @Test func aCeilingKeepsAnAgedScheduleTicking() {
        let since = Date(timeIntervalSinceReferenceDate: 0)
        let schedule = ElapsedSchedule(since: since, maximumInterval: WorkingVerb.slotDuration)

        var later = schedule.entries(from: since.addingTimeInterval(600), mode: .normal)
        let aged = (0..<3).compactMap { _ in later.next() }
        #expect(aged[1].timeIntervalSince(aged[0]) == WorkingVerb.slotDuration)
    }

    /// The ceiling only ever shortens a gap: a young clock still counts
    /// seconds rather than being slowed to the ceiling.
    @Test func aCeilingNeverSlowsAYoungSchedule() {
        let since = Date(timeIntervalSinceReferenceDate: 0)
        let schedule = ElapsedSchedule(since: since, maximumInterval: WorkingVerb.slotDuration)

        var entries = schedule.entries(from: since, mode: .normal)
        let early = (0..<3).compactMap { _ in entries.next() }
        #expect(early[1].timeIntervalSince(early[0]) == 1)
    }

    @Test func entriesAlwaysMoveForward() {
        let since = Date(timeIntervalSinceReferenceDate: 0)
        var entries = ElapsedSchedule(since: since).entries(from: since, mode: .normal)
        let dates = (0..<120).compactMap { _ in entries.next() }

        #expect(dates == dates.sorted())
        #expect(Set(dates).count == dates.count)
    }
}

@MainActor
struct WorkingVerbTests {
    @Test func everyVerbIsAPresentParticiple() {
        #expect(!WorkingVerb.all.isEmpty)
        for verb in WorkingVerb.all {
            #expect(verb.hasSuffix("ing") || verb.hasSuffix("in'"), "\(verb)")
        }
    }

    @Test func aFixedInstantAlwaysPicksTheSameVerb() {
        let started = Date()
        #expect(
            WorkingVerb.forTurn(startedAt: started, elapsed: 12) ==
                WorkingVerb.forTurn(startedAt: started, elapsed: 12)
        )
    }

    /// The verb comes from the start time, so turns starting at different
    /// moments do not all say the same thing.
    @Test func differentTurnsGetDifferentVerbs() {
        let base = Date(timeIntervalSinceReferenceDate: 0)
        let verbs = (0..<40).map {
            WorkingVerb.forTurn(startedAt: base.addingTimeInterval(Double($0)), elapsed: 0)
        }
        #expect(Set(verbs).count > 1)
    }

    @Test func aDateBeforeTheReferenceEpochStillPicksAVerb() {
        let ancient = Date(timeIntervalSinceReferenceDate: -1_000_000)
        #expect(WorkingVerb.all.contains(WorkingVerb.forTurn(startedAt: ancient, elapsed: 0)))
    }

    /// Within one 30s slot the word must hold, so the caption doesn't flicker
    /// between renders that land moments apart.
    @Test func theVerbHoldsWithinASlot() {
        let started = Date(timeIntervalSinceReferenceDate: 0)
        let first = WorkingVerb.forTurn(startedAt: started, elapsed: 5)
        let later = WorkingVerb.forTurn(startedAt: started, elapsed: 29.9)
        #expect(first == later)
    }

    /// The word changes once elapsed time crosses into the next ~30s slot.
    @Test func theVerbChangesAfterASlot() {
        let started = Date(timeIntervalSinceReferenceDate: 0)
        let changed = (1..<40).contains { seconds in
            WorkingVerb.forTurn(startedAt: started, elapsed: TimeInterval(seconds) * WorkingVerb.slotDuration) !=
                WorkingVerb.forTurn(startedAt: started, elapsed: 0)
        }
        #expect(changed)
    }

    /// Successive slots must never repeat the same word back-to-back, even
    /// when the underlying hash would otherwise collide.
    @Test func consecutiveSlotsNeverRepeat() {
        for seed in stride(from: 0, to: 2000, by: 37) {
            let started = Date(timeIntervalSinceReferenceDate: TimeInterval(seed))
            var previous: String?
            for slot in 0..<20 {
                let word = WorkingVerb.forTurn(startedAt: started, elapsed: TimeInterval(slot) * WorkingVerb.slotDuration)
                if let previous {
                    #expect(word != previous, "slot \(slot) repeated \(word) for seed \(seed)")
                }
                previous = word
            }
        }
    }

    /// Same (startedAt, now) pair must always resolve to the same word,
    /// independent of how many times it is queried.
    @Test func stableForAFixedStartAndNow() {
        let started = Date(timeIntervalSinceReferenceDate: 12345)
        let elapsed: TimeInterval = 187
        let results = (0..<5).map { _ in WorkingVerb.forTurn(startedAt: started, elapsed: elapsed) }
        #expect(Set(results).count == 1)
    }
}

@MainActor
struct StatusEngineClockTests {
    @Test func workingStartsTheClock() {
        let engine = StatusEngine()
        let (task, tab) = (UUID(), UUID())

        engine.setStatus(.working, taskID: task, tabID: tab)

        #expect(engine.workStarted(forTab: tab) != nil)
    }

    @Test func settlingStopsTheClock() {
        let engine = StatusEngine()
        let (task, tab) = (UUID(), UUID())
        engine.setStatus(.working, taskID: task, tabID: tab)

        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)

        #expect(engine.workStarted(forTab: tab) == nil)
    }

    /// A tab waiting on the user is not working, so its clock stops rather
    /// than counting time the agent is not spending.
    @Test func waitingOnTheUserStopsTheClock() {
        let engine = StatusEngine()
        let (task, tab) = (UUID(), UUID())
        engine.setStatus(.working, taskID: task, tabID: tab)

        engine.setStatus(.planApproval, taskID: task, tabID: tab)

        #expect(engine.workStarted(forTab: tab) == nil)
    }

    /// Subagents raise a settled tab to working, and the clock follows the
    /// status the user actually sees.
    @Test func workingSubagentsStartTheClockToo() {
        let engine = StatusEngine()
        let (task, tab) = (UUID(), UUID())
        engine.register(tabID: tab, taskID: task)
        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)
        #expect(engine.workStarted(forTab: tab) == nil)

        engine.setSubagentActivity(tabID: tab, working: true)

        #expect(engine.workStarted(forTab: tab) != nil)
    }

    /// Staying at working across events must not restart the count.
    @Test func continuingToWorkKeepsTheOriginalStart() {
        let engine = StatusEngine()
        let (task, tab) = (UUID(), UUID())
        engine.setStatus(.working, taskID: task, tabID: tab)
        let first = engine.workStarted(forTab: tab)

        engine.setStatus(.working, taskID: task, tabID: tab)

        #expect(engine.workStarted(forTab: tab) == first)
    }

    /// A task reports the longest-running of its tabs, so a collapsed row
    /// tells the user how long the work has really been going.
    @Test func aTaskReportsItsOldestRunningClock() {
        let engine = StatusEngine()
        let task = UUID()
        let (older, newer) = (UUID(), UUID())

        engine.setStatus(.working, taskID: task, tabID: older)
        let oldest = engine.workStarted(forTab: older)
        engine.setStatus(.working, taskID: task, tabID: newer)

        #expect(engine.workStarted(forTask: task) == oldest)
    }

    @Test func aTaskWithNothingRunningHasNoClock() {
        let engine = StatusEngine()
        let (task, tab) = (UUID(), UUID())
        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)

        #expect(engine.workStarted(forTask: task) == nil)
    }

    private func isolatedEngine() -> (StatusEngine, BackgroundTaskTracker) {
        let tracker = BackgroundTaskTracker()
        let engine = StatusEngine(backgroundTasks: tracker, drafts: DraftStore(file: nil), hasLiveProcess: { _ in true })
        return (engine, tracker)
    }

    private func backgroundEntry() -> BackgroundTaskTracker.Entry {
        .init(id: "b1", kind: .backgroundCommand, startedAt: Date(), expiresAt: nil)
    }

    /// Background tasks keep the stretch going, and a turn they wake is part
    /// of it rather than a fresh start.
    @Test func backgroundTasksKeepTheClockThroughTheTurnsTheyWake() {
        let (engine, tracker) = isolatedEngine()
        let (task, tab) = (UUID(), UUID())
        engine.setStatus(.working, taskID: task, tabID: tab)
        let started = engine.workStarted(forTab: tab)
        tracker.replaceLive(tabID: tab, entries: [backgroundEntry()])

        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)
        #expect(engine.workStarted(forTab: tab) == started)

        engine.setStatus(.working, taskID: task, tabID: tab)
        #expect(engine.workStarted(forTab: tab) == started)
    }

    @Test func aTurnAfterBackgroundTasksEndStartsAFreshClock() {
        let (engine, tracker) = isolatedEngine()
        let (task, tab) = (UUID(), UUID())
        engine.setStatus(.working, taskID: task, tabID: tab)
        let started = engine.workStarted(forTab: tab)
        tracker.replaceLive(tabID: tab, entries: [backgroundEntry()])
        engine.setStatus(.awaitingReply, taskID: task, tabID: tab)

        tracker.replaceLive(tabID: tab, entries: [])
        #expect(engine.workStarted(forTab: tab) == nil)

        engine.setStatus(.working, taskID: task, tabID: tab)
        let restarted = engine.workStarted(forTab: tab)
        #expect(restarted != nil)
        #expect(restarted != started)
    }

    /// The task row times the parent's stretch, never a child's own clock.
    @Test func aChildKeepsItsParentsClockAndTheTaskIgnoresTheChilds() {
        let (engine, _) = isolatedEngine()
        let (task, parent, child) = (UUID(), UUID(), UUID())
        engine.setStatus(.working, taskID: task, tabID: parent)
        let started = engine.workStarted(forTab: parent)
        engine.setParent(parent, ofChild: child)
        engine.setStatus(.working, taskID: task, tabID: child)

        engine.setStatus(.awaitingReply, taskID: task, tabID: parent)
        #expect(engine.workStarted(forTab: parent) == started)
        #expect(engine.workStarted(forTask: task) == started)

        engine.setStatus(.questionAsked, taskID: task, tabID: child)
        #expect(engine.workStarted(forTask: task) == started)
    }

    @Test func parentRestedThenTheChildStarts() throws {
        let (engine, _) = isolatedEngine()
        let (task, parent, child) = (UUID(), UUID(), UUID())
        engine.setParent(parent, ofChild: child)
        engine.setStatus(.working, taskID: task, tabID: parent)
        let earlier = try #require(engine.workStarted(forTab: parent))
        engine.setStatus(.awaitingReply, taskID: task, tabID: parent)

        engine.setStatus(.working, taskID: task, tabID: child)
        let restarted = try #require(engine.workStarted(forTab: parent))
        #expect(restarted > earlier)

        engine.setStatus(.working, taskID: task, tabID: parent)
        #expect(engine.workStarted(forTab: parent) == restarted)

        engine.setStatus(.awaitingReply, taskID: task, tabID: parent)
        engine.setStatus(.awaitingReply, taskID: task, tabID: child)
        #expect(engine.workStarted(forTab: parent) == nil)
    }

    @Test func forgettingATabDropsItsClock() {
        let engine = StatusEngine()
        let (task, tab) = (UUID(), UUID())
        engine.setStatus(.working, taskID: task, tabID: tab)

        engine.forget(tabID: tab, taskID: task)

        #expect(engine.workStarted(forTab: tab) == nil)
    }
}

@MainActor
struct WorkingEllipsisTests {
    /// Every instance steps off one shared epoch, so two indicators on screen
    /// light the same dot at the same moment.
    @Test func theLitDotCyclesThroughEveryDotThenAnEmptyFrame() {
        let base = Date(timeIntervalSinceReferenceDate: 1000)
        let lit = (0..<8).map { WorkingEllipsis.litDot(at: base.addingTimeInterval(Double($0) * WorkingEllipsis.step)) }
        let expected = (0..<8).map { (lit[0] + $0) % WorkingEllipsis.phaseCount }
        #expect(lit == expected)
        #expect(Set(lit) == Set(0..<WorkingEllipsis.phaseCount))
    }

    @Test func theLitDotHoldsForAWholeStep() {
        let base = Date(timeIntervalSinceReferenceDate: 7 * WorkingEllipsis.step)
        let within = base.addingTimeInterval(WorkingEllipsis.step * 0.9)
        #expect(WorkingEllipsis.litDot(at: base) == WorkingEllipsis.litDot(at: within))
        #expect(WorkingEllipsis.litDot(at: base.addingTimeInterval(WorkingEllipsis.step)) != WorkingEllipsis.litDot(at: base))
    }
}
