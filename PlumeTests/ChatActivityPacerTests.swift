import Foundation
import SwiftUI
import Testing
@testable import Plume

/// The live turn's label holds each activity long enough to read, shows
/// every call even when it finished before a rebuild saw it, speeds through
/// a backlog without falling more than two seconds behind, keeps the last
/// call up between calls, shows waiting states and the finish at once, and resumes where it was after a remount rather than replaying.
@MainActor
struct ChatActivityPacerTests {
    private typealias Activity = ChatTurnCollapse.Activity

    private let t0 = Date(timeIntervalSinceReferenceDate: 5_000)

    private func at(_ seconds: TimeInterval) -> Date { t0.addingTimeInterval(seconds) }
    private func tool(_ name: String) -> Activity { .tool(name: name, detail: nil) }
    private func call(_ name: String) -> ChatTurnCollapse.Call { .init(id: name, activity: tool(name)) }
    private func answered(_ name: String) -> ChatTurnCollapse.Call {
        .init(id: name, activity: tool(name), isAnswered: true)
    }

    /// A quick agent's turn: text, a call answered before the next build,
    /// text, another call. Each group names its own call, and keeps it
    /// after it is answered, rather than reading the working verb.
    @Test func eachLiveGroupNamesItsCallThroughAQuickTurn() {
        func call(_ id: String, answered: Bool) -> ChatBlock {
            var call = ToolCall(id: id, name: "Bash", summary: ToolCallSummary(name: "Bash", detail: id), input: .json("{}"))
            call.result = answered ? "ok" : nil
            return .toolCall(call)
        }
        func msg(_ id: String, _ role: ChatMessage.Role, _ blocks: [ChatBlock], live: Bool = false) -> ChatMessage {
            ChatMessage(id: id, role: role, blocks: blocks, timestamp: t0, isLive: live)
        }
        let pacing = ChatActivityPacing()
        func shown(_ messages: [ChatMessage], at seconds: TimeInterval) -> (Activity?, String?) {
            var plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())
            pacing.pace(&plan, at: at(seconds))
            pacing.commit()
            guard let group = plan.newest.liveGroup else { return (nil, nil) }
            return (ChatTurnRow.displayedActivity(of: group, at: at(seconds)), group.id)
        }
        let u = msg("u1", .user, [.markdown("Go")])
        let first = [u, msg("a1", .assistant, [.markdown("Checking."), call("c1", answered: false)])]
        #expect(shown(first, at: 0).0 == .working)
        #expect(shown(first, at: 0.5).0 == .tool(name: "Bash", detail: "c1"))
        let answered = [u, msg("a1", .assistant, [.markdown("Checking."), call("c1", answered: true)])]
        #expect(shown(answered, at: 1).0 == .tool(name: "Bash", detail: "c1"))
        let streaming = answered + [msg("a2", .assistant, [.markdown("Next")], live: true)]
        #expect(shown(streaming, at: 1.5).1 == nil)
        let second = answered + [msg("a2", .assistant, [.markdown("Next."), call("c2", answered: true)])]
        #expect(shown(second, at: 2).0 == .tool(name: "Bash", detail: "c2"))
        #expect(shown(second, at: 3).0 == .tool(name: "Bash", detail: "c2"))
        #expect(shown(second, at: 8).0 == .tool(name: "Bash", detail: "c2"))
    }

    /// The previous group's call held, or still queued, never shows on the
    /// group past the text after it.
    @Test func aNewGroupNeverNamesTheCallsBeforeIt() {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("Cat"), calls: [call("Cat")], turn: "u1", group: "g1", at: at(0))
        pacer.receive(.working, calls: [call("Cat")], turn: "u1", group: nil, at: at(0.5))
        pacer.receive(.working, calls: [call("Cat")], turn: "u1", group: "g2", at: at(1))
        #expect(pacer.displayed(at: at(1)) == .working)

        pacer.receive(tool("Ls"), calls: [call("Cat"), call("Ls")], turn: "u1", group: "g2", at: at(1.2))
        #expect(pacer.displayed(at: at(1 + ChatActivityPacer.hold)) == tool("Ls"))

        pacer.receive(tool("Rm"), calls: ["Cat", "Ls", "Rm"].map(call), turn: "u1", group: "g3", at: at(5))
        #expect(pacer.displayed(at: at(5)) == .working)
        #expect(pacer.displayed(at: at(5 + ChatActivityPacer.leadIn)) == tool("Rm"))
    }

    /// Groups came and went while the chat was away. The new live group
    /// goes straight to its own call rather than flipping through theirs.
    @Test func aGroupMetAfterATaskSwitchSkipsTheGroupsBeforeIt() {
        func call(_ id: String, answered: Bool) -> ChatBlock {
            var call = ToolCall(id: id, name: "Bash", summary: ToolCallSummary(name: "Bash", detail: id), input: .json("{}"))
            call.result = answered ? "ok" : nil
            return .toolCall(call)
        }
        let pacing = ChatActivityPacing()
        func group(_ blocks: [ChatBlock], at seconds: TimeInterval) -> ChatTurnCollapse.Group? {
            let messages = [
                ChatMessage(id: "u1", role: .user, blocks: [.markdown("Go")], timestamp: t0),
                ChatMessage(id: "a1", role: .assistant, blocks: blocks, timestamp: t0)
            ]
            var plan = ChatTurnCollapse.plan(for: messages, status: .working, policy: .init())
            pacing.pace(&plan, at: at(seconds))
            pacing.commit()
            return plan.newest.liveGroup
        }
        _ = group([call("c1", answered: false)], at: 0)
        let met = group([
            call("c1", answered: true), .markdown("Next."),
            call("c2", answered: true), call("c3", answered: true), .markdown("Then."),
            call("c4", answered: false)
        ], at: 60)
        let shown = stride(from: 60.0, through: 64, by: 0.1).compactMap { time in
            met.flatMap { ChatTurnRow.displayedActivity(of: $0, at: at(time)) }
        }
        #expect(!shown.isEmpty)
        #expect(shown.allSatisfy { $0 == .working || $0 == .tool(name: "Bash", detail: "c4") })
        #expect(met.flatMap { ChatTurnRow.displayedActivity(of: $0, at: at(60 + ChatActivityPacer.leadIn)) }
            == .tool(name: "Bash", detail: "c4"))
    }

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
        #expect(entries == [at(5), .distantFuture])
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
            guard time >= ChatActivityPacer.leadIn else { continue }
            guard case .tool(let shown, _) = pacer.displayed(at: at(time)) else {
                Issue.record("Nothing shown at \(time)")
                return
            }
            #expect(time - (arrivals[shown] ?? -.infinity) <= ChatActivityPacer.maximumLag + 0.001)
        }
        #expect(pacer.displayed(at: at(3.9 + ChatActivityPacer.maximumLag)) == tool("call39"))
    }

    @Test func aWaitingStateSkipsTheQueue() {
        let waiting = ChatTurnCollapse.Activity.waitingForYou
        var pacer = ChatActivityPacer()
        pacer.receive(tool("Read"), turn: "u1", at: at(0))
        pacer.receive(tool("Bash"), turn: "u1", at: at(0.2))
        pacer.receive(waiting, turn: "u1", at: at(0.3))
        #expect(pacer.displayed(at: at(0.3)) == waiting)
        #expect(pacer.nextChange(after: at(0.3)) == nil)
        pacer.receive(tool("Edit"), turn: "u1", at: at(0.4))
        #expect(pacer.displayed(at: at(0.4)) == tool("Edit"))
    }

    /// A call that waits on approval and answers at once still names
    /// itself afterwards, rather than the working verb.
    @Test func aCallApprovedAndAnsweredAtOnceStillShows() {
        var pacer = ChatActivityPacer()
        pacer.receive(.waitingForYou, calls: [call("Bash")], turn: "u1", group: "g", at: at(0))
        #expect(pacer.displayed(at: at(0)) == .waitingForYou)
        pacer.receive(.working, calls: [answered("Bash")], turn: "u1", group: "g", at: at(1))
        #expect(pacer.displayed(at: at(1)) == tool("Bash"))
        #expect(pacer.displayed(at: at(5)) == tool("Bash"))
    }

    /// A group that read the working verb before its call arrived shows
    /// the call once the lead-in ends, rather than holding the verb.
    @Test func theVerbNeverHoldsACallBack() {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("Read"), calls: [answered("Read")], turn: "u1", group: "g1", at: at(0))
        pacer.receive(.working, calls: [answered("Read")], turn: "u1", group: "g2", at: at(2))
        #expect(pacer.displayed(at: at(2)) == .working)
        pacer.receive(tool("Bash"), calls: [answered("Read"), call("Bash")], turn: "u1", group: "g2", at: at(2.1))
        #expect(pacer.displayed(at: at(2.1)) == tool("Bash"))
    }

    /// A replay of a Haiku turn, timed from its transcript: text, a Bash
    /// call (in Manual mode parked on a permission prompt, then approved),
    /// answered within a second, then the next text. Each build renders once, and
    /// between builds the row renders only at its schedule's entries, minus
    /// the last future one, which SwiftUI never draws. Through every call the row
    /// names the pending call after the lead-in, not the working verb, and
    /// a prompt, which hides the group for a while, never leads in again.
    @Test(arguments: [true, false]) func aReplayedTurnNamesEachPendingCall(manual: Bool) {
        func bash(_ id: String, _ folder: String, answered: Bool) -> ChatBlock {
            var call = ToolCall(
                id: id, name: "Bash",
                summary: ToolCallSummary(name: "Bash", detail: "ls \(folder)", description: "List entries in \(folder)"),
                input: .json("{}")
            )
            call.result = answered ? "ok" : nil
            return .toolCall(call)
        }
        func msg(_ id: String, _ blocks: [ChatBlock], _ role: ChatMessage.Role = .assistant) -> ChatMessage {
            ChatMessage(id: id, role: role, blocks: blocks, timestamp: t0)
        }
        struct Build { var at: TimeInterval; var messages: [ChatMessage]; var status: TaskStatus }
        var builds: [Build] = []
        var transcript = [msg("u1", [.markdown("List some folders.")], .user)]
        var clock = 0.0
        for (index, folder) in ["/usr", "/bin", "/sbin"].enumerated() {
            let id = "c\(index)"
            transcript.append(msg("t\(index)", [.markdown("I'll list \(folder).")]))
            builds.append(Build(at: clock + 0.78, messages: transcript, status: .working))
            transcript.append(msg("a\(index)", [bash(id, folder, answered: false)]))
            builds.append(Build(at: clock + 0.91, messages: transcript, status: .working))
            if manual {
                builds.append(Build(at: clock + 0.95, messages: transcript, status: .permissionNeeded))
                builds.append(Build(at: clock + 1.40, messages: transcript, status: .working))
            }
            transcript[transcript.count - 1] = msg("a\(index)", [bash(id, folder, answered: true)])
            builds.append(Build(at: clock + 1.64, messages: transcript, status: .working))
            clock += 1.45
        }

        let pacing = ChatActivityPacing()
        var renders: [(at: TimeInterval, shown: Activity?)] = []
        for (index, build) in builds.enumerated() {
            var plan = ChatTurnCollapse.plan(for: build.messages, status: build.status, policy: .init())
            pacing.pace(&plan, at: at(build.at))
            pacing.commit()
            guard let group = plan.newest.liveGroup, group.activity != nil else {
                renders.append((build.at, nil))
                continue
            }
            let until = index + 1 < builds.count ? builds[index + 1].at : build.at + 10
            let entries = Array(ChatActivityPacerSchedule(pacer: group.pacer).entries(from: at(build.at), mode: .normal).prefix(50))
            let drawn = entries.count > 1 ? entries.dropLast() : entries[...]
            for date in drawn where date < at(until) {
                renders.append((date.timeIntervalSince(t0), ChatTurnRow.displayedActivity(of: group, at: date)))
            }
        }
        func onScreen(at seconds: TimeInterval) -> Activity? {
            renders.last { $0.at <= seconds + 0.0001 }?.shown
        }
        for (index, folder) in ["/usr", "/bin", "/sbin"].enumerated() {
            let start = Double(index) * 1.45
            let call = Activity.describedTool(name: "Bash", description: "List entries in \(folder)")
            #expect(onScreen(at: start + 0.92) == .working, "\(folder): the lead-in")
            if manual {
                #expect(onScreen(at: start + 1.2) == nil, "\(folder): the prompt shows the parked call instead")
                #expect(onScreen(at: start + 1.5) == call, "\(folder): approved")
            } else {
                #expect(onScreen(at: start + 1.2) == call, "\(folder): pending")
            }
            #expect(onScreen(at: start + 2.0) == call, "\(folder): answered")
        }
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
        #expect(pacer.displayed(at: at(1.3 + ChatActivityPacer.leadIn)) == tool("Grep"))
    }

    /// The row takes over from the working indicator on the verb, so its
    /// first call wipes in rather than cutting.
    @Test func aNewTurnsFirstCallFollowsTheVerb() {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("Read"), turn: "u1", at: at(0))
        #expect(pacer.displayed(at: at(0)) == .working)
        #expect(pacer.nextChange(after: at(0)) == at(ChatActivityPacer.leadIn))
        #expect(pacer.displayed(at: at(ChatActivityPacer.leadIn)) == tool("Read"))
        pacer.receive(.waitingForYou, turn: "u2", at: at(1))
        #expect(pacer.displayed(at: at(1)) == .waitingForYou)
    }

    private func livePlan(_ activity: Activity) -> ChatTurnCollapse.Plan {
        var plan = ChatTurnCollapse.Plan()
        plan.newest.live = .init(turnKey: "u1", activity: activity)
        plan.newest.liveGroupPlace = .init(messageID: "a1", block: 0)
        plan.newest.members["a1"] = .init(turnKey: "u1", groups: [0: .init(
            id: "a1/0/group", turnKey: "u1", isExpanded: false,
            first: .init(messageID: "a1", block: 0), last: .init(messageID: "a1", block: 0), activity: activity
        )])
        return plan
    }

    /// The tab's pacer outlives the list, so coming back after a while
    /// shows the newest activity rather than the backlog it left.
    @Test func aRemountDoesNotReplayTheBacklog() {
        let tabID = UUID()
        defer { ChatActivityPacing.forget(tabID: tabID) }
        func plan(_ activity: Activity) -> ChatTurnCollapse.Plan {
            livePlan(activity)
        }
        for (index, name) in ["A", "B", "C", "D"].enumerated() {
            var paced = plan(tool(name))
            ChatActivityPacing.forTab(tabID).pace(&paced, at: at(0.1 * Double(index)))
            ChatActivityPacing.forTab(tabID).commit()
        }
        var remounted = plan(tool("D"))
        ChatActivityPacing.forTab(tabID).pace(&remounted, at: at(30))
        let group = remounted.newest.liveGroup
        #expect(group?.pacer?.displayed(at: at(30)) == tool("D"))
        #expect(group?.pacer?.nextChange(after: at(30)) == nil)
    }

    @Test func theControlValueNamesWhatShowsAndWhatIsNewest() {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("Read"), turn: "u1", at: at(0))
        pacer.receive(tool("Bash"), turn: "u1", at: at(0.2))
        var toggle = ChatTurnCollapse.Toggle(turnKey: "u1", isExpanded: false, activity: tool("Bash"))
        toggle.pacer = pacer
        #expect(ChatTurnRow.controlValue(of: toggle, at: at(0.3)) == "collapsed, live: Read | latest: Bash")
        #expect(ChatTurnRow.controlValue(of: toggle, at: at(2)) == "collapsed, live: Bash")
        toggle.startedAt = at(0)
        #expect(ChatTurnRow.controlValue(of: toggle, at: at(2)) == "collapsed, live: Bash · 2s")
    }

    /// Eight quick Reads that all finished before a rebuild saw them: each
    /// still arrives, the backlog hurries them, and the last stays up.
    @Test func aBurstOfFinishedCallsShowsEachOne() {
        var pacer = ChatActivityPacer()
        pacer.receive(.working, turn: "u1", at: at(-5))
        let reads = (0..<8).map { call("Read \($0)") }
        pacer.receive(.working, calls: reads, turn: "u1", at: at(0))
        var seen: [Activity] = []
        for step in 0...78 {
            guard let shown = pacer.displayed(at: at(0.05 * Double(step))), shown != seen.last else { continue }
            seen.append(shown)
        }
        #expect(seen.first == tool("Read 0"))
        #expect(seen.last == tool("Read 7"))
        #expect(seen.count >= 6)
        #expect(!seen.contains(.working))
        #expect(pacer.displayed(at: at(3.9)) == tool("Read 7"))
        #expect(pacer.displayed(at: at(60)) == tool("Read 7"))
    }

    /// Between calls the turn reads as working, but the label keeps the
    /// last call until the next one arrives.
    @Test func theLastCallStaysUpBetweenCalls() {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("Read"), calls: [call("Read")], turn: "u1", at: at(0))
        pacer.receive(.working, calls: [call("Read")], turn: "u1", at: at(0.5))
        #expect(pacer.displayed(at: at(60)) == tool("Read"))
        #expect(pacer.nextChange(after: at(3)) == nil)
        pacer.receive(.working, calls: [call("Read"), call("Grep")], turn: "u1", at: at(60))
        #expect(pacer.displayed(at: at(60)) == tool("Grep"))
        #expect(pacer.displayed(at: at(120)) == tool("Grep"))
    }

    private func labels(of pacer: ChatActivityPacer, from start: TimeInterval) -> [Activity] {
        var seen: [Activity] = []
        for step in 0...100 {
            guard let shown = pacer.displayed(at: at(start + 0.05 * Double(step))), shown != seen.last else { continue }
            seen.append(shown)
        }
        return seen
    }

    /// A running task opened after launch: the calls it made before the
    /// pacer saw it are history, not a backlog.
    @Test func aTurnMetPartwayShowsOnlyItsNewestCall() {
        var pacer = ChatActivityPacer()
        let calls = ["A", "B", "C", "D"].map(answered) + [call("E")]
        pacer.receive(.working, calls: calls, turn: "u1", at: at(0))
        #expect(pacer.displayed(at: at(0)) == tool("E"))
        #expect(labels(of: pacer, from: 0).prefix(1) == [tool("E")])
        #expect(!labels(of: pacer, from: 0).contains(tool("A")))
    }

    /// With nothing answered yet, a turn that began long before the pacer
    /// saw it was still met partway.
    @Test func anOldTurnWithNothingAnsweredIsMetPartway() {
        var pacer = ChatActivityPacer()
        let calls = ["A", "B", "C"].map(call)
        pacer.receive(tool("C"), calls: calls, turn: "u1", startedAt: at(-60), at: at(0))
        #expect(pacer.displayed(at: at(0)) == tool("C"))
        #expect(!labels(of: pacer, from: 0).contains(tool("A")))
    }

    /// A fresh turn whose first response holds parallel calls queues each
    /// one behind the verb's lead-in.
    @Test func aFreshTurnOpeningWithParallelCallsQueuesEach() {
        var pacer = ChatActivityPacer()
        let calls = ["A", "B"].map(call)
        pacer.receive(tool("B"), calls: calls, turn: "u1", startedAt: at(-3), at: at(0))
        #expect(pacer.displayed(at: at(0)) == .working)
        #expect(labels(of: pacer, from: 0) == [.working, tool("A"), tool("B")])
    }

    /// The tab drops the turn's key between the turn stopping and waking
    /// again, which must not replay the calls it already showed.
    @Test func aTurnThatWakesAgainShowsOnlyItsNewCalls() {
        var pacer = ChatActivityPacer()
        pacer.receive(nil, turn: nil, at: at(-10))
        pacer.receive(tool("A"), calls: [call("A")], turn: "u1", at: at(0))
        pacer.receive(.working, calls: ["A", "B"].map(call), turn: "u1", at: at(5))
        pacer.receive(nil, turn: nil, at: at(10))
        pacer.receive(.working, calls: ["A", "B", "C"].map(call), turn: "u1", at: at(20))
        #expect(pacer.displayed(at: at(20)) == tool("C"))
        let shown = labels(of: pacer, from: 20)
        #expect(!shown.contains(tool("A")))
        #expect(!shown.contains(tool("B")))
    }

    /// A genuinely new turn still leads in on the verb, even after another
    /// turn's calls.
    @Test func aNewTurnAfterAnotherStillLeadsIn() {
        var pacer = ChatActivityPacer()
        pacer.receive(nil, turn: nil, at: at(-10))
        pacer.receive(tool("A"), calls: ["A", "B"].map(call), turn: "u1", at: at(-5))
        pacer.receive(nil, turn: nil, at: at(-1))
        pacer.receive(tool("Read"), calls: [call("Read")], turn: "u2", at: at(0))
        #expect(pacer.displayed(at: at(0)) == .working)
        #expect(pacer.displayed(at: at(ChatActivityPacer.leadIn)) == tool("Read"))
    }

    /// A quick call answered beside a long one shows, then the long one is
    /// named again.
    @Test func aQuickCallBesideALongOneShowsThenYieldsBack() {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("Bash"), calls: [call("Bash")], turn: "u1", at: at(0))
        pacer.receive(tool("Bash"), calls: [call("Bash"), call("Read")], turn: "u1", at: at(1))
        #expect(pacer.displayed(at: at(1.2)) == tool("Read"))
        #expect(pacer.displayed(at: at(3)) == tool("Bash"))
    }

    /// A plan paced and thrown away leaves the queue as it was.
    @Test func onlyTheCommittedPlanMovesThePacer() {
        let pacing = ChatActivityPacing()
        var live = livePlan(tool("Read"))
        pacing.pace(&live, at: at(0))
        pacing.commit()
        var finished = ChatTurnCollapse.Plan()
        finished.newest.toggles["a1"] = .init(turnKey: "u1", isExpanded: false, duration: 3)
        pacing.pace(&finished, at: at(0.1))
        var held = livePlan(tool("Bash"))
        pacing.pace(&held, at: at(0.2))
        pacing.commit()
        #expect(pacing.pacer.turnKey == "u1")
        #expect(pacing.pacer.displayed(at: at(0.2)) == tool("Read"))
        #expect(pacing.pacer.latest == tool("Bash"))
    }

    /// The transcript's copy replacing a sent row renames the turn, which
    /// must not read as a new turn and drop the queue.
    @Test func movingTheTurnKeepsTheQueue() {
        var pacer = ChatActivityPacer()
        pacer.receive(tool("Read"), turn: "sent", at: at(0))
        pacer.receive(tool("Bash"), turn: "sent", at: at(0.2))
        pacer.moveTurn(["sent": "u1"])
        pacer.receive(tool("Grep"), turn: "u1", at: at(0.4))
        #expect(pacer.displayed(at: at(0.4)) == tool("Read"))
        #expect(pacer.latest == tool("Grep"))
    }
}
