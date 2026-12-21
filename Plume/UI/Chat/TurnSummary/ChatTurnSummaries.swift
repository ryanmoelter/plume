import Foundation
import Observation
import os

/// The turn summary for one tab: asks the model about the rows on screen,
/// a finished turn's or a group's, and puts its answers on them.
/// A row is keyed by its turn's key or its group's id.
///
/// A summary is cached per row with the hash of the digest it came from,
/// in memory and outliving the chat's views, so a remount never asks again
/// and a settled row whose digest is unchanged is never summarized twice.
/// One line waits for the row to settle. Bullets follow the live group, at
/// most once per `ChatTurnSummaryThrottle.interval` and only when its work
/// changed, then once more when it settles, and only while collapsed,
/// since an expanded row shows no bullets. Only rows on screen are asked
/// about, and a rebuild reads only those and the newest, so its cost
/// doesn't grow with the transcript. A failure leaves the usual label; a
/// model that threw is asked again after the throttle's interval.
@MainActor
@Observable
final class ChatTurnSummaries {
    /// Bumped when a summary lands, so the list rebuilds.
    private(set) var revision = 0

    struct Summary: Equatable {
        var mode: TurnSummaryMode
        var display: TurnSummaryDisplay
        var digestHash: Int
        var stamp: ChatTurnSummaryStamp
    }

    private struct Candidate {
        /// The row's piece id.
        var rowID: String
        var opener: ChatMessage
        var work: ArraySlice<ChatMessage>
        var stamp: ChatTurnSummaryStamp
        var isInterrupted: Bool
        /// The question or plan the turn ended on, whose answer opens the
        /// next.
        var asked: ChatTurnDigest.Ask? = nil
        var isExpanded: Bool
        /// A turn's work ends in its reply; a group's never does.
        var endsInReply: Bool
    }

    /// The build a proposal came from, so a turn scrolled into view before
    /// the next build can still be read.
    private struct Context {
        var messages: [ChatMessage]
        var plan: ChatTurnCollapse.Plan
    }

    private struct Proposal {
        var mode: TurnSummaryMode
        var candidates: [String: Candidate]
        var context: Context?
    }

    private struct Attempt: Equatable {
        var mode: TurnSummaryMode
        var stamp: ChatTurnSummaryStamp
        var at: Date
        /// How many times in a row the model threw for this stamp.
        var failures = 0
    }

    @ObservationIgnored private(set) var summaries: [String: Summary] = [:]
    @ObservationIgnored private var candidates: [String: Candidate] = [:]
    /// What the last `annotate` asked for, kept only once `commit` says its
    /// plan is the one the list draws.
    @ObservationIgnored private var proposal: Proposal?
    @ObservationIgnored private var context: Context?
    /// Each message's index by id. Rebuilt only when a lookup finds it
    /// stale, which is rare, since the transcript grows at its end.
    @ObservationIgnored private var messageIndex: [String: Int] = [:]
    @ObservationIgnored private var attempts: [String: Attempt] = [:]
    /// Stamps with nothing to summarize or an unusable reply, so they
    /// aren't retried.
    @ObservationIgnored private var settled: [String: Attempt] = [:]
    @ObservationIgnored private var mode: TurnSummaryMode = .off
    @ObservationIgnored private var visiblePieceIDs: Set<String> = []
    @ObservationIgnored private var queue: [String] = []
    /// Keys `moveTurns` renamed while a summary was in flight, so it lands
    /// on the turn's new key.
    @ObservationIgnored private var renames: [String: String] = [:]
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var retryAt: Date?

    @ObservationIgnored private let model: any TurnSummaryModel
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let schedule: (TimeInterval, @escaping @MainActor () -> Void) -> Void

    /// How many times the model was asked, for tests.
    @ObservationIgnored private(set) var requestCount = 0

    /// The turns the last commit read, for tests.
    var candidateKeys: Set<String> { Set(candidates.keys) }

