import Foundation

/// Folds a turn's work behind one row: what the turn is doing while it
/// works, then "Worked for 1m 34s".
///
/// A turn is everything between one message the user sent
/// (`ChatMessage.isSentByUser`) and the next. Its work is everything the
/// agent did on the way to its reply: thinking, tool calls, subagents and the
/// text between them. Collapsed, the turn shows the toggle row and then only
/// what the reader still needs: the replies, notices, the questions and
/// plans the user answered, and the lines the transcript records under the
/// user's role without the user sending them, such as a skill's body or a
/// background task reporting back.
///
/// The toggle row is a piece of its own, and the work stays ordinary pieces
/// after it that a collapsed turn simply never builds. So a collapsed turn
/// costs one row, and expanding it inserts rows below the toggle rather than
/// growing it. `docs/chat-list.md` has the design.
enum ChatTurnCollapse {
    /// What the reader asked for, on top of the default.
    struct Policy: Equatable {
        /// Off where a list shows no turns, such as a page over the chat.
        var isEnabled = true
        /// `AppSettings.collapsesFinishedTurns`, which covers live turns too.
        var collapsesFinishedTurns = true
        /// Turns the reader expanded (true) or collapsed (false) by hand,
        /// keyed by turn.
        var overrides: [String: Bool] = [:]

        static let disabled = Policy(isEnabled: false)

        func mayFoldDifferently(than other: Policy, turn key: String) -> Bool {
            isEnabled != other.isEnabled
                || collapsesFinishedTurns != other.collapsesFinishedTurns
                || overrides[key] != other.overrides[key]
        }
    }

    /// One build's turns, as the splitter consumes them.
    ///
    /// The newest turn is kept apart from the rest, because it is the only
    /// one a streamed delta changes: `PlanCache` replaces just that layer
    /// and leaves the other untouched.
    struct Plan: Equatable {
        var earlier = Turns()
        var newest = Turns()

        static let empty = Plan()

        func member(_ messageID: String) -> Member? {
            newest.members[messageID] ?? earlier.members[messageID]
        }

        /// The toggle row a turn opens with, before `messageID`, the turn's
        /// first message.
        func toggle(before messageID: String) -> Toggle? {
            newest.toggles[messageID] ?? earlier.toggles[messageID]
        }

        /// The live turn's collapsed row says what the turn is doing, so the
        /// list draws no working indicator of its own.
        var suppressesWorkingIndicator: Bool {
            newest.toggles.values.contains { $0.activity != nil && !$0.isExpanded }
        }

        /// The messages of every turn `old` may have folded differently.
        func messageIDs(toggledSince old: Policy, by new: Policy) -> Set<String> {
            guard old != new else { return [] }
            let all = earlier.members.merging(newest.members) { $1 }
            return Set(all.lazy.filter { new.mayFoldDifferently(than: old, turn: $0.value.turnKey) }.map(\.key))
        }

        /// The messages of every finished turn. Their reveal is over, so a
        /// collapse or expand that changes their length jumps rather than
        /// revealing again.
        var finishedMessageIDs: Set<String> {
            earlier.finishedMessageIDs.union(newest.finishedMessageIDs)
        }
    }

    struct Turns: Equatable {
        /// Every message in a turn's work, by id.
        var members: [String: Member] = [:]
        /// The toggle row each turn opens with, keyed by the id of the
        /// turn's first message.
        var toggles: [String: Toggle] = [:]
        var finishedMessageIDs: Set<String> = []
    }

    struct Member: Equatable {
        var turnKey: String
        /// Block indices the collapsed turn leaves out. Empty while the turn
        /// is expanded.
        var hiddenBlocks: IndexSet = []
        /// Every block the message draws is hidden, so the splitter skips it.
        var isHidden = false
    }

