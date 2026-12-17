import Foundation

/// What a running subagent is doing now, worded the way a working turn's row
/// words its own, for the middle line of the subagent's row.
enum SubagentActivity {
    /// Nil once the subagent stops working, which takes the line away.
    static func activity(of subagent: SubagentTranscript) -> ChatTurnCollapse.Activity? {
        guard subagent.status == .working else { return nil }
        return subagent.liveWork.activity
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

/// What a subagent's activity line is fed: the newest unanswered call of its
/// newest turn, and that turn's calls. Read from the transcript's tail when
/// the subagent is built, off the main actor where the store reads it, so a
/// row never scans the transcript.
nonisolated struct SubagentLiveWork: Equatable, Sendable {
    /// More than the pacer can show before `ChatActivityPacer.maximumLag`
    /// skips to the newest, so the cap never hides a call it would show.
    static let callLimit = 32

    /// `.working` when every call is answered.
    var activity: ChatTurnCollapse.Activity
    var calls: [ChatTurnCollapse.Call]

    init(messages: [ChatMessage]) {
        var newestFirst: [ChatTurnCollapse.Call] = []
        var pending: ChatTurnCollapse.Activity?
        scan: for message in messages.reversed() {
            if message.isSentByUser { break }
            guard message.role == .assistant else { continue }
            for case .toolCall(let call) in message.blocks.reversed() {
                let activity = ChatTurnCollapse.activity(of: call)
                let isAnswered = call.result != nil || !call.resultImages.isEmpty
                if pending == nil, !isAnswered { pending = activity }
                newestFirst.append(ChatTurnCollapse.Call(id: call.id, activity: activity, isAnswered: isAnswered))
                if newestFirst.count == Self.callLimit { break scan }
            }
        }
        activity = pending ?? .working
        calls = newestFirst.reversed()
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
        let work = subagent.liveWork
        if let paced = subagentPacers[subagent.id], paced.work == work { return paced.pacer }
        var pacer = subagentPacers[subagent.id]?.pacer ?? ChatActivityPacer()
        pacer.receive(
            work.activity,
            calls: work.calls,
            turn: subagent.id,
            startedAt: subagent.transcript.startedAt,
            at: now
        )
        subagentPacers[subagent.id] = (work, pacer)
        return pacer
    }

    /// Drops the pacers of subagents no longer working. A row drops its own
    /// when it renders one stopped, but a folded section renders no rows.
    static func keepSubagentPacers(tabID: UUID, working ids: Set<String>) {
        guard let pacing = existing(tabID: tabID) else { return }
        pacing.subagentPacers = pacing.subagentPacers.filter { ids.contains($0.key) }
    }
}