    init(
        model: any TurnSummaryModel,
        now: @escaping () -> Date = Date.init,
        schedule: @escaping (TimeInterval, @escaping @MainActor () -> Void) -> Void = ChatTurnSummaries.afterDelay
    ) {
        self.model = model
        self.now = now
        self.schedule = schedule
    }

    nonisolated static func afterDelay(_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            action()
        }
    }

    private static var byTab: [UUID: ChatTurnSummaries] = [:]

    static func forTab(_ tabID: UUID) -> ChatTurnSummaries {
        if let existing = byTab[tabID] { return existing }
        let summaries = ChatTurnSummaries(model: defaultModel)
        byTab[tabID] = summaries
        return summaries
    }

    static func forget(tabID: UUID) {
        byTab.removeValue(forKey: tabID)?.worker?.cancel()
    }

    static let defaultModel: any TurnSummaryModel = {
        #if DEBUG
        if let fake = FakeTurnSummaryModel.fromEnvironment() { return fake }
        #endif
        return OnDeviceTurnSummaryModel()
    }()

    var availability: TurnSummaryAvailability { model.availability }

    /// Puts each turn's summary on its toggle, and proposes asking for any
    /// the turns on screen still need. Nothing is asked until `commit`, so a
    /// plan the list annotates and then throws away, as it does while a
    /// reply reveals after its turn, never queues work or stamps a turn.
    /// Called from the list's rebuild, never a body.
    func annotate(_ plan: inout ChatTurnCollapse.Plan, messages: [ChatMessage], mode: TurnSummaryMode) {
        guard mode != .off, model.availability == .available else {
            proposal = Proposal(mode: mode, candidates: [:], context: nil)
            return
        }
        let context = Context(messages: messages, plan: plan)
        var next: [String: Candidate] = [:]
        func visit(_ toggles: inout [String: ChatTurnCollapse.Toggle], always: Bool) {
            for (id, toggle) in toggles {
                let key = toggle.turnKey
                if always || isVisible(key, rowID: ChatTurnCollapse.toggleID(key)) || queue.contains(key),
                   let candidate = candidate(for: toggle, in: context) {
                    next[key] = candidate
                }
                let summary = shown(for: key, mode: mode, isFinished: toggle.activity == nil)
                if toggle.summary != summary { toggles[id]?.summary = summary }
            }
        }
        visit(&plan.earlier.toggles, always: false)
        visit(&plan.newest.toggles, always: true)
        // By id, and written only where one has a summary: a write copies
        // the plan, which every earlier turn shares with `PlanCache`.
        let read = visibleGroupIDs.union(queue).union([plan.newest.liveGroup?.id].compactMap(\.self))
        func visitGroups(in turns: inout ChatTurnCollapse.Turns) {
            for key in read.union(summaries.keys) {
                guard let (place, group) = turns.group(id: key) else { continue }
                if read.contains(key), let candidate = candidate(for: group, in: context) { next[key] = candidate }
                let summary = shown(for: key, mode: mode, isFinished: group.activity == nil)
                if group.summary != summary { turns.members[place.messageID]?.groups[place.block]?.summary = summary }
            }
        }
        visitGroups(in: &plan.earlier)
        visitGroups(in: &plan.newest)
        proposal = Proposal(mode: mode, candidates: next, context: context)
    }

    /// Asks for what the last `annotate` proposed, once the list knows which
    /// plan it draws.
    func commit() {
        guard let proposal else { return }
        self.proposal = nil
        mode = proposal.mode
        candidates = proposal.candidates
        context = proposal.context
        refresh()
    }

    /// Moves each turn a sent row opened to its transcript copy's key, so its
    /// summary, and the work under way for it, follow the swap.
    func moveTurns(_ moves: [String: String]) {
        guard !moves.isEmpty else { return }
        func moved<Value>(_ values: [String: Value]) -> [String: Value] {
            var result = values
            for (old, new) in moves {
                if let value = result.removeValue(forKey: old) { result[new] = value }
            }
            return result
        }
        summaries = moved(summaries)
        candidates = moved(candidates)
        attempts = moved(attempts)
        settled = moved(settled)
        queue = queue.map { moves[$0] ?? $0 }
        if worker != nil { renames.merge(moves) { $1 } }
        if let candidates = proposal?.candidates { proposal?.candidates = moved(candidates) }
    }

    /// The piece ids on screen, which decide which turns are asked about.
    func setVisiblePieceIDs(_ ids: Set<String>) {
        visiblePieceIDs = ids
        readTurnsComingIntoView()
        refresh()
    }

    private func readTurnsComingIntoView() {
        guard mode != .off, let context else { return }
        for toggle in context.plan.earlier.toggles.values where candidates[toggle.turnKey] == nil
            && isVisible(toggle.turnKey, rowID: ChatTurnCollapse.toggleID(toggle.turnKey)) {
            candidates[toggle.turnKey] = candidate(for: toggle, in: context)
        }
        for id in visibleGroupIDs where candidates[id] == nil {
            guard let group = (context.plan.newest.group(id: id) ?? context.plan.earlier.group(id: id))?.group else { continue }
            candidates[id] = candidate(for: group, in: context)
        }
    }

    /// The groups whose row or bullets are on screen.
    private var visibleGroupIDs: Set<String> {
        Set(visiblePieceIDs.lazy.map(ChatTurnSummaryPiece.key(of:)).filter(ChatTurnCollapse.Group.isID))
    }

    private func isVisible(_ key: String, rowID: String) -> Bool {
        visiblePieceIDs.contains(rowID) || visiblePieceIDs.contains(ChatTurnSummaryPiece.id(key))
    }

    /// The message that opened the turn keyed by `key`, or the one holding
    /// the question or plan call keyed by it.
    private func openerIndex(of key: String, in messages: [ChatMessage]) -> Int? {
        index(of: key, in: messages) ?? messages.lastIndex(where: { ChatTurnCollapse.askID(of: $0) == key })
    }

    /// The turn's work: the messages after the one that opened it. Nil
    /// while its reply streams, since each chunk would ask again.
    private func candidate(for toggle: ChatTurnCollapse.Toggle, in context: Context) -> Candidate? {
        let key = toggle.turnKey
        let messages = context.messages
        guard let opener = openerIndex(of: key, in: messages) else { return nil }
        var end = opener + 1
        while end < messages.count, context.plan.member(messages[end].id)?.turnKey == key { end += 1 }
        guard end > opener + 1 else { return nil }
        let work = messages[(opener + 1)..<end]
        guard work.last?.isLive != true else { return nil }
        let isInterrupted = end < messages.count && messages[end].isInterruption
        let asked = work.last(where: { $0.role == .assistant }).flatMap(ChatTurnDigest.Ask.init)
        return Candidate(
            rowID: ChatTurnCollapse.toggleID(key),
            opener: Self.request(openedBy: messages[opener], key: key),
            work: work,
            stamp: ChatTurnSummaryStamp(
                work: work, isFinished: true, isInterrupted: isInterrupted, asked: asked
            ),
            isInterrupted: isInterrupted,
            asked: asked,
            isExpanded: toggle.isExpanded,
            endsInReply: true
        )
    }

    /// The group's work: its run's blocks, from its first to its last, with
    /// the turn's request before them. Nothing the turn shows falls between
    /// the two, so every rendered block there is the run's.
    private func candidate(for group: ChatTurnCollapse.Group, in context: Context) -> Candidate? {
        let messages = context.messages
        guard let opener = openerIndex(of: group.turnKey, in: messages),
              let first = index(of: group.first.messageID, in: messages),
              let last = index(of: group.last.messageID, in: messages), first <= last else { return nil }
        var work: [ChatMessage] = []
        for position in first...last {
            var message = messages[position]
            let lower = position == first ? group.first.block : 0
            let upper = min(position == last ? group.last.block : message.blocks.count - 1, message.blocks.count - 1)
            guard lower <= upper else { continue }
            message.blocks = Array(message.blocks[lower...upper])
            work.append(message)
        }
        let isFinished = group.activity == nil
        return Candidate(
            rowID: group.id,
            opener: Self.request(openedBy: messages[opener], key: group.turnKey),
            work: work[...],
            stamp: ChatTurnSummaryStamp(work: work[...], isFinished: isFinished),
            isInterrupted: false,
            isExpanded: group.isExpanded,
            endsInReply: false
        )
    }

    /// A question or plan opens a turn with the user's answer, which the
    /// call's result carries.
    private static func request(openedBy opener: ChatMessage, key: String) -> ChatMessage {
        guard opener.role == .assistant else { return opener }
        let answer = opener.blocks.lazy.compactMap { block -> String? in
            guard case .toolCall(let call) = block, call.id == key else { return nil }
            return call.result
        }.first
        return ChatMessage(id: key, role: .user, blocks: answer.map { [.markdown($0)] } ?? [], timestamp: opener.timestamp)
    }

    private func index(of id: String, in messages: [ChatMessage]) -> Int? {
        if let index = messageIndex[id], index < messages.count, messages[index].id == id { return index }
        messageIndex = Dictionary(messages.enumerated().map { ($1.id, $0) }) { first, _ in first }
        return messageIndex[id]
    }

    private func shown(for key: String, mode: TurnSummaryMode, isFinished: Bool) -> TurnSummaryDisplay? {
        guard let summary = summaries[key], summary.mode == mode else { return nil }
        switch summary.display {
        case .oneLine: return isFinished ? summary.display : nil
        case .bullets(let bullets): return bullets.isEmpty ? nil : summary.display
        }
    }

    private func refresh() {
        guard mode != .off else { return }
        var earliestRetry: Date?
        for (key, candidate) in candidates where isVisible(key, rowID: candidate.rowID) {
            guard mode == .bullets ? !candidate.isExpanded : candidate.stamp.isFinished else { continue }
            if let summary = summaries[key], summary.mode == mode, summary.stamp == candidate.stamp { continue }
            if let settled = settled[key], settled.mode == mode, settled.stamp == candidate.stamp { continue }
            let attempt = attempts[key].flatMap { $0.mode == mode ? $0 : nil }
            switch ChatTurnSummaryThrottle.decide(
                stamp: candidate.stamp,
                last: attempt.map { ($0.stamp, $0.at) },
                failures: attempt?.failures ?? 0,
                now: now()
            ) {
            case .now:
                if !queue.contains(key) { queue.append(key) }
            case .at(let date):
                earliestRetry = min(earliestRetry ?? date, date)
            case .skip:
                continue
            }
        }
        if let earliestRetry { scheduleRetry(at: earliestRetry) }
        startWorker()
    }

    private func scheduleRetry(at date: Date) {
        if let retryAt, retryAt <= date, retryAt > now() { return }
        retryAt = date
        schedule(max(date.timeIntervalSince(now()), 0)) { [weak self] in
            guard let self, self.retryAt == date else { return }
            self.retryAt = nil
            self.refresh()
        }
    }

    private func startWorker() {
        guard worker == nil, !queue.isEmpty else { return }
        worker = Task { [weak self] in
            await self?.drain()
            self?.worker = nil
            self?.renames = [:]
            self?.refresh()
        }
    }

    /// Waits for every queued summary to finish.
    func idle() async {
        while let worker { await worker.value }
    }

    private func drain() async {
        while !queue.isEmpty, !Task.isCancelled {
            var key = queue.removeFirst()
            guard let candidate = candidates[key] else { continue }
            let mode = self.mode
            guard mode != .off else { continue }
            let failures = attempts[key].flatMap { $0.mode == mode && $0.stamp == candidate.stamp ? $0.failures : nil } ?? 0
            attempts[key] = Attempt(mode: mode, stamp: candidate.stamp, at: now(), failures: failures)
            let previous = summaries[key].flatMap { $0.mode == mode ? $0.digestHash : nil }
            requestCount += 1
            let outcome = await ChatTurnSummaryJob.run(
                opener: candidate.opener,
                work: candidate.work,
                isFinished: candidate.stamp.isFinished,
                isInterrupted: candidate.isInterrupted,
                endsInReply: candidate.endsInReply,
                asked: candidate.asked,
                mode: mode,
                model: model,
                previousHash: previous
            )
            while let renamed = renames[key] { key = renamed }
            switch outcome {
            case .unchanged:
                summaries[key]?.stamp = candidate.stamp
            case .summary(let digestHash, let display):
                let summary = Summary(mode: mode, display: display, digestHash: digestHash, stamp: candidate.stamp)
                guard summaries[key] != summary else { continue }
                summaries[key] = summary
                revision += 1
            case .nothingToSummarize, .unusableReply:
                settled[key] = Attempt(mode: mode, stamp: candidate.stamp, at: now())
            case .failed(let reason):
                Log.chatList.error("Turn summary failed for \(key, privacy: .public): \(reason, privacy: .public)")
                if attempts[key]?.stamp == candidate.stamp { attempts[key]?.failures = failures + 1 }
            }
        }
    }
}

