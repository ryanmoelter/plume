import Foundation

/// Folds a finished turn's work behind one "Worked for 1m 34s" row.
///
/// A turn is the run of assistant and notice messages after a user message.
/// Its work is everything the agent did on the way to its reply: thinking,
/// tool calls, subagents and the text between them. Collapsed, the turn shows
/// the toggle row and then only what the reader still needs: the final reply,
/// notices, and the questions and plans the user answered.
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
        /// `AppSettings.collapsesFinishedTurns`.
        var collapsesFinishedTurns = true
        /// Turns the reader expanded (true) or collapsed (false) by hand,
        /// keyed by turn.
        var overrides: [String: Bool] = [:]

        static let disabled = Policy(isEnabled: false)
    }

    /// One build's turns, as the splitter consumes them.
    struct Plan: Equatable {
        /// Every message in a turn's work, by id.
        var members: [String: Member] = [:]
        /// The toggle row each finished turn opens with, keyed by the id of
        /// the turn's first message.
        var toggles: [String: Toggle] = [:]
        /// The messages of every finished turn. Their reveal is over, so a
        /// collapse or expand that changes their length jumps rather than
        /// revealing again.
        var finishedMessageIDs: Set<String> = []

        static let empty = Plan()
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
        var duration: TimeInterval?
    }

    /// The turns of `messages`.
    ///
    /// A turn is finished once nothing will write to it again. Only a
    /// finished turn gets a toggle row. While the task works or waits on the
    /// user, the turn no transcript message follows is still being written,
    /// unless all of it predates `workStartedAt`: then the work under way is
    /// a new prompt's, sent and not yet in the transcript.
    ///
    /// A finished turn starts collapsed once a later user message follows
    /// it, a sent one not yet in the transcript included. So the newest turn
    /// stays open while the reader reads its reply, and folds away as the
    /// next prompt is sent, while the send scroll moves the reader off it.
    static func plan(
        for messages: [ChatMessage],
        status: TaskStatus,
        workStartedAt: Date? = nil,
        policy: Policy
    ) -> Plan {
        guard policy.isEnabled else { return .empty }
        var plan = Plan()
        let isActive = status.isActive || status.wantsAttention
        for run in workRuns(in: messages) {
            let opener = messages[run.lowerBound - 1]
            let key = opener.id
            let work = messages[run]
            let isTrailing = !messages[run.upperBound...].contains {
                $0.role == .user && !OptimisticRow.isOptimistic(messageID: $0.id)
            }
            let isFinished = !work.contains(where: \.isLive)
                && !(isActive && isTrailing && !predates(work, workStartedAt))
            let isFollowedByUser = run.upperBound < messages.count
            let defaultExpanded = !(policy.collapsesFinishedTurns && isFollowedByUser)
            let isExpanded = !isFinished || (policy.overrides[key] ?? defaultExpanded)
            let hidden = hiddenBlocks(in: work)
            for message in work {
                var member = Member(turnKey: key)
                if !isExpanded, let blocks = hidden[message.id] {
                    member.hiddenBlocks = blocks
                    member.isHidden = message.blocks.indices.allSatisfy {
                        blocks.contains($0) || !ChatBlockSpacing.isRendered(message.blocks[$0])
                    }
                }
                plan.members[message.id] = member
            }
            guard isFinished, !hidden.isEmpty else { continue }
            plan.toggles[messages[run.lowerBound].id] = Toggle(
                turnKey: key,
                isExpanded: isExpanded,
                duration: duration(from: opener, through: work)
            )
            plan.finishedMessageIDs.formUnion(work.map(\.id))
        }
        return plan
    }

    /// The turn a message's work belongs to, for a caller that must expand
    /// it before showing the message. Nil for a user message, which no turn
    /// hides.
    static func turnKey(containing messageID: String, in messages: [ChatMessage]) -> String? {
        guard let index = messages.firstIndex(where: { $0.id == messageID }),
              messages[index].role != .user else { return nil }
        guard let opener = messages[..<index].last(where: { $0.role == .user }) else { return nil }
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

    /// From the message that opened the turn to the last message in it.
    /// Nil where either end has no time.
    static func duration(from opener: ChatMessage, through work: ArraySlice<ChatMessage>) -> TimeInterval? {
        guard let start = opener.timestamp, let end = work.compactMap(\.timestamp).max() else { return nil }
        return max(0, end.timeIntervalSince(start))
    }

    private static func predates(_ work: ArraySlice<ChatMessage>, _ start: Date?) -> Bool {
        guard let start, let last = work.compactMap(\.timestamp).max() else { return false }
        return last < start
    }

    /// Each run of assistant and notice messages that follows a user message.
    private static func workRuns(in messages: [ChatMessage]) -> [Range<Int>] {
        var runs: [Range<Int>] = []
        var start: Int?
        for (index, message) in messages.enumerated() {
            if message.role == .user {
                if let open = start { runs.append(open..<index) }
                start = nil
            } else if start == nil, index > 0, messages[index - 1].role == .user {
                start = index
            }
        }
        if let open = start { runs.append(open..<messages.count) }
        return runs
    }

    /// The blocks a collapsed turn hides, per message, leaving out messages
    /// that hide none.
    ///
    /// Kept: the final reply (the last assistant message's closing run of
    /// text and images), every notice, and every question or plan, which
    /// was the user's turn to answer. A turn that ends without text, such
    /// as one interrupted mid-call, keeps no reply.
    static func hiddenBlocks(in work: ArraySlice<ChatMessage>) -> [String: IndexSet] {
        let finalID = work.last(where: { $0.role == .assistant })?.id
        var result: [String: IndexSet] = [:]
        for message in work where message.role == .assistant {
            let replyStart = message.id == finalID ? finalReplyStart(of: message.blocks) : message.blocks.count
            var hidden = IndexSet()
            for (index, block) in message.blocks.enumerated()
            where index < replyStart && ChatBlockSpacing.isRendered(block) && !isKept(block) {
                hidden.insert(index)
            }
            if !hidden.isEmpty { result[message.id] = hidden }
        }
        return result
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