    struct Toggle: Equatable {
        var turnKey: String
        var isExpanded: Bool
        /// Set once the turn has stopped working.
        var duration: TimeInterval?
        /// What the live turn is doing. Nil once it has stopped.
        var activity: Activity?
        /// When the live turn's opening message was sent, which its clock
        /// counts from. Not the tab's working clock: answering a permission
        /// prompt restarts that mid-turn.
        var startedAt: Date?
    }

    /// What a live turn is doing, as its row names it. The working verb and
    /// the clock are the view's, since they change with time alone.
    enum Activity: Equatable {
        case waitingOnSubagents
        /// Paused on a permission prompt, a question or a plan.
        case waitingForYou
        /// A tool call still waiting on its result.
        case tool(name: String, detail: String?)
        case working

        /// The activity for the control server, which can't read the verb.
        var controlDescription: String {
            switch self {
            case .waitingOnSubagents: "waiting on subagents"
            case .waitingForYou: "waiting for you"
            case .tool(let name, let detail): detail.map { "\(name): \($0)" } ?? name
            case .working: "working"
            }
        }
    }

    /// The turns of `messages`.
    ///
    /// Every turn with work to hide gets a toggle row, and starts collapsed
    /// while the setting is on, live or finished, so finishing never moves
    /// it. A turn is finished once nothing will write to it again. While the
    /// task works or waits on the user, the last turn is still being written
    /// unless a message the user sent follows it, an optimistic row or an
    /// interruption included: the work under way then belongs to that
    /// message. Only the newest turn names an activity.
    static func plan(
        for messages: [ChatMessage],
        status: TaskStatus,
        policy: Policy
    ) -> Plan {
        guard policy.isEnabled else { return .empty }
        let opensTurn = turnOpeners(in: messages)
        guard let newestOpener = messages.lastIndex(where: opensTurn) else { return .empty }
        var plan = Plan()
        for run in workRuns(in: messages, opensTurn: opensTurn) where run.lowerBound <= newestOpener {
            add(run, of: messages, isNewest: false, status: status, policy: policy, to: &plan.earlier)
        }
        plan.newest = newestTurn(of: messages, openedAt: newestOpener, status: status, policy: policy)
        return plan
    }

    /// The turn after the last message that opens one, which nothing follows.
    fileprivate static func newestTurn(
        of messages: [ChatMessage],
        openedAt opener: Int,
        status: TaskStatus,
        policy: Policy
    ) -> Turns {
        var turns = Turns()
        guard opener + 1 < messages.count else { return turns }
        add(opener + 1..<messages.count, of: messages, isNewest: true, status: status, policy: policy, to: &turns)
        return turns
    }

    private static func add(
        _ run: Range<Int>,
        of messages: [ChatMessage],
        isNewest: Bool,
        status: TaskStatus,
        policy: Policy,
        to turns: inout Turns
    ) {
        let opener = messages[run.lowerBound - 1]
        let key = opener.id
        let work = messages[run]
        let isFollowedByUser = run.upperBound < messages.count
        let isActive = status.isActive || status.wantsAttention
        let isFinished = !work.contains(where: \.isLive) && !(isActive && !isFollowedByUser)
        let isExpanded = policy.overrides[key] ?? !policy.collapsesFinishedTurns
        let hidden = hiddenBlocks(in: work)
        for message in work {
            var member = Member(turnKey: key)
            if !isExpanded, let blocks = hidden[message.id] {
                member.hiddenBlocks = blocks
                member.isHidden = message.blocks.indices.allSatisfy {
                    blocks.contains($0) || !ChatBlockSpacing.isRendered(message.blocks[$0])
                }
            }
            turns.members[message.id] = member
        }
        guard !hidden.isEmpty else { return }
        // An earlier turn still streaming its reply has stopped working: the
        // user's next message already follows it.
        let activity = isFinished || !isNewest ? nil : activity(of: work, status: status)
        turns.toggles[messages[run.lowerBound].id] = Toggle(
            turnKey: key,
            isExpanded: isExpanded,
            duration: activity == nil ? duration(from: opener, through: work) : nil,
            activity: activity,
            startedAt: activity == nil ? nil : opener.timestamp
        )
        if isFinished { turns.finishedMessageIDs.formUnion(work.map(\.id)) }
    }

