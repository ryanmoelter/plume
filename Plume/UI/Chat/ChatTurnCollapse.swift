import Foundation

/// Folds a turn's work behind one row: what the turn is doing while it
/// works, then "Worked for 1m 34s".
///
/// A turn is a stretch of work that ends when the agent pauses. A message
/// the user sent (`ChatMessage.isSentByUser`) always opens one, and any other
/// input, such as a background task reporting back or another agent's
/// message, opens one when it arrives after a pause (`ChatMessage.endsTurn`).
/// Its work is everything the agent did on the way to its reply: thinking,
/// tool calls, subagents and the text between them. Collapsed, the turn shows
/// the toggle row and then only what the reader still needs: the final
/// reply, notices, the questions and plans the user answered, the subagents
/// it started, the images and videos it showed, and what the user sent
/// mid-turn.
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
        /// When the user sent each turn whose optimistic row the transcript's
        /// copy replaced, keyed by the copy. The turn counts from it rather
        /// than from when the CLI took the copy in, so its clock never jumps
        /// back at the swap.
        var sentAt: [String: Date] = [:]

        static let disabled = Policy(isEnabled: false)

        /// Renames turns, old key to new.
        mutating func moveOverrides(_ moves: [String: String]) {
            for (old, new) in moves {
                if let value = overrides.removeValue(forKey: old) { overrides[new] = value }
            }
        }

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

        /// When the newest turn's opening message arrived, while the tab
        /// works or waits on the user, so every clock of the turn counts from
        /// it. Nil once it is over, or where that message has no time.
        var liveTurnStartedAt: Date? { newest.liveStartedAt }

        /// When the newest turn ended, while only its subagents still work,
        /// so the waiting indicator after it counts from there.
        var subagentWaitStartedAt: Date? { newest.subagentWaitStartedAt }

        /// The live turn's collapsed row says what the turn is doing, so the
        /// list draws no working indicator of its own. Nor does a turn whose
        /// reply ended it, while the tab catches up: its row already reads
        /// "Worked for".
        var suppressesWorkingIndicator: Bool {
            newest.isEndedByReply || newest.toggles.values.contains { $0.activity != nil && !$0.isExpanded }
        }

        /// The messages of every turn `old` may have folded differently.
        func messageIDs(toggledSince old: Policy, by new: Policy) -> Set<String> {
            guard old != new else { return [] }
            let all = earlier.members.merging(newest.members) { $1 }
            return Set(all.lazy.filter { new.mayFoldDifferently(than: old, turn: $0.value.turnKey) }.map(\.key))
        }

        /// The blocks each message's collapsed turn hides, leaving out
        /// messages that hide none.
        var hiddenBlocks: [String: IndexSet] {
            var result: [String: IndexSet] = [:]
            for (id, member) in earlier.members where !member.hiddenBlocks.isEmpty { result[id] = member.hiddenBlocks }
            for (id, member) in newest.members where !member.hiddenBlocks.isEmpty { result[id] = member.hiddenBlocks }
            return result
        }

        /// The messages of every finished turn. Their reveal is over, so a
        /// collapse or expand that changes their length jumps rather than
        /// revealing again.
        var finishedMessageIDs: Set<String> {
            earlier.finishedMessageIDs.union(newest.finishedMessageIDs)
        }

        /// Moves the live turn's clock up to `workStartedAt`, the tab's
        /// working clock, where the turn had ended before the work under
        /// way: the transcript has yet to write what woke the agent, so the
        /// turn's opening message is old. A turn that had not ended keeps
        /// its start, since answering a permission prompt restarts the tab's
        /// clock mid-turn.
        mutating func anchorLiveClock(workStartedAt: Date?) {
            guard newest.liveTurnHadPaused, let workStartedAt, let started = newest.liveStartedAt,
                  workStartedAt > started else { return }
            newest.liveStartedAt = workStartedAt
            for (id, toggle) in newest.toggles where toggle.startedAt != nil {
                newest.toggles[id]?.startedAt = workStartedAt
            }
        }
    }

    struct Turns: Equatable {
        /// Every message in a turn's work, by id.
        var members: [String: Member] = [:]
        /// The toggle row each turn opens with, keyed by the id of the
        /// turn's first message.
        var toggles: [String: Toggle] = [:]
        var finishedMessageIDs: Set<String> = []
        var liveStartedAt: Date?
        var subagentWaitStartedAt: Date?
        /// The live turn's latest finished assistant message ended the turn,
        /// or it has none. Not `pauses`: a row ending in text can land just
        /// before the row with its call. See `Plan.anchorLiveClock`.
        var liveTurnHadPaused = false
        /// The newest turn has a row, and its reply ended it before the tab
        /// stopped working.
        var isEndedByReply = false
        /// Every call the live turn has made, in order, answered or not, for
        /// `ChatActivityPacer`. Empty once the turn has stopped.
        var liveCalls: [Call] = []
    }

    /// One call of the live turn, as its row would name it.
    nonisolated struct Call: Equatable, Sendable {
        var id: String
        var activity: Activity
        var isAnswered = false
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
        /// Paces the activity the row shows. Set by `ChatActivityPacing`;
        /// nil shows `activity` as it is.
        var pacer: ChatActivityPacer?
        /// The on-device summary of the turn. Set by `ChatTurnSummaries`.
        var summary: TurnSummaryDisplay?

        /// A live turn's work grows at the bottom, so a reader following
        /// the bottom keeps following it; any other turn holds the reader
        /// on its toggle row.
        var holdsReaderOnToggle: Bool { activity == nil }
    }

    /// What a live turn is doing, as its row names it. The working verb and
    /// the clock are the view's, since they change with time alone.
    nonisolated enum Activity: Equatable, Sendable {
        /// Paused on a permission prompt, a question or a plan.
        case waitingForYou
        /// A tool call still waiting on its result.
        case tool(name: String, detail: String?)
        /// A tool call that described itself, still waiting on its result.
        case describedTool(name: String, description: String)
        case working

        /// What the row reads for a tool call. Nil for the other states,
        /// which the row words itself.
        var toolLabel: String? {
            switch self {
            case .tool(let name, let detail): detail.map { "\(name): \($0)" } ?? name
            case .describedTool(_, let description): description
            case .waitingForYou, .working: nil
            }
        }

        /// The activity for the control server, which can't read the verb.
        var controlDescription: String {
            switch self {
            case .waitingForYou: "waiting for you"
            case .tool, .describedTool: toolLabel ?? ""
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
    /// unless a message that opens a turn follows it, an optimistic row or an
    /// interruption included: the work under way then belongs to that
    /// message. Only the newest turn names an activity.
    ///
    /// `replyIsFinal` says the tab's turn has ended though `status` still
    /// holds it open, as `ChatMessageList` does while a reply reveals.
    /// `workStartedAt` is the tab's working clock.
    static func plan(
        for messages: [ChatMessage],
        status: TaskStatus,
        policy: Policy,
        replyIsFinal: Bool = false,
        workStartedAt: Date? = nil
    ) -> Plan {
        guard policy.isEnabled else { return .empty }
        let openers = openerIndices(in: messages)
        guard let newestOpener = openers.last else { return .empty }
        var plan = Plan()
        for (opener, run) in workRuns(between: openers, in: messages) where opener < newestOpener {
            add(run, openedAt: opener, of: messages, isNewest: false, status: status, policy: policy, replyIsFinal: true, to: &plan.earlier)
        }
        plan.newest = newestTurn(
            of: messages, openedAt: newestOpener, status: status, policy: policy,
            replyIsFinal: replyIsFinal, workStartedAt: workStartedAt
        )
        return plan
    }

    /// The turn after the last message that opens one, which nothing follows.
    fileprivate static func newestTurn(
        of messages: [ChatMessage],
        openedAt opener: Int,
        status: TaskStatus,
        policy: Policy,
        replyIsFinal: Bool,
        workStartedAt: Date?
    ) -> Turns {
        var turns = Turns()
        let ending = ending(of: messages[(opener + 1)...], status: status, workStartedAt: workStartedAt)
        if holdsTurnOpen(status), ending == .open {
            turns.liveStartedAt = policy.sentAt[messages[opener].id] ?? messages[opener].timestamp
            let latest = messages[(opener + 1)...].last { $0.role == .assistant && !$0.isLive }
            turns.liveTurnHadPaused = latest.map(\.endsTurn) ?? true
        }
        if status == .waitingOnSubagents { turns.subagentWaitStartedAt = lastWrite(of: messages[opener...]) }
        let start = workStart(openedAt: opener, in: messages)
        guard start < messages.count else { return turns }
        add(
            start..<messages.count, openedAt: opener, of: messages, isNewest: true,
            status: status, policy: policy, replyIsFinal: replyIsFinal, ending: ending, to: &turns
        )
        return turns
    }

    private static func add(
        _ run: Range<Int>,
        openedAt openerIndex: Int,
        of messages: [ChatMessage],
        isNewest: Bool,
        status: TaskStatus,
        policy: Policy,
        replyIsFinal: Bool,
        ending: Ending = .open,
        to turns: inout Turns
    ) {
        let opener = messages[openerIndex]
        let key = opener.id
        let work = messages[run]
        let isFollowedByOpener = run.upperBound < messages.count
        let isActive = holdsTurnOpen(status)
        let isFinished = ending == .paused
            || !work.contains(where: \.isLive) && !(isActive && !isFollowedByOpener)
        let isExpanded = policy.overrides[key] ?? !policy.collapsesFinishedTurns
        let folded = fold(
            of: work,
            replyIsFinal: isFinished || replyIsFinal,
            keepsPendingCall: isNewest && !isFinished && status.wantsAttention
        )
        let start = policy.sentAt[key] ?? opener.timestamp
        // A turn with no row has nothing to show hidden blocks again.
        let hidden = folded.hidesWork ? folded.hiddenBlocks : [:]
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
        guard folded.hidesWork else { return }
        // An earlier turn still streaming its reply has stopped working: the
        // next turn already follows it. So has one whose reply ended it, though
        // the tab may not have said so yet, and one whose reply the list holds
        // open while it reveals.
        let hasStopped = isFinished || !isNewest || ending == .endedByReply || replyIsFinal
        let activity = hasStopped ? nil : activity(of: work, status: status)
        turns.toggles[messages[run.lowerBound].id] = Toggle(
            turnKey: key,
            isExpanded: isExpanded,
            duration: activity == nil ? duration(from: start, through: work) : nil,
            activity: activity,
            startedAt: activity == nil ? nil : start
        )
        if isNewest, activity == nil, !isFinished { turns.isEndedByReply = true }
        if activity != nil { turns.liveCalls = calls(in: work) }
        if isFinished { turns.finishedMessageIDs.formUnion(work.map(\.id)) }
    }

    /// How the newest turn stands while the tab reads working.
    enum Ending: Equatable {
        case open
        /// Its newest row ended it, so its label and clock stop there rather
        /// than when the tab reports the turn over, which can be a second
        /// later. The row stands in for the working indicator meanwhile.
        case endedByReply
        /// It paused before the tab started working: the transcript has yet
        /// to write what woke the agent. The turn stays finished, and the
        /// working indicator shows the new work until its opener lands.
        case paused
    }

    /// A row ending in text pauses only once the tab started working after
    /// it, since otherwise it can land just before the row with its call.
    static func ending(of work: ArraySlice<ChatMessage>, status: TaskStatus, workStartedAt: Date?) -> Ending {
        guard status == .working, !work.contains(where: \.isLive),
              let latest = work.last(where: { $0.role == .assistant }) else { return .open }
        let restartedAfter = workStartedAt.flatMap { start in
            (latest.lastWrittenAt ?? latest.timestamp).map { start > $0 }
        } ?? false
        if latest.endsTurn { return restartedAfter ? .paused : .endedByReply }
        return restartedAfter && pauses(latest) ? .paused : .open
    }

    /// Whether `status` leaves the tab's own turn open. Subagents still
    /// working after the turn's end do not: the turn closes, and the wait
    /// shows after it as the working indicator.
    static func holdsTurnOpen(_ status: TaskStatus) -> Bool {
        status == .working || status.wantsAttention
    }

    /// What the live turn's row names, most pressing first.
    static func activity(of work: ArraySlice<ChatMessage>, status: TaskStatus) -> Activity {
        if status.wantsAttention { return .waitingForYou }
        return newestUnansweredCall(in: work).map(activity(of:)) ?? .working
    }

    /// Every call `work` made, in order, for `ChatActivityPacer`.
    static func calls(in work: ArraySlice<ChatMessage>) -> [Call] {
        work.flatMap { message in
            message.role != .assistant ? [] : message.blocks.compactMap { block -> Call? in
                guard case .toolCall(let call) = block else { return nil }
                return Call(
                    id: call.id,
                    activity: activity(of: call),
                    isAnswered: call.result != nil || !call.resultImages.isEmpty
                )
            }
        }
    }

    nonisolated static func activity(of call: ToolCall) -> Activity {
        if let description = call.summary.description {
            return .describedTool(name: call.summary.name, description: description)
        }
        return .tool(name: call.summary.name, detail: call.summary.shortDetail)
    }

    /// Across the whole turn, since a quick call can answer after a long
    /// one that is still running beside it.
    private static func newestUnansweredCall(in work: ArraySlice<ChatMessage>) -> ToolCall? {
        for message in work.reversed() where message.role == .assistant {
            for case .toolCall(let call) in message.blocks.reversed() where call.result == nil && call.resultImages.isEmpty {
                return call
            }
        }
        return nil
    }

    /// The indices of the messages that open a turn.
    ///
    /// A message the user sent opens one, except an optimistic row at the end
    /// that the transcript already holds a reply newer than (`sentRowOpens`).
    /// Any other user-role input opens one only after the agent paused
    /// (`pauses`), or an interruption cut it off. Input that lands before the
    /// pause, which arrives after tool results rather than after text, joins
    /// the turn under way.
    static func openerIndices(in messages: [ChatMessage]) -> [Int] {
        let sentRowOpens = sentRowOpens(in: messages)
        var openers: [Int] = []
        var isPaused = false
        for (index, message) in messages.enumerated() {
            if message.isSentByUser {
                if sentRowOpens(message) {
                    openers.append(index)
                    isPaused = message.isInterruption
                }
                continue
            }
            switch message.role {
            case .assistant:
                isPaused = pauses(message)
            case .user where isPaused:
                openers.append(index)
                isPaused = false
            case .user, .notice:
                break
            }
        }
        return openers
    }

    /// Whether the agent paused after `message`: it ended its turn, or it
    /// ends in text with no call left to answer. The second covers a closing
    /// row written with `stop_reason: null` and a Codex agent message with no
    /// `phase`, since text ends a turn only when nothing follows it.
    nonisolated static func pauses(_ message: ChatMessage) -> Bool {
        guard message.role == .assistant else { return false }
        if message.endsTurn { return true }
        guard message.stopReason != "tool_use" else { return false }
        for block in message.blocks.reversed() {
            switch block {
            case .markdown, .image:
                return !message.blocks.contains { block in
                    if case .toolCall(let call) = block { return call.result == nil && call.resultImages.isEmpty }
                    return false
                }
            default:
                guard !ChatBlockSpacing.isRendered(block) else { return false }
            }
        }
        return false
    }

    /// Whether a row the user sent opens a turn: every one, except an
    /// optimistic row at the end that the transcript already holds a reply
    /// newer than. That row sits after the whole transcript, because it has
    /// no anchor or the transcript holds none of its anchors, so the CLI has
    /// taken it in, under a row its text does not match or under none, and
    /// it joins the newest turn as a line under the user's role until its
    /// session retires it. An anchored row sits where it was sent, so newer
    /// work lands below it and it opens a turn until it is replaced or
    /// retired.
    private static func sentRowOpens(in messages: [ChatMessage]) -> (ChatMessage) -> Bool {
        let repliedAt = messages.reversed().first { $0.role == .assistant && $0.timestamp != nil }?.timestamp
        return { message in
            guard !message.isAnchored, let repliedAt, let sentAt = message.timestamp,
                  OptimisticRow.isOptimistic(messageID: message.id) else { return true }
            return sentAt >= repliedAt
        }
    }

    /// The turn a message's work belongs to, for a caller that must expand
    /// it before showing the message. Nil for a message that opens a turn,
    /// and for a slash command's expansion after it, which no turn hides.
    static func turnKey(containing messageID: String, in messages: [ChatMessage]) -> String? {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return nil }
        let openers = openerIndices(in: messages)
        guard !openers.contains(index), let opener = openers.last(where: { $0 < index }),
              index >= workStart(openedAt: opener, in: messages) else { return nil }
        return messages[opener].id
    }

    static func toggleID(_ key: String) -> String { "\(key)/turn" }

    static func label(duration: TimeInterval?) -> String {
        guard let duration else { return "Worked" }
        return "Worked for \(formatted(duration))"
    }

    /// Precise to the second, unlike `ElapsedTime`'s live clock: this is
    /// written once, so there is no redraw to save.
    static func formatted(_ duration: TimeInterval) -> String {
        let seconds = ElapsedTime.wholeSeconds(duration)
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

    /// From when the turn started to when the last of the agent's messages
    /// in it was written. Input that arrived mid-turn is not the agent
    /// working. Nil where either end has no time.
    static func duration(from start: Date?, through work: ArraySlice<ChatMessage>) -> TimeInterval? {
        guard let start, let end = lastWrite(of: work) else { return nil }
        return max(0, end.timeIntervalSince(start))
    }

    private static func lastWrite(of work: ArraySlice<ChatMessage>) -> Date? {
        work.lazy.filter { $0.role != .user }.compactMap { $0.lastWrittenAt ?? $0.timestamp }.max()
    }

    /// Each turn's work: the messages after its opener and the next.
    private static func workRuns(between openers: [Int], in messages: [ChatMessage]) -> [(opener: Int, run: Range<Int>)] {
        var runs: [(opener: Int, run: Range<Int>)] = []
        for (position, opener) in openers.enumerated() {
            let end = position + 1 < openers.count ? openers[position + 1] : messages.count
            let start = workStart(openedAt: opener, in: messages)
            if start < end { runs.append((opener, start..<end)) }
        }
        return runs
    }

    /// Where a turn's work begins: after its opener, and after the prompt or
    /// skill body Claude Code expands a slash command into, which belongs
    /// with the command above the turn's row.
    private static func workStart(openedAt opener: Int, in messages: [ChatMessage]) -> Int {
        let next = opener + 1
        guard next < messages.count, isCommandExpansion(messages[next], after: messages[opener]) else { return next }
        return next + 1
    }

    private static func isCommandExpansion(_ message: ChatMessage, after previous: ChatMessage) -> Bool {
        guard previous.slashCommandText != nil, message.role == .user,
              case .injected(let kind, _)? = message.blocks.first else { return false }
        switch kind {
        case .skill, .systemNote: return true
        default: return false
        }
    }

    /// What a collapsed turn hides.
    struct Fold: Equatable {
        /// Block indices per message, leaving out messages that hide none.
        var hiddenBlocks: [String: IndexSet] = [:]
        /// Whether the turn hides anything besides the text that may yet
        /// become its reply, which is what earns it a toggle row. A live
        /// turn that so far only writes text keeps the working indicator
        /// rather than gaining a row it loses once the text turns out final.
        var hidesWork = false
    }

    /// Kept: the final reply, every notice, every image the agent wrote and
    /// every image or video it sent with `SendUserFile` (not a tool's result
    /// screenshots, which are work), every question or plan, which
    /// was the user's turn to answer, every subagent launch, whose row
    /// tracks work that outlives the turn, and every user-role line but the
    /// agent's own traffic (`foldsInput`). The reply is the closing run of
    /// text and images of the message that ended the turn: the last to carry
    /// `end_turn`, or in a finished turn the last that `pauses`. Without one,
    /// a finished turn, such as one interrupted, keeps the closing text of
    /// its last assistant message, so a cut-off answer stays; a live turn
    /// keeps no text, since any of it may yet be followed by a tool call. With
    /// `keepsPendingCall`, the call the turn is parked on, the last block of
    /// its last message, stays too.
    static func fold(
        of work: ArraySlice<ChatMessage>,
        replyIsFinal: Bool,
        keepsPendingCall: Bool = false
    ) -> Fold {
        let last = work.last { $0.role == .assistant }
        let ending = endingMessage(of: work, replyIsFinal: replyIsFinal)
        let replyID = replyMessage(of: work, replyIsFinal: replyIsFinal)?.id
        var fold = Fold()
        let pendingMessageID = keepsPendingCall ? work.last.flatMap { $0.role == .assistant ? $0.id : nil } : nil
        for message in work where message.role == .assistant {
            let pendingIndex = message.id == pendingMessageID ? message.blocks.indices.last : nil
            let isCandidate = message.id == (ending ?? last)?.id
            let replyStart = isCandidate ? finalReplyStart(of: message.blocks) : message.blocks.count
            var hidden = IndexSet()
            for (index, block) in message.blocks.enumerated()
            where ChatBlockSpacing.isRendered(block) && !isKept(block) && index != pendingIndex {
                if index < replyStart {
                    hidden.insert(index)
                    fold.hidesWork = true
                } else if message.id != replyID {
                    hidden.insert(index)
                }
            }
            if !hidden.isEmpty { fold.hiddenBlocks[message.id] = hidden }
        }
        for message in work where message.role == .user {
            let hidden = IndexSet(message.blocks.indices.filter { index in
                guard case .injected(let kind, _) = message.blocks[index] else { return false }
                return foldsInput(kind)
            })
            guard !hidden.isEmpty else { continue }
            fold.hiddenBlocks[message.id] = hidden
            fold.hidesWork = true
        }
        return fold
    }

    /// The agent's own traffic: a skill it ran, messages and notes from other
    /// agents, and background tasks reporting back.
    private static func foldsInput(_ kind: InjectedContent) -> Bool {
        switch kind {
        case .skill, .agentMessage, .sideSessionEvent, .taskNotification: true
        default: false
        }
    }

    /// The message whose closing text is the turn's reply: the last to carry
    /// `end_turn`, or in a finished turn the last that `pauses`, else its
    /// last assistant message. Nil in a live turn with no `end_turn` yet.
    nonisolated static func replyMessage(
        of work: some BidirectionalCollection<ChatMessage>,
        replyIsFinal: Bool
    ) -> ChatMessage? {
        endingMessage(of: work, replyIsFinal: replyIsFinal)
            ?? (replyIsFinal ? work.last { $0.role == .assistant } : nil)
    }

    private nonisolated static func endingMessage(
        of work: some BidirectionalCollection<ChatMessage>,
        replyIsFinal: Bool
    ) -> ChatMessage? {
        work.last { $0.endsTurn || (replyIsFinal && pauses($0)) }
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
        case .notice, .image: true
        case .toolCall(let call): call.interactive != nil || call.directoryMove != nil || spawnsSubagent(call) || sharesMedia(call)
        default: false
        }
    }

    /// A `SendUserFile` call that went through with an image or a video: the
    /// agent showing the user something, which a tool's own screenshot
    /// result is not.
    private static func sharesMedia(_ call: ToolCall) -> Bool {
        guard !call.didFail, let sent = call.sentFiles else { return false }
        return !sent.inlineImages.isEmpty
            || sent.files.contains { MarkdownMedia.videoExtensions.contains($0.pathExtension.lowercased()) }
    }

    /// Codex names every collab call "Agent", its wait and close included,
    /// and records which tool it was only in the summary (`CodexItemStore`).
    private static func spawnsSubagent(_ call: ToolCall) -> Bool {
        guard ChatSubagentOpener.spawnToolNames.contains(call.name) else { return false }
        guard let detail = call.summary.detail, detail.hasPrefix("Agent(") else { return true }
        return detail == "Agent(spawnAgent)"
    }
}

extension ChatTurnCollapse {
    /// Plans a tab's turns across rebuilds. While the newest turn streams,
    /// everything before its opening message is unchanged, so only that turn
    /// is planned again.
    final class PlanCache {
        private var built: (messages: [ChatMessage], opener: Int, policy: Policy, plan: Plan)?

        func plan(
            for messages: [ChatMessage],
            status: TaskStatus,
            policy: Policy,
            replyIsFinal: Bool = false,
            workStartedAt: Date? = nil
        ) -> Plan {
            guard policy.isEnabled, let opener = ChatTurnCollapse.openerIndices(in: messages).last else {
                built = nil
                return .empty
            }
            var plan: Plan
            if let built, built.opener == opener, built.policy == policy,
               built.messages[...opener] == messages[...opener] {
                plan = built.plan
                plan.newest = ChatTurnCollapse.newestTurn(
                    of: messages, openedAt: opener, status: status, policy: policy,
                    replyIsFinal: replyIsFinal, workStartedAt: workStartedAt
                )
            } else {
                plan = ChatTurnCollapse.plan(
                    for: messages, status: status, policy: policy, replyIsFinal: replyIsFinal, workStartedAt: workStartedAt
                )
            }
            built = (messages, opener, policy, plan)
            return plan
        }
    }
}
