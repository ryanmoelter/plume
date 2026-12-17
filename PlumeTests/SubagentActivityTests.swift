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
}
