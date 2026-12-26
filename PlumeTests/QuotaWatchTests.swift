import Foundation
import Testing
@testable import Plume

/// Each threshold fires once per window, a jump fires only the highest it
/// passed, and the watch ends when its shortest window resets. Model groups
/// counted apart each end on their own shortest window.
struct QuotaWatchTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let hour: TimeInterval = 3600

    private func reading(
        _ percent: Int, id: String = "5h", resetsIn: TimeInterval? = 2 * hour, length: TimeInterval? = 5 * hour, group: String = ""
    ) -> QuotaWatch.Reading {
        .init(id: id, label: id, percent: percent, resetsAt: resetsIn.map { now.addingTimeInterval($0) }, length: length, group: group)
    }

    private func week(_ percent: Int, resetsIn: TimeInterval? = 50 * hour) -> QuotaWatch.Reading {
        reading(percent, id: "7d", resetsIn: resetsIn, length: 168 * Self.hour)
    }

    private func watch(_ readings: QuotaWatch.Reading..., at thresholds: [Int] = QuotaWatch.defaultThresholds) -> QuotaWatch {
        QuotaWatch(providerID: "claude-code", thresholds: thresholds, readings: readings, now: now)
    }

    /// The threshold each reading fires, or nil once the watch has ended.
    private func fired(
        _ watch: inout QuotaWatch, _ readings: QuotaWatch.Reading..., credits: Bool = false, after seconds: TimeInterval = 0
    ) -> [Int]? {
        switch watch.record(readings, creditsAreOn: credits, now: now.addingTimeInterval(seconds)) {
        case .ended: nil
        case .watching(let alerts, _): alerts.map(\.threshold)
        }
    }

    // MARK: - Firing

    @Test func eachThresholdFiresExactlyOnce() {
        var watch = watch(reading(10))
        let steps = [50, 69, 70, 71, 89, 90, 90, 94, 95, 99, 95, 96].map { fired(&watch, reading($0)) }
        #expect(steps == [[], [], [70], [], [], [90], [], [], [95], [], [], []])
    }

    @Test func aJumpFiresOnlyTheHighest() {
        var watch = watch(reading(10))
        #expect(fired(&watch, reading(96)) == [95])
        #expect(fired(&watch, reading(97)) == [])
        #expect(watch.ahead(in: "5h") == [100])
    }

    @Test func whatUsageHasPassedAtTheStartCountsAsFired() {
        var watch = watch(reading(92))
        #expect(watch.ahead(in: "5h") == [95, 100])
        #expect(fired(&watch, reading(93)) == [])
        #expect(fired(&watch, reading(95)) == [95])
    }

    @Test func fullUsageFiresOnlyOnceCreditsAreOn() {
        var watch = watch(reading(96))
        #expect(fired(&watch, reading(100)) == [])
        #expect(fired(&watch, reading(100), credits: true) == [100])
        #expect(fired(&watch, reading(100), credits: true) == [])
    }

    @Test func aJumpToFullWithoutCreditsFiresTheOneBelow() {
        var watch = watch(reading(10))
        #expect(fired(&watch, reading(100)) == [95])
    }

    @Test func twoWindowsFireInOneOutcome() {
        var watch = watch(reading(10), week(10))
        #expect(fired(&watch, reading(71), week(91)) == [70, 90])
    }

    @Test func aWindowFirstHeardLaterFires() {
        var watch = watch()
        #expect(watch.endsAt == nil)
        #expect(fired(&watch, reading(72)) == [70])
        #expect(watch.endsAt == reading(0).resetsAt)
    }

    @Test func thresholdsAreSortedAndUnique() {
        #expect(QuotaWatch.normalized([90, 70, 90]) == [70, 90])
    }

    // MARK: - The end

    @Test func theShortestWindowEndsIt() {
        var watch = watch(week(10), reading(10))
        #expect(watch.endWindow?.id == "5h")
        #expect(watch.endsAt == now.addingTimeInterval(2 * Self.hour))
        #expect(fired(&watch, reading(11), after: 2 * Self.hour - 1) == [])
        #expect(fired(&watch, reading(99), after: 2 * Self.hour) == nil)
    }

    @Test func aNewResetTimeEndsIt() {
        var watch = watch(reading(80))
        #expect(fired(&watch, reading(1, resetsIn: 6 * Self.hour)) == nil)
    }

    /// The next window opened within half a window of the old reset time.
    @Test func anEarlyRefillEndsIt() {
        var watch = watch(reading(80, resetsIn: 4.5 * Self.hour))
        #expect(fired(&watch, reading(2, resetsIn: 5 * Self.hour)) == nil)
    }

    @Test func anEmptyWindowWithNoResetTimeEndsIt() {
        var watch = watch(reading(80))
        #expect(fired(&watch, reading(0, resetsIn: nil)) == nil)
    }

    @Test(arguments: [-240.0, -30, 30, 240])
    func aDriftingResetTimeDoesNotEndOrRefire(drift: TimeInterval) {
        var watch = watch(reading(10))
        #expect(fired(&watch, reading(70)) == [70])
        #expect(fired(&watch, reading(72, resetsIn: 2 * Self.hour + drift)) == [])
        #expect(fired(&watch, reading(90, resetsIn: 2 * Self.hour)) == [90])
    }

    /// An unused window's reset time rolls forward with the clock.
    @Test func anUnusedWindowRollsForward() {
        var watch = watch(reading(0, resetsIn: 1 * Self.hour))
        #expect(fired(&watch, reading(0, resetsIn: 5 * Self.hour)) == [])
        #expect(fired(&watch, reading(70, resetsIn: 5 * Self.hour)) == [70])
    }

    /// Its reset time passing says nothing until the window has begun.
    @Test func anUnusedWindowNeverEndsTheWatch() {
        var watch = watch(reading(0, resetsIn: Self.hour), week(20))
        #expect(watch.endWindow?.id == "5h")
        #expect(watch.endsAt == nil)
        #expect(watch.nextGroupEnd == nil)
        #expect(watch.endPassedGroups(at: now.addingTimeInterval(2 * Self.hour)).isEmpty)
        #expect(fired(&watch, reading(70, resetsIn: 6 * Self.hour), after: 2 * Self.hour) == [70])
        #expect(watch.endsAt == now.addingTimeInterval(6 * Self.hour))
    }

    // MARK: - Model groups

    private func gemini(_ percent: Int, resetsIn: TimeInterval = 2 * hour) -> QuotaWatch.Reading {
        reading(percent, id: "gemini-5h", resetsIn: resetsIn, group: "Gemini")
    }

    private func other(_ percent: Int, resetsIn: TimeInterval = 4 * hour) -> QuotaWatch.Reading {
        reading(percent, id: "other-5h", resetsIn: resetsIn, group: "Other")
    }

    @Test func oneGroupsResetLeavesTheOtherWatched() {
        var watch = watch(gemini(80), other(40))
        #expect(watch.nextGroupEnd == gemini(0).resetsAt)
        #expect(watch.endsAt == other(0).resetsAt)

        #expect(fired(&watch, gemini(75, resetsIn: 7 * Self.hour), other(70), after: 2 * Self.hour) == [70])
        #expect(watch.endedGroups == ["Gemini"])
        #expect(!watch.hasEnded)
        #expect(fired(&watch, other(75), after: 4 * Self.hour) == nil)
    }

    @Test func aGroupThatIsNotInUseDoesNotKeepTheWatch() {
        var watch = watch(gemini(80), other(0))
        #expect(watch.endWindow?.id == "gemini-5h")
        #expect(fired(&watch, other(0), after: 2 * Self.hour) == nil)
    }

    private func weekly(_ percent: Int, group: String) -> QuotaWatch.Reading {
        reading(percent, id: "\(group)-7d", resetsIn: 50 * Self.hour, length: 168 * Self.hour, group: group)
    }

    /// Usage from earlier in the week isn't use now, and only the 5h window
    /// could end the group.
    @Test(arguments: [true, false])
    func weeklyUsageAloneDoesNotKeepTheWatch(byClock: Bool) {
        var watch = watch(gemini(80), weekly(30, group: "Gemini"), other(0), weekly(40, group: "Other"))
        #expect(watch.nextGroupEnd == gemini(0).resetsAt)
        if byClock {
            #expect(watch.endPassedGroups(at: now.addingTimeInterval(2 * Self.hour)) == ["gemini-5h"])
            #expect(watch.hasEnded)
        } else {
            #expect(fired(&watch, gemini(1, resetsIn: 7 * Self.hour), other(0), weekly(40, group: "Other")) == nil)
        }
    }

    @Test func aGroupWithBothWindowsInUseKeepsTheWatch() {
        var watch = watch(gemini(80), weekly(30, group: "Gemini"), other(5), weekly(40, group: "Other"))
        #expect(watch.endPassedGroups(at: now.addingTimeInterval(2 * Self.hour)) == ["gemini-5h"])
        #expect(!watch.hasEnded)
        #expect(watch.nextGroupEnd == other(0).resetsAt)
        #expect(fired(&watch, weekly(91, group: "Other"), after: 2 * Self.hour) == [90])
        #expect(fired(&watch, weekly(92, group: "Other"), after: 4 * Self.hour) == nil)
    }

    @Test func watchingAgainTakesUpAGroupThatEnded() {
        var watch = watch(gemini(80), other(40))
        #expect(fired(&watch, other(41), after: 2 * Self.hour) == [])
        watch.update(
            thresholds: QuotaWatch.defaultThresholds, isQuiet: false,
            readings: [gemini(5, resetsIn: 7 * Self.hour), other(41)], now: now.addingTimeInterval(2 * Self.hour)
        )
        #expect(fired(&watch, gemini(70, resetsIn: 7 * Self.hour), after: 2 * Self.hour + 1) == [70])
    }

    @Test func aLongerWindowsResetOnlyRearmsIt() {
        var watch = watch(reading(10, resetsIn: 3 * Self.hour), week(80, resetsIn: Self.hour))
        #expect(watch.ahead(in: "7d") == [90, 95, 100])
        #expect(fired(&watch, week(71, resetsIn: 168 * Self.hour), after: 2 * Self.hour) == [70])
    }

    @Test func aReadingWhoseWindowHasPassedIsIgnored() {
        var watch = watch(reading(10), week(10))
        #expect(fired(&watch, week(99, resetsIn: -60)) == [])
    }

    // MARK: - Watching again

    @Test func watchingAgainKeepsWhatFired() {
        var watch = watch(reading(10))
        #expect(fired(&watch, reading(72)) == [70])
        watch.update(thresholds: [60, 70, 80], isQuiet: true, readings: [reading(72)], now: now)
        #expect(watch.isQuiet)
        #expect(watch.ahead(in: "5h") == [80])
        #expect(fired(&watch, reading(73)) == [])
        #expect(fired(&watch, reading(80)) == [80])
    }

    /// A threshold passed without credits is still ahead, and stays so.
    @Test func watchingAgainKeepsFullUsageAhead() {
        var watch = watch(reading(96))
        #expect(fired(&watch, reading(100)) == [])
        watch.update(thresholds: QuotaWatch.defaultThresholds, isQuiet: false, readings: [reading(100)], now: now)
        #expect(fired(&watch, reading(100), credits: true) == [100])
    }

    @Test func aWatchSurvivesItsJSON() throws {
        var watch = watch(reading(10), week(20), at: [80])
        #expect(fired(&watch, reading(85)) == [80])
        #expect(try JSONDecoder().decode(QuotaWatch.self, from: JSONEncoder().encode(watch)) == watch)
    }
}
