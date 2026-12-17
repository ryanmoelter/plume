import Foundation

/// What a running subagent is doing now, worded the way a working turn's row
/// words its own, for the middle line of the subagent's row.
enum SubagentActivity {
    /// Nil once the subagent stops working, which takes the line away.
    static func activity(of subagent: SubagentTranscript) -> ChatTurnCollapse.Activity? {
        guard subagent.status == .working else { return nil }
        return ChatTurnCollapse.activity(of: subagent.transcript.messages[...], status: .working)
    }

    static func calls(of subagent: SubagentTranscript) -> [ChatTurnCollapse.Call] {
        ChatTurnCollapse.calls(in: subagent.transcript.messages[...])
    }

    /// What the line reads, or nil for the working verb.
    static func label(for activity: ChatTurnCollapse.Activity) -> String? {
        switch activity {
        case .waitingForYou: "Waiting for you"
        case .tool, .describedTool: activity.toolLabel
        case .working: nil
        }
    }
}

extension ChatActivityPacing {
    /// The pacer for one subagent's line, fed its newest state. The info
    /// pane and the transcript share it, so the two rows read alike.
    /// A stopped subagent's line is empty however it got there, so its pacer
    /// is dropped rather than kept for the life of the tab.
    func pacer(for subagent: SubagentTranscript, at now: Date = Date()) -> ChatActivityPacer {
        guard subagent.status == .working else {
            subagentPacers.removeValue(forKey: subagent.id)
            return ChatActivityPacer()
        }
        let input = SubagentPacingInput(subagent)
        if let paced = subagentPacers[subagent.id], paced.input == input { return paced.pacer }
        var pacer = subagentPacers[subagent.id]?.pacer ?? ChatActivityPacer()
        let activity = SubagentActivity.activity(of: subagent)
        pacer.receive(
            activity,
            calls: activity == nil ? [] : SubagentActivity.calls(of: subagent),
            turn: activity == nil ? nil : subagent.id,
            startedAt: subagent.transcript.startedAt,
            at: now
        )
        subagentPacers[subagent.id] = (input, pacer)
        return pacer
    }
}

/// What a subagent's activity is derived from, so an unchanged subagent is
/// not rescanned on every render.
struct SubagentPacingInput: Equatable {
    var status: TaskStatus
    var messageCount: Int
    var modifiedAt: Date?
    var lastMessage: ChatMessage?

    init(_ subagent: SubagentTranscript) {
        status = subagent.status
        messageCount = subagent.transcript.messages.count
        modifiedAt = subagent.modifiedAt
        lastMessage = subagent.transcript.messages.last
    }
}
