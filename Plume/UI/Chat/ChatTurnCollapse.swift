import Foundation

/// Folds a turn's work in two steps: while the turn works, behind a row per
/// run of work between its text; once it finishes, behind one row reading
/// "Worked for 1m 34s".
///
/// A turn is a stretch of work that ends when the agent pauses. A message
/// the user sent (`ChatMessage.isSentByUser`) always opens one, and any other
/// input, such as a background task reporting back or another agent's
/// message, opens one when it arrives after a pause (`ChatMessage.endsTurn`).
/// Its work is everything the agent did on the way to its reply: thinking,
/// tool calls, subagents and the text between them. A finished turn that is
/// collapsed shows its toggle row and then only what the reader still needs:
/// the final reply, notices, the questions and plans the user answered, the
/// subagents it started, the images and videos it showed, and what the user
/// sent mid-turn. A live turn has no toggle row: collapsed, it also shows its
/// text, and folds each run of the rest behind a `Group` row, the newest of
/// which says what the turn is doing.
///
/// Every row is a piece of its own, and the work stays ordinary pieces after
/// it that a collapsed turn or group simply never builds. So expanding one
/// inserts rows below it rather than growing it. `docs/chat-list.md` has the
/// design.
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
        /// Groups the reader expanded (true) or collapsed (false) by hand,
        /// by group id, keyed by turn. A group starts as the setting says:
        /// collapsed while `collapsesFinishedTurns` is on.
        var groupOverrides: [String: [String: Bool]] = [:]

        static let disabled = Policy(isEnabled: false)

        /// Renames turns, old key to new.
        mutating func moveOverrides(_ moves: [String: String]) {
            for (old, new) in moves {
                if let value = overrides.removeValue(forKey: old) { overrides[new] = value }
                if let value = groupOverrides.removeValue(forKey: old) { groupOverrides[new] = value }
            }
        }

        func mayFoldDifferently(than other: Policy, turn key: String) -> Bool {
            isEnabled != other.isEnabled
                || collapsesFinishedTurns != other.collapsesFinishedTurns
                || overrides[key] != other.overrides[key]
                || groupOverrides[key] ?? [:] != other.groupOverrides[key] ?? [:]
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

        /// The live turn's newest group, collapsed, says what the turn is
        /// doing, so the list draws no working indicator of its own. Nor does
        /// a turn whose reply ended it, while the tab catches up: its row
        /// already reads "Worked for".
        var suppressesWorkingIndicator: Bool {
            newest.isEndedByReply || newest.liveGroup?.isExpanded == false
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
            newest.live?.startedAt = workStartedAt
            newest.updateLiveGroup { $0.startedAt = max($0.startedAt ?? workStartedAt, workStartedAt) }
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
        /// The live turn, once it has work to fold. Nil once it has stopped.
        var live: Live?
        /// Where the live turn's newest group sits, while nothing the turn
        /// shows follows it.
        var liveGroupPlace: GroupPlace?

        var liveGroup: Group? {
            liveGroupPlace.flatMap { members[$0.messageID]?.groups[$0.block] }
        }

        func group(id: String) -> (place: GroupPlace, group: Group)? {
            guard let place = GroupPlace(groupID: id), let group = members[place.messageID]?.groups[place.block] else { return nil }
            return (place, group)
        }

        mutating func updateLiveGroup(_ change: (inout Group) -> Void) {
            guard let place = liveGroupPlace, var group = members[place.messageID]?.groups[place.block] else { return }
            change(&group)
            members[place.messageID]?.groups[place.block] = group
        }
    }

    /// What the live turn is doing, which its newest group names.
    struct Live: Equatable {
        var turnKey: String
        var activity: Activity
        /// When the turn's opening message was sent, which its clock counts
        /// from.
        var startedAt: Date?
    }

    struct GroupPlace: Equatable {
        var messageID: String
        var block: Int

        init(messageID: String, block: Int) {
            self.messageID = messageID
            self.block = block
        }

        /// The place `Group.id(messageID:block:)` names. Nil for any other id.
        init?(groupID: String) {
            guard Group.isID(groupID) else { return nil }
            let path = groupID.dropLast(Group.idSuffix.count)
            guard let slash = path.lastIndex(of: "/"), let block = Int(path[path.index(after: slash)...]) else { return nil }
            self.init(messageID: String(path[..<slash]), block: block)
        }
    }

    /// One call of the live turn, as its row would name it.
    nonisolated struct Call: Equatable, Sendable {
        var id: String
        var activity: Activity
        var isAnswered = false
        /// Made before the live group's run, or with no live group. The
        /// group never names it.
        var precedesLiveGroup = false
    }

    struct Member: Equatable {
        var turnKey: String
        /// Block indices the turn leaves out: all its work while collapsed,
        /// and what its collapsed groups fold while shown in two steps.
        var hiddenBlocks: IndexSet = []
        /// Every block the message draws is hidden, so the splitter skips it.
        var isHidden = false
        /// The groups whose rows open before these block indices.
        var groups: [Int: Group] = [:]
    }

    /// A run of a turn's work between the text it shows in two steps,
    /// folded behind one row: everything the turn would hide but text,
    /// across message boundaries, until something the turn shows breaks it.
    /// Its row reads as a turn's does (`RowLabel`).
    struct Group: Equatable, RowLabel {
        /// The row's piece id, named by the run's first block.
        var id: String
        var turnKey: String
        var isExpanded: Bool
        /// The run's first and last blocks, which bound it.
        var first: GroupPlace
        var last: GroupPlace
        /// From the run's first block to its last block or result. Nil
        /// where either end has no time, as in Codex.
        var duration: TimeInterval?
        /// What the turn is doing, on its newest group only, while nothing
        /// the turn shows follows that group.
        var activity: Activity?
        /// When the run's first block was written, which the newest group's
        /// clock counts from.
        var startedAt: Date?
        /// Paces the activity. Set by `ChatActivityPacing`.
        var pacer: ChatActivityPacer?
        /// The on-device summary of the run. Set by `ChatTurnSummaries`.
        var summary: TurnSummaryDisplay?

        static let idSuffix = "/group"
        static func id(messageID: String, block: Int) -> String { "\(messageID)/\(block)\(idSuffix)" }
        static func isID(_ id: String) -> Bool { id.hasSuffix(idSuffix) }
    }

    /// What a turn's row and a group's row read: activity while live,
    /// "Worked for 8s" or a summary once settled. `ChatTurnRow` draws both
    /// from it, so the two always read alike.
    protocol RowLabel {
        var isExpanded: Bool { get }
        var duration: TimeInterval? { get }
        var activity: Activity? { get }
        var startedAt: Date? { get }
        var pacer: ChatActivityPacer? { get }
        var summary: TurnSummaryDisplay? { get }
    }

    struct Toggle: Equatable, RowLabel {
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
    /// Every turn with work to hide starts collapsed while the setting is
    /// on. Once it has stopped working it gets a toggle row; until then its
    /// runs of work get group rows instead, the newest of which names the
    /// activity. A turn is finished once nothing will write to it again.
    /// While the task works or waits on the user, the last turn is still
    /// being written unless a message that opens a turn follows it, an
    /// optimistic row or an interruption included: the work under way then
    /// belongs to that message.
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
        if holdsTurnOpen(status), ending == .open, messages.last?.closesTurn != true {
            let work = messages[(opener + 1)...]
            turns.liveStartedAt = turnStart(openedBy: messages[opener], work: work, isLive: true, policy: policy)
            let latest = work.last { $0.role == .assistant && !$0.isLive }
            turns.liveTurnHadPaused = isAsk(messages[opener])
                ? latest?.endsTurn == true
                : latest.map(\.endsTurn) ?? true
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
        let key = turnKey(openedBy: opener)
        let work = messages[run]
        let isFollowedByOpener = run.upperBound < messages.count || work.last.map(isAsk) == true
        let isActive = holdsTurnOpen(status)
        let isFinished = work.last?.closesTurn == true || ending == .paused
            || !work.contains(where: \.isLive) && !(isActive && !isFollowedByOpener)
        let isExpanded = policy.overrides[key] ?? !policy.collapsesFinishedTurns
        let folded = fold(
            of: work,
            replyIsFinal: isFinished || replyIsFinal,
            keepsPendingCall: isNewest && !isFinished && status.wantsAttention
        )
        // An earlier turn still streaming its reply has stopped working: the
        // next turn already follows it. So has one whose reply ended it, though
        // the tab may not have said so yet, even while that reply streams, and
        // one whose reply the list holds open while it reveals.
        let hasStopped = isFinished || !isNewest || ending == .endedByReply || replyIsFinal
            || work.last?.endsTurn == true && !status.wantsAttention
        // A live turn, and a stopped one the reader expanded, show their
        // work in two steps: text, and the runs between it behind groups. A
        // collapsed stopped turn hides all of it. A turn with nothing but
        // text to fold has nothing to show again.
        let startedAt = turnStart(openedBy: opener, work: work, isLive: !hasStopped, policy: policy)
        let steps = if !folded.hidesWork {
            Steps()
        } else if hasStopped && !isExpanded {
            Steps(hiddenBlocks: folded.hiddenBlocks)
        } else {
            self.steps(
                of: work, hiding: folded.hiddenBlocks, turnKey: key, startedAt: startedAt,
                overrides: policy.groupOverrides[key] ?? [:], expandedByDefault: !policy.collapsesFinishedTurns
            )
        }
        for message in work {
            var member = Member(turnKey: key)
            member.groups = steps.groups[message.id] ?? [:]
            if let blocks = steps.hiddenBlocks[message.id] {
                member.hiddenBlocks = blocks
                member.isHidden = member.groups.isEmpty && message.blocks.indices.allSatisfy {
                    blocks.contains($0) || !ChatBlockSpacing.isRendered(message.blocks[$0])
                }
            }
            turns.members[message.id] = member
        }
        guard folded.hidesWork else { return }
        guard hasStopped else {
            let live = Live(
                turnKey: key,
                activity: activity(of: work, status: status, liveGroup: steps.trailing),
                startedAt: startedAt
            )
            turns.live = live
            turns.liveCalls = calls(in: work, liveGroup: steps.trailing)
            turns.liveGroupPlace = steps.trailing
            turns.updateLiveGroup { $0.activity = live.activity }
            return
        }
        turns.toggles[messages[run.lowerBound].id] = Toggle(
            turnKey: key, isExpanded: isExpanded, duration: duration(from: startedAt, through: work)
        )
        if isNewest, !isFinished || ending == .endedByReply { turns.isEndedByReply = true }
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
        if status == .working, work.last?.closesTurn == true { return .endedByReply }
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

    /// What the live group names, most pressing first.
    static func activity(of work: ArraySlice<ChatMessage>, status: TaskStatus, liveGroup: GroupPlace?) -> Activity {
        if status.wantsAttention { return .waitingForYou }
        return newestUnansweredCall(in: work, from: liveGroup).map(activity(of:)) ?? .working
    }

    /// Every call `work` made, in order, for `ChatActivityPacer`.
    static func calls(in work: ArraySlice<ChatMessage>, liveGroup: GroupPlace?) -> [Call] {
        var calls: [Call] = []
        var isInLiveGroup = false
        for message in work where message.role == .assistant || message.id == liveGroup?.messageID {
            for (index, block) in message.blocks.enumerated() {
                if liveGroup == GroupPlace(messageID: message.id, block: index) { isInLiveGroup = true }
                guard message.role == .assistant, case .toolCall(let call) = block else { continue }
                calls.append(Call(
                    id: call.id,
                    activity: activity(of: call),
                    isAnswered: call.result != nil || !call.resultImages.isEmpty,
                    precedesLiveGroup: !isInLiveGroup
                ))
            }
        }
        return calls
    }

    nonisolated static func activity(of call: ToolCall) -> Activity {
        if let description = call.summary.description {
            return .describedTool(name: call.summary.name, description: description)
        }
        return .tool(name: call.summary.name, detail: call.summary.shortDetail)
    }

    /// Across the whole live group, since a quick call can answer while a
    /// long one before it still runs. A call above the group is not its own.
    private static func newestUnansweredCall(in work: ArraySlice<ChatMessage>, from group: GroupPlace?) -> ToolCall? {
        guard let group else { return nil }
        for message in work.reversed() {
            let first = message.id == group.messageID ? group.block : 0
            if message.role == .assistant {
                for case .toolCall(let call) in message.blocks.dropFirst(first).reversed()
                    where call.result == nil && call.resultImages.isEmpty {
                    return call
                }
            }
            if message.id == group.messageID { return nil }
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
    /// the turn under way. An agent message that asks a question or proposes
    /// a plan (`isAsk`) ends the turn it is in and opens the next.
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
                if isAsk(message) { openers.append(index) }
                isPaused = pauses(message)
            case .user where isPaused:
                openers.append(index)
                isPaused = false
            case .user, .notice:
                break
            }
            if message.closesTurn { isPaused = true }
        }
        return openers
    }

    /// Whether the agent paused after `message`: it ended its turn, or it
    /// ends in text with no call left to answer. The second covers a closing
    /// row written with `stop_reason: null` and a Codex agent message with no
    /// `phase`, since text ends a turn only when nothing follows it.
    nonisolated static func pauses(_ message: ChatMessage) -> Bool {
        guard message.role == .assistant, message.replyPhase != .commentary else { return false }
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
    /// and for a slash command's expansion after it, which no turn hides. A
    /// question or plan belongs to the turn it ends.
    static func turnKey(containing messageID: String, in messages: [ChatMessage]) -> String? {
        guard let index = messages.firstIndex(where: { $0.id == messageID }),
              let opener = openerIndex(ofWorkAt: index, in: messages) else { return nil }
        return turnKey(openedBy: messages[opener])
    }

    /// The index of the message opening the turn whose work holds the one
    /// at `index`.
    private static func openerIndex(ofWorkAt index: Int, in messages: [ChatMessage]) -> Int? {
        let openers = openerIndices(in: messages)
        guard isAsk(messages[index]) || !openers.contains(index), let opener = openers.last(where: { $0 < index }),
              index >= workStart(openedAt: opener, in: messages) else { return nil }
        return opener
    }

    /// The id of the question or plan call that ends a turn, which keys the
    /// turn after it. The same calls earn a bookmark in the minimap.
    static func askID(of message: ChatMessage) -> String? {
        askCall(of: message)?.id
    }

    nonisolated static func askCall(of message: ChatMessage) -> ToolCall? {
        guard message.role == .assistant else { return nil }
        for case .toolCall(let call) in message.blocks.reversed() where ChatOutlineBuilder.userInputKind(of: call) != nil {
            return call
        }
        return nil
    }

    static func isAsk(_ message: ChatMessage) -> Bool { askID(of: message) != nil }

    /// The group that hides a piece in a turn shown in two steps: the
    /// group opening at the first block of the piece's run, which nothing
    /// the turn shows breaks and which starts no earlier than the turn's
    /// work. Nil for a piece the turn shows. `groupIDs`,
    /// when given, limits the answer to groups the list draws.
    ///
    /// It needs no plan, so find can name the group inside a collapsed turn
    /// before expanding the turn builds it.
    static func groupID(
        hiding pieceID: String,
        messageID: String,
        in messages: [ChatMessage],
        among groupIDs: Set<String>? = nil
    ) -> String? {
        guard groupIDs?.isEmpty != true, pieceID.hasPrefix(messageID + "/"),
              let index = messages.lastIndex(where: { $0.id == messageID }),
              let block = Int(pieceID.dropFirst(messageID.count + 1).prefix { $0.isNumber }),
              messages[index].blocks.indices.contains(block),
              let opener = openerIndex(ofWorkAt: index, in: messages) else { return nil }
        var runStart: String?
        func drawn(_ id: String?) -> String? { id.flatMap { groupIDs?.contains($0) != false ? $0 : nil } }
        for position in (workStart(openedAt: opener, in: messages)...index).reversed() {
            let message = messages[position]
            let last = position == index ? block : message.blocks.count - 1
            for blockIndex in stride(from: last, through: 0, by: -1) {
                let candidate = message.blocks[blockIndex]
                guard ChatBlockSpacing.isRendered(candidate) else { continue }
                if showsWhileLive(candidate, role: message.role) { return drawn(runStart) }
                runStart = Group.id(messageID: message.id, block: blockIndex)
            }
        }
        return drawn(runStart)
    }

    /// Whether a collapsed live turn shows the block, which ends a group:
    /// the agent's text and whatever a finished turn keeps.
    private static func showsWhileLive(_ block: ChatBlock, role: ChatMessage.Role) -> Bool {
        switch role {
        case .assistant:
            if case .markdown = block { return true }
            return isKept(block)
        case .user:
            guard case .injected(let kind, _) = block else { return true }
            return !foldsInput(kind)
        case .notice:
            return true
        }
    }

    /// The id of the message that opened the turn, or of the question or
    /// plan call that did.
    static func turnKey(openedBy opener: ChatMessage) -> String {
        askID(of: opener) ?? opener.id
    }

    /// The turn after a question or plan counts from the answer, which the
    /// transcript dates by the call's result. Without that, a live turn has
    /// no start, which leaves its clock on the tab's working clock, and a
    /// finished one counts from the agent's first message.
    private static func turnStart(
        openedBy opener: ChatMessage,
        work: ArraySlice<ChatMessage>,
        isLive: Bool,
        policy: Policy
    ) -> Date? {
        guard let ask = askCall(of: opener) else { return policy.sentAt[opener.id] ?? opener.timestamp }
        if let answered = ask.answeredAt { return answered }
        return isLive ? nil : work.first { $0.role == .assistant }?.timestamp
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

    /// Each turn's work: the messages after its opener and the next, the
    /// next included when it is a question or plan.
    private static func workRuns(between openers: [Int], in messages: [ChatMessage]) -> [(opener: Int, run: Range<Int>)] {
        var runs: [(opener: Int, run: Range<Int>)] = []
        for (position, opener) in openers.enumerated() {
            let next = position + 1 < openers.count ? openers[position + 1] : nil
            let end = next.map { isAsk(messages[$0]) ? $0 + 1 : $0 } ?? messages.count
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
    /// agent's own traffic (`foldsInput`). The reply keeps its closing run
    /// of text and images. A live turn needs an explicit reply marker,
    /// since unmarked text may still be followed by a tool call. With
    /// `keepsPendingCall`, the call the turn is parked on stays too.
    static func fold(
        of work: ArraySlice<ChatMessage>,
        replyIsFinal: Bool,
        keepsPendingCall: Bool = false
    ) -> Fold {
        let replyID = replyMessage(of: work, replyIsFinal: replyIsFinal)?.id
        let candidateID = replyID ?? work.last(where: { $0.role == .assistant })?.id
        var fold = Fold()
        let askContext = askContext(of: work)
        let pendingMessageID = keepsPendingCall ? work.last.flatMap {
            $0.role == .assistant && $0.replyPhase != .commentary ? $0.id : nil
        } : nil
        for message in work where message.role == .assistant {
            let pendingIndex = message.id == pendingMessageID ? message.blocks.indices.last : nil
            let isCandidate = message.replyPhase != .commentary && message.id == candidateID
            let replyStart = isCandidate ? finalReplyStart(of: message.blocks) : message.blocks.count
            var hidden = IndexSet()
            for (index, block) in message.blocks.enumerated()
            where ChatBlockSpacing.isRendered(block) && !isKept(block) && index != pendingIndex
                && askContext[message.id]?.contains(index) != true {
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

    /// What a turn shown in two steps hides, and the groups its runs of
    /// work fold behind, keyed by message.
    struct Steps: Equatable {
        var hiddenBlocks: [String: IndexSet] = [:]
        var groups: [String: [Int: Group]] = [:]
        /// The newest group, when nothing shown follows it.
        var trailing: GroupPlace?
    }

    /// A turn shown in two steps shows the text and the notes from other
    /// sessions and Plume that `hidden` would fold. It gathers each run of
    /// the rest, which anything shown breaks, behind a group row before the
    /// run's first block. An expanded group hides nothing.
    static func steps(
        of work: ArraySlice<ChatMessage>,
        hiding hidden: [String: IndexSet],
        turnKey: String,
        startedAt: Date? = nil,
        overrides: [String: Bool] = [:],
        expandedByDefault: Bool = false
    ) -> Steps {
        var steps = Steps()
        var run: [(message: ChatMessage, index: Int)] = []
        // When what the turn has done so far ended, and when it had as the
        // run began.
        var reached = startedAt
        var reachedBeforeRun: Date?
        func reach(_ date: Date?) {
            guard let date else { return }
            reached = max(reached ?? date, date)
        }
        func close() {
            guard let first = run.first, let last = run.last else { return }
            let id = Group.id(messageID: first.message.id, block: first.index)
            let isExpanded = overrides[id] ?? expandedByDefault
            let span = span(of: run, after: reachedBeforeRun)
            steps.groups[first.message.id, default: [:]][first.index] = Group(
                id: id,
                turnKey: turnKey,
                isExpanded: isExpanded,
                first: GroupPlace(messageID: first.message.id, block: first.index),
                last: GroupPlace(messageID: last.message.id, block: last.index),
                duration: span.start.flatMap { start in span.end.map { max(0, $0.timeIntervalSince(start)) } },
                startedAt: span.start
            )
            if !isExpanded {
                for step in run { steps.hiddenBlocks[step.message.id, default: []].insert(step.index) }
            }
            run = []
        }
        for message in work {
            let hiddenHere = hidden[message.id] ?? []
            for (index, block) in message.blocks.enumerated() where ChatBlockSpacing.isRendered(block) {
                if hiddenHere.contains(index), !standsBetweenGroups(block, role: message.role) {
                    if run.isEmpty { reachedBeforeRun = reached }
                    run.append((message, index))
                } else {
                    close()
                }
                reach(message.timestamp)
                if case .toolCall(let call) = block { reach(call.answeredAt ?? call.calledAt) }
            }
            reach(message.lastWrittenAt)
        }
        if let first = run.first { steps.trailing = GroupPlace(messageID: first.message.id, block: first.index) }
        close()
        return steps
    }

    /// The agent's text, and a note Plume or another session sent it, which
    /// explains what the agent does next.
    private static func standsBetweenGroups(_ block: ChatBlock, role: ChatMessage.Role) -> Bool {
        switch block {
        case .markdown: role == .assistant
        case .injected(let kind, _): kind.isSideSessionEvent
        default: false
        }
    }

    /// A run's start is its first block's time, a call's own or else its
    /// message's. A run opening with thinking starts when what came before
    /// it ended, since the transcript dates thinking by when it stopped, and
    /// so does one whose first block has no time yet. Its end is the latest
    /// call or result in it, or the last write of a message of the agent's
    /// it holds to the end, the way a turn's ends.
    static func span(of run: [(message: ChatMessage, index: Int)], after previousEnd: Date?) -> (start: Date?, end: Date?) {
        guard let first = run.first else { return (nil, nil) }
        let start = switch first.message.blocks[first.index] {
        case .toolCall(let call): call.calledAt ?? first.message.timestamp ?? previousEnd
        case .thinking: [previousEnd, first.message.timestamp].compactMap(\.self).min()
        default: first.message.timestamp ?? previousEnd
        }
        var end: Date?
        func extend(_ date: Date?) {
            guard let date else { return }
            end = max(end ?? date, date)
        }
        for (position, step) in run.enumerated() {
            let message = step.message
            if case .toolCall(let call) = message.blocks[step.index] { extend(call.answeredAt ?? call.calledAt) }
            let endsMessage = position + 1 == run.count || run[position + 1].message.id != message.id
            let lastRendered = message.blocks.indices.last { ChatBlockSpacing.isRendered(message.blocks[$0]) }
            if endsMessage, step.index == lastRendered, message.role != .user {
                extend(message.lastWrittenAt ?? message.timestamp)
            }
        }
        return (start, end)
    }

    /// The agent's own traffic: a skill it ran, messages and notes from other
    /// agents, and background tasks reporting back.
    private static func foldsInput(_ kind: InjectedContent) -> Bool {
        switch kind {
        case .skill, .agentMessage, .sideSessionEvent, .taskNotification: true
        default: false
        }
    }

    /// An explicit final answer wins even when a later item has no phase.
    /// Commentary stays folded even if the turn ends without a reply.
    nonisolated static func replyMessage(
        of work: some BidirectionalCollection<ChatMessage>,
        replyIsFinal: Bool
    ) -> ChatMessage? {
        if let final = work.last(where: { $0.replyPhase == .finalAnswer }) { return final }
        if let ending = work.last(where: { $0.endsTurn || (replyIsFinal && pauses($0)) }) { return ending }
        guard replyIsFinal, let last = work.last(where: { $0.role == .assistant }),
              last.replyPhase != .commentary else { return nil }
        return last
    }

    /// A turn that ends at a question or plan keeps the run of text and
    /// images just before the call as its reply, so the question keeps the
    /// context it was asked in. The run may start in an earlier message.
    private static func askContext(of work: ArraySlice<ChatMessage>) -> [String: IndexSet] {
        guard let last = work.last, let ask = askID(of: last),
              let callIndex = last.blocks.lastIndex(where: { if case .toolCall(let call) = $0 { call.id == ask } else { false } })
        else { return [:] }
        var context: [String: IndexSet] = [:]
        for message in work.reversed() {
            guard message.role == .assistant else { return context }
            for index in stride(from: (message.id == last.id ? callIndex : message.blocks.count) - 1, through: 0, by: -1) {
                switch message.blocks[index] {
                case .markdown, .image: context[message.id, default: []].insert(index)
                default: guard !ChatBlockSpacing.isRendered(message.blocks[index]) else { return context }
                }
            }
        }
        return context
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
