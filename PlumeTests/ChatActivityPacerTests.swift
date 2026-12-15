import Foundation
import SwiftUI
import Testing
@testable import Plume

/// The live turn's label holds each activity long enough to read, speeds
/// through a backlog without falling more than two seconds behind, shows
/// waiting states and the finish at once, and resumes where it was after a
/// remount rather than replaying.
@MainActor
struct ChatActivityPacerTests {
    private typealias Activity = ChatTurnCollapse.Activity

    private let t0 = Date(timeIntervalSinceReferenceDate: 5_000)

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
    private func tool(_ name: String) -> Activity { .tool(name: name, detail: nil) }

    @Test func eachActivityHoldsLongEnoughToRead() {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("Read"), turn: "u1", at: at(0))
        pacer.receive(tool("Bash"), turn: "u1", at: at(0.5))
        #expect(pacer.displayed(at: at(0.5)) == tool("Read"))
        #expect(pacer.displayed(at: at(1.4)) == tool("Read"))
        #expect(pacer.nextChange(after: at(0.5)) == at(ChatActivityPacer.hold))
        #expect(pacer.displayed(at: at(ChatActivityPacer.hold)) == tool("Bash"))
        #expect(pacer.latest == tool("Bash"))
    }

    /// A pacer snapshot outlives its due dates when no new build arrives, as
    /// during a long Bash, so the row's schedule must not keep returning one.
    @Test func nextChangeAfterTheBacklogDrainsIsNil() {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("Read"), turn: "u1", at: at(0))
        pacer.receive(tool("Bash"), turn: "u1", at: at(0.5))
        #expect(pacer.nextChange(after: at(ChatActivityPacer.hold)) == nil)
        #expect(pacer.nextChange(after: at(60)) == nil)
    }

    @Test func nextChangePastOneDueDateNamesTheNext() throws {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("A"), turn: "u1", at: at(0))
        pacer.receive(tool("B"), turn: "u1", at: at(0.1))
        pacer.receive(tool("C"), turn: "u1", at: at(0.2))
        let first = try #require(pacer.nextChange(after: at(0.2)))
        let second = try #require(pacer.nextChange(after: first))
        #expect(second > first)
        #expect(pacer.displayed(at: second) == tool("C"))
        #expect(pacer.nextChange(after: second) == nil)
    }

    @Test func theScheduleStopsOnceTheLabelSettles() {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("A"), turn: "u1", at: at(0))
        pacer.receive(tool("B"), turn: "u1", at: at(0.1))
        let entries = Array(ChatActivityPacerSchedule(pacer: pacer).entries(from: at(5), mode: .normal).prefix(10))
        #expect(entries == [at(5)])
    }

    @Test func anActivityAfterAQuietSpellShowsAtOnce() {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("Read"), turn: "u1", at: at(0))
        pacer.receive(tool("Bash"), turn: "u1", at: at(10))
        #expect(pacer.displayed(at: at(10)) == tool("Bash"))
    }

    /// Four queued behind the one showing share the two-second budget.
    @Test func aBacklogShortensEachHold() {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("A"), turn: "u1", at: at(0))
        for (index, name) in ["B", "C", "D", "E"].enumerated() {
            pacer.receive(tool(name), turn: "u1", at: at(0.1 * Double(index + 1)))
        }
        #expect(pacer.displayed(at: at(0.49)) == tool("A"))
        #expect(pacer.displayed(at: at(0.5)) == tool("B"))
    }

    /// Calls every tenth of a second: whatever shows arrived at most two
    /// seconds ago, and the newest shows within two seconds of arriving.
    @Test func theLabelNeverFallsMoreThanTwoSecondsBehind() {
        var pacer = ChatActivityPacer()
        var arrivals: [String: TimeInterval] = [:]
        for step in 0..<40 {
            let time = 0.1 * Double(step)
            let name = "call\(step)"
            arrivals[name] = time
            pacer.receive(tool(name), turn: "u1", at: at(time))
            guard case .tool(let shown, _) = pacer.displayed(at: at(time)) else {
                Issue.record("Nothing shown at \(time)")
                return
            }
            #expect(time - (arrivals[shown] ?? -.infinity) <= ChatActivityPacer.maximumLag + 0.001)
        }
        #expect(pacer.displayed(at: at(3.9 + ChatActivityPacer.maximumLag)) == tool("call39"))
    }

    @Test(arguments: [ChatTurnCollapse.Activity.waitingForYou, .waitingOnSubagents])
    func aWaitingStateSkipsTheQueue(_ waiting: ChatTurnCollapse.Activity) {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("Read"), turn: "u1", at: at(0))
        pacer.receive(tool("Bash"), turn: "u1", at: at(0.2))
        pacer.receive(waiting, turn: "u1", at: at(0.3))
        #expect(pacer.displayed(at: at(0.3)) == waiting)
        #expect(pacer.nextChange(after: at(0.3)) == nil)
        pacer.receive(tool("Edit"), turn: "u1", at: at(0.4))
        #expect(pacer.displayed(at: at(0.4)) == tool("Edit"))
    }

    @Test func finishingAndANewTurnShowAtOnce() {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("Read"), turn: "u1", at: at(0))
        pacer.receive(tool("Bash"), turn: "u1", at: at(0.2))
        pacer.receive(nil, turn: nil, at: at(0.3))
        #expect(pacer.displayed(at: at(0.3)) == nil)
        pacer.receive(tool("Read"), turn: "u1", at: at(1))
        pacer.receive(tool("Bash"), turn: "u1", at: at(1.2))
        #expect(pacer.displayed(at: at(1.2)) == tool("Read"))
        pacer.receive(tool("Grep"), turn: "note", at: at(1.3))
        #expect(pacer.displayed(at: at(1.3)) == tool("Grep"))
    }

    /// The tab's pacer outlives the list, so coming back after a while
    /// shows the newest activity rather than the backlog it left.
    @Test func aRemountDoesNotReplayTheBacklog() {
        let tabID = UUID()
        defer { ChatActivityPacing.forget(tabID: tabID) }
        func plan(_ activity: Activity) -> ChatTurnCollapse.Plan {
            var plan = ChatTurnCollapse.Plan()
            plan.newest.toggles["a1"] = .init(turnKey: "u1", isExpanded: false, activity: activity)
            return plan
        }
        for (index, name) in ["A", "B", "C", "D"].enumerated() {
            var paced = plan(tool(name))
            ChatActivityPacing.forTab(tabID).pace(&paced, at: at(0.1 * Double(index)))
        }
        var remounted = plan(tool("D"))
        ChatActivityPacing.forTab(tabID).pace(&remounted, at: at(30))
        let toggle = remounted.newest.toggles["a1"]
        #expect(toggle?.pacer?.displayed(at: at(30)) == tool("D"))
        #expect(toggle?.pacer?.nextChange(after: at(30)) == nil)
    }

    @Test func theControlValueNamesWhatShowsAndWhatIsNewest() {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("Read"), turn: "u1", at: at(0))
        pacer.receive(tool("Bash"), turn: "u1", at: at(0.2))
        var toggle = ChatTurnCollapse.Toggle(turnKey: "u1", isExpanded: false, activity: tool("Bash"))
        toggle.pacer = pacer
        #expect(ChatTurnToggleRow.controlValue(of: toggle, at: at(0.3)) == "collapsed, live: Read | latest: Bash")
        #expect(ChatTurnToggleRow.controlValue(of: toggle, at: at(2)) == "collapsed, live: Bash")
    }
}