    /// What the live turn's row names, most pressing first.
    static func activity(of work: ArraySlice<ChatMessage>, status: TaskStatus) -> Activity {
        if status == .waitingOnSubagents { return .waitingOnSubagents }
        if status.wantsAttention { return .waitingForYou }
        if let call = lastToolCall(in: work), call.result == nil, call.resultImages.isEmpty {
            if let description = call.summary.description { return .tool(name: description, detail: nil) }
            return .tool(name: call.summary.name, detail: call.summary.shortDetail)
        }
        return .working
    }

    private static func lastToolCall(in work: ArraySlice<ChatMessage>) -> ToolCall? {
        for message in work.reversed() where message.role == .assistant {
            for case .toolCall(let call) in message.blocks.reversed() { return call }
        }
        return nil
    }

    /// Whether a message opens a turn: one the user sent, except an
    /// optimistic row at the end that the transcript already holds a reply
    /// newer than. That row sits after the whole transcript, because it has
    /// no anchor or the transcript holds none of its anchors, so the CLI has
    /// taken it in, under a row its text does not match or under none, and
    /// it joins the newest turn as a line under the user's role until its
    /// session retires it. An anchored row sits where it was sent, so newer
    /// work lands below it and it opens a turn until it is replaced or
    /// retired.
    static func turnOpeners(in messages: [ChatMessage]) -> (ChatMessage) -> Bool {
        let repliedAt = messages.reversed().first { $0.role == .assistant && $0.timestamp != nil }?.timestamp
        return { message in
            guard message.isSentByUser else { return false }
            guard !message.isAnchored, let repliedAt, let sentAt = message.timestamp,
                  OptimisticRow.isOptimistic(messageID: message.id) else { return true }
            return sentAt >= repliedAt
        }
    }

    /// The turn a message's work belongs to, for a caller that must expand
    /// it before showing the message. Nil for a message the user sent, which
    /// no turn hides.
    static func turnKey(containing messageID: String, in messages: [ChatMessage]) -> String? {
        let opensTurn = turnOpeners(in: messages)
        guard let index = messages.firstIndex(where: { $0.id == messageID }),
              !opensTurn(messages[index]) else { return nil }
        guard let opener = messages[..<index].last(where: opensTurn) else { return nil }
        return opener.id
    }

    static func toggleID(_ key: String) -> String { "\(key)/turn" }

    static func label(duration: TimeInterval?) -> String {
        guard let duration else { return "Worked" }
        return "Worked for \(formatted(duration))"
    }

    /// Precise to the second, unlike `ElapsedTime`'s live clock: this is
    /// written once, so there is no redraw to save.
    static func formatted(_ duration: TimeInterval) -> String {
        let seconds = Int(max(duration, 0).rounded())
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 {
            let remainder = seconds % 60
            return remainder == 0 ? "\(minutes)m" : "\(minutes)m \(remainder)s"
        }
        let hours = minutes / 60
        let remainder = minutes % 60
        return remainder == 0 ? "\(hours)h" : "\(hours)h \(remainder)m"
    }

    /// From the message that opened the turn to the last of the agent's
    /// messages in it. A line the user did not send, such as a background
    /// task reporting back after the reply, is not the agent working. Nil
    /// where either end has no time.
    static func duration(from opener: ChatMessage, through work: ArraySlice<ChatMessage>) -> TimeInterval? {
        guard let start = opener.timestamp,
              let end = work.lazy.filter({ $0.role != .user }).compactMap(\.timestamp).max()
        else { return nil }
        return max(0, end.timeIntervalSince(start))
    }

