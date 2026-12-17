import Foundation
import Testing
@testable import Plume

/// A running subagent's row names its newest unanswered call, or the working
/// verb when none is pending, and names nothing once the subagent stops; the
/// shared pacer drops the line at once when it finishes.
@MainActor
struct SubagentActivityTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    private func call(_ id: String, detail: String, result: String? = nil) -> ToolCall {
        ToolCall(
            id: id,
            name: "Read",
            summary: ToolCallSummary(name: "Read", detail: detail),
            input: .json("{}"),
            result: result
        )
    }

    private func subagent(_ calls: [ToolCall], status: TaskStatus = .working) -> SubagentTranscript {
        var transcript = Transcript()
        transcript.startedAt = start
        transcript.messages = [ChatMessage(id: "u", role: .user, blocks: [.markdown("Look around")], timestamp: start)]
            + calls.enumerated().map { index, call in
                ChatMessage(id: "a\(index)", role: .assistant, blocks: [.toolCall(call)], timestamp: start)
            }
        return SubagentTranscript(id: "agent-1", transcript: transcript, modifiedAt: start, status: status)
    }

    @Test func noCallsReadsWorking() {
        #expect(SubagentActivity.activity(of: subagent([])) == .working)
    }

    @Test func namesTheNewestUnansweredCall() {
        let pending = call("t2", detail: "b.swift")
        let activity = SubagentActivity.activity(of: subagent([call("t1", detail: "a.swift"), pending]))
        #expect(activity == ChatTurnCollapse.activity(of: pending))
        #expect(activity.flatMap(SubagentActivity.label(for:)) != nil)
    }

    @Test func everyCallAnsweredReadsWorking() {
        let activity = SubagentActivity.activity(of: subagent([call("t1", detail: "a.swift", result: "ok")]))
        #expect(activity == .working)
        #expect(activity.flatMap(SubagentActivity.label(for:)) == nil)
    }

    @Test(arguments: [TaskStatus.done, .interrupted, .error])
    func finishedNamesNothing(status: TaskStatus) {
        #expect(SubagentActivity.activity(of: subagent([call("t1", detail: "a.swift")], status: status)) == nil)
    }

    @Test func finishingClearsThePacedLineAtOnce() {
        let tabID = UUID()
        defer { ChatActivityPacing.forget(tabID: tabID) }
        let pacing = ChatActivityPacing.forTab(tabID)
        let running = subagent([call("t1", detail: "a.swift")])
        let now = start.addingTimeInterval(60)
        _ = pacing.pacer(for: running, at: now)
        #expect(pacing.pacer(for: running, at: now).displayed(at: now.addingTimeInterval(5)) != nil)

        let finished = subagent([call("t1", detail: "a.swift", result: "ok")], status: .done)
        #expect(pacing.pacer(for: finished, at: now.addingTimeInterval(6)).displayed(at: now.addingTimeInterval(6)) == nil)
        #expect(pacing.subagentPacers[finished.id] == nil)
    }

    @Test func liveWorkReadsOnlyTheNewestTurn() {
        let messages = [
            ChatMessage(id: "u1", role: .user, blocks: [.markdown("First")], timestamp: start),
            ChatMessage(id: "a1", role: .assistant, blocks: [.toolCall(call("old", detail: "a.swift"))], timestamp: start),
            ChatMessage(id: "u2", role: .user, blocks: [.markdown("Second")], timestamp: start),
            ChatMessage(id: "a2", role: .assistant, blocks: [.toolCall(call("new", detail: "b.swift", result: "ok"))], timestamp: start),
        ]
        let work = SubagentLiveWork(messages: messages)
        #expect(work.calls.map(\.id) == ["new"])
        #expect(work.activity == .working)
    }

    @Test func liveWorkKeepsOnlyTheNewestCalls() {
        let calls = (0..<(SubagentLiveWork.callLimit + 5)).map { call("t\($0)", detail: "\($0).swift") }
        let work = subagent(calls).liveWork
        #expect(work.calls.count == SubagentLiveWork.callLimit)
        #expect(work.calls.last?.id == calls.last?.id)
        #expect(work.activity == ChatTurnCollapse.activity(of: calls[calls.count - 1]))
    }

    @Test func keepingWorkingSubagentsDropsTheRest() {
        let tabID = UUID()
        defer { ChatActivityPacing.forget(tabID: tabID) }
        let pacing = ChatActivityPacing.forTab(tabID)
        _ = pacing.pacer(for: subagent([call("t1", detail: "a.swift")]), at: start)
        #expect(pacing.subagentPacers["agent-1"] != nil)

        ChatActivityPacing.keepSubagentPacers(tabID: tabID, working: ["agent-1"])
        #expect(pacing.subagentPacers["agent-1"] != nil)
        ChatActivityPacing.keepSubagentPacers(tabID: tabID, working: [])
        #expect(pacing.subagentPacers["agent-1"] == nil)
    }
}