/// What changing a turn's work changes, cheap enough to take on every
/// rebuild. The digest's hash is the exact test, taken off the main actor.
nonisolated struct ChatTurnSummaryStamp: Hashable, Sendable {
    var messageCount: Int
    var blockCount: Int
    var lastMessageID: String?
    var lastBlockLength: Int
    /// A result lands inside its call's block, which changes no count above.
    var answeredCallCount: Int
    var isFinished: Bool
    var isInterrupted: Bool
    var asked: ChatTurnDigest.Ask?

    init(work: ArraySlice<ChatMessage>, isFinished: Bool, isInterrupted: Bool = false, asked: ChatTurnDigest.Ask? = nil) {
        messageCount = work.count
        blockCount = work.reduce(0) { $0 + $1.blocks.count }
        answeredCallCount = work.reduce(0) { count, message in
            count + message.blocks.count { block in
                guard case .toolCall(let call) = block else { return false }
                return call.result != nil || !call.resultImages.isEmpty
            }
        }
        lastMessageID = work.last?.id
        lastBlockLength = switch work.last?.blocks.last {
        case .markdown(let text): text.utf8.count
        default: 0
        }
        self.isFinished = isFinished
        self.isInterrupted = isInterrupted
        self.asked = asked
    }
}

/// When a turn's summary may be asked for again.
nonisolated enum ChatTurnSummaryThrottle {
    static let interval: TimeInterval = 20
    /// How many times in a row the model may throw for the same work
    /// before the turn keeps the usual label.
    static let maximumFailures = 3

    enum Decision: Equatable {
        case now
        case at(Date)
        /// Asked already for this very work.
        case skip
    }

    /// A finished turn asks at once, so the summary catches its end; a live
    /// one waits out `interval` from the last ask. `failures` counts the
    /// model's throws for `last.stamp`: the same work is asked again after
    /// `interval`, up to `maximumFailures` times.
    static func decide(
        stamp: ChatTurnSummaryStamp,
        last: (stamp: ChatTurnSummaryStamp, at: Date)?,
        failures: Int = 0,
        now: Date
    ) -> Decision {
        guard let last else { return .now }
        let next = last.at.addingTimeInterval(interval)
        if last.stamp == stamp {
            guard failures > 0, failures < maximumFailures else { return .skip }
            return now >= next ? .now : .at(next)
        }
        if stamp.isFinished { return .now }
        return now >= next ? .now : .at(next)
    }
}