    /// Each run of messages between a message that opens a turn and the next.
    private static func workRuns(in messages: [ChatMessage], opensTurn: (ChatMessage) -> Bool) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var opener: Int?
        for (index, message) in messages.enumerated() where opensTurn(message) {
            if let opener, opener + 1 < index { runs.append(opener + 1..<index) }
            opener = index
        }
        if let opener, opener + 1 < messages.count { runs.append(opener + 1..<messages.count) }
        return runs
    }

    /// The blocks a collapsed turn hides, per message, leaving out messages
    /// that hide none.
    ///
    /// Kept: each reply (the closing run of text and images of the last
    /// assistant message before a user-role line, and of the turn's last
    /// one), every notice, every question or plan, which was the user's turn
    /// to answer, and every user-role line. A background task waking the
    /// agent arrives as such a line, so the reply the reader read before it
    /// stays beside the one after. User-role lines draw as one-line markers,
    /// and some are the output of a command the user ran, which the user
    /// asked to see. A stretch that ends without text, such as one
    /// interrupted mid-call or one that loads a skill, keeps no reply.
    static func hiddenBlocks(in work: ArraySlice<ChatMessage>) -> [String: IndexSet] {
        let replyIDs = replyIDs(in: work)
        var result: [String: IndexSet] = [:]
        for message in work where message.role == .assistant {
            let replyStart = replyIDs.contains(message.id) ? finalReplyStart(of: message.blocks) : message.blocks.count
            var hidden = IndexSet()
            for (index, block) in message.blocks.enumerated()
            where index < replyStart && ChatBlockSpacing.isRendered(block) && !isKept(block) {
                hidden.insert(index)
            }
            if !hidden.isEmpty { result[message.id] = hidden }
        }
        return result
    }

    /// The last assistant message before each user-role line, and the last
    /// one of all.
    private static func replyIDs(in work: ArraySlice<ChatMessage>) -> Set<String> {
        var ids: Set<String> = []
        var lastAssistant: String?
        for message in work {
            switch message.role {
            case .assistant: lastAssistant = message.id
            case .user:
                if let lastAssistant { ids.insert(lastAssistant) }
                lastAssistant = nil
            case .notice: break
            }
        }
        if let lastAssistant { ids.insert(lastAssistant) }
        return ids
    }

    /// Where the closing run of text and images begins, skipping blocks that
    /// draw nothing.
    private static func finalReplyStart(of blocks: [ChatBlock]) -> Int {
        var start = blocks.count
        for index in blocks.indices.reversed() {
            switch blocks[index] {
            case .markdown, .image: start = index
            default:
                guard !ChatBlockSpacing.isRendered(blocks[index]) else { return start }
            }
        }
        return start
    }

    private static func isKept(_ block: ChatBlock) -> Bool {
        switch block {
        case .notice: true
        case .toolCall(let call): call.interactive != nil
        default: false
        }
    }
}

extension ChatTurnCollapse {
    /// Plans a tab's turns across rebuilds. While the newest turn streams,
    /// everything before its opening message is unchanged, so only that turn
    /// is planned again.
    final class PlanCache {
        private var built: (messages: [ChatMessage], opener: Int, policy: Policy, plan: Plan)?

        func plan(for messages: [ChatMessage], status: TaskStatus, policy: Policy) -> Plan {
            guard policy.isEnabled, let opener = messages.lastIndex(where: ChatTurnCollapse.turnOpeners(in: messages)) else {
                built = nil
                return .empty
            }
            var plan: Plan
            if let built, built.opener == opener, built.policy == policy,
               built.messages[...opener] == messages[...opener] {
                plan = built.plan
                plan.newest = ChatTurnCollapse.newestTurn(of: messages, openedAt: opener, status: status, policy: policy)
            } else {
                plan = ChatTurnCollapse.plan(for: messages, status: status, policy: policy)
            }
            built = (messages, opener, policy, plan)
            return plan
        }
    }
}
