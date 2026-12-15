import Foundation
import Observation
import os

/// Labs' turn summary for one tab: asks the model about the turns on screen
/// and puts its answers on their toggles.
///
/// A summary is cached per turn with the hash of the digest it came from,
/// in memory and outliving the chat's views, so a remount never asks again
/// and a finished turn whose digest is unchanged is never summarized twice.
/// One line waits for the turn to finish. Bullets follow a live turn, at
/// most once per `ChatTurnSummaryThrottle.interval` and only when its work
/// changed, then once more when it finishes. Only turns whose rows are on
/// screen are asked about. Any failure leaves the usual label.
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
        var opener: ChatMessage
        var work: ArraySlice<ChatMessage>
        var stamp: ChatTurnSummaryStamp
        var pieceIDs: [String]
    }

    private struct Attempt: Equatable {
        var mode: TurnSummaryMode
        var stamp: ChatTurnSummaryStamp
        var at: Date
    }

    @ObservationIgnored private(set) var summaries: [String: Summary] = [:]
    @ObservationIgnored private var candidates: [String: Candidate] = [:]
    /// What the last `annotate` asked for, kept only once `commit` says its
    /// plan is the one the list draws.
    @ObservationIgnored private var proposal: (mode: TurnSummaryMode, candidates: [String: Candidate])?
    @ObservationIgnored private var attempts: [String: Attempt] = [:]
    /// Stamps that summarized to nothing or failed, so they aren't retried.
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
            proposal = (mode, [:])
            return
        }
        let ranges = Self.workRanges(of: messages, in: plan)
        var next: [String: Candidate] = [:]
        func visit(_ toggles: inout [String: ChatTurnCollapse.Toggle]) {
            for (id, toggle) in toggles {
                guard let range = ranges[toggle.turnKey], range.lowerBound > 0 else { continue }
                let work = messages[range]
                let stamp = ChatTurnSummaryStamp(work: work, isFinished: toggle.activity == nil && work.last?.isLive != true)
                next[toggle.turnKey] = Candidate(
                    opener: messages[range.lowerBound - 1],
                    work: work,
                    stamp: stamp,
                    pieceIDs: [ChatTurnCollapse.toggleID(toggle.turnKey), ChatTurnSummaryPiece.id(toggle.turnKey)]
                )
                toggles[id]?.summary = shown(for: toggle.turnKey, mode: mode, isFinished: stamp.isFinished)
            }
        }
        visit(&plan.earlier.toggles)
        visit(&plan.newest.toggles)
        proposal = (mode, next)
    }

    /// Asks for what the last `annotate` proposed, once the list knows which
    /// plan it draws.
    func commit() {
        guard let proposal else { return }
        self.proposal = nil
        mode = proposal.mode
        candidates = proposal.candidates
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
        if let proposal { self.proposal = (proposal.mode, moved(proposal.candidates)) }
    }

    /// The piece ids on screen, which decide which turns are asked about.
    func setVisiblePieceIDs(_ ids: Set<String>) {
        visiblePieceIDs = ids
        refresh()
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
        for (key, candidate) in candidates where candidate.pieceIDs.contains(where: visiblePieceIDs.contains) {
            guard mode == .bullets || candidate.stamp.isFinished else { continue }
            if let summary = summaries[key], summary.mode == mode, summary.stamp == candidate.stamp { continue }
            if let settled = settled[key], settled.mode == mode, settled.stamp == candidate.stamp { continue }
            let last = attempts[key].flatMap { $0.mode == mode ? ($0.stamp, $0.at) : nil }
            switch ChatTurnSummaryThrottle.decide(stamp: candidate.stamp, last: last, now: now()) {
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
            attempts[key] = Attempt(mode: mode, stamp: candidate.stamp, at: now())
            let previous = summaries[key].flatMap { $0.mode == mode ? $0.digestHash : nil }
            requestCount += 1
            let outcome = await ChatTurnSummaryJob.run(
                opener: candidate.opener,
                work: candidate.work,
                isFinished: candidate.stamp.isFinished,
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
            case .nothingToSummarize:
                settled[key] = Attempt(mode: mode, stamp: candidate.stamp, at: now())
            case .failed(let reason):
                Log.chatList.error("Turn summary failed for \(key, privacy: .public): \(reason, privacy: .public)")
                settled[key] = Attempt(mode: mode, stamp: candidate.stamp, at: now())
            }
        }
    }

    /// Each turn's work, by turn key: the messages after the one that opened
    /// it, which is the message just before the range.
    private static func workRanges(of messages: [ChatMessage], in plan: ChatTurnCollapse.Plan) -> [String: Range<Int>] {
        var ranges: [String: Range<Int>] = [:]
        for (index, message) in messages.enumerated() {
            guard let key = plan.member(message.id)?.turnKey else { continue }
            if let range = ranges[key] {
                ranges[key] = range.lowerBound..<(index + 1)
            } else {
                ranges[key] = index..<(index + 1)
            }
        }
        return ranges
    }
}

/// What changing a turn's work changes, cheap enough to take on every
/// rebuild. The digest's hash is the exact test, taken off the main actor.
nonisolated struct ChatTurnSummaryStamp: Hashable, Sendable {
    var messageCount: Int
    var blockCount: Int
    var lastMessageID: String?
    var lastBlockLength: Int
    var isFinished: Bool

    init(work: ArraySlice<ChatMessage>, isFinished: Bool) {
        messageCount = work.count
        blockCount = work.reduce(0) { $0 + $1.blocks.count }
        lastMessageID = work.last?.id
        lastBlockLength = switch work.last?.blocks.last {
        case .markdown(let text): text.utf8.count
        default: 0
        }
        self.isFinished = isFinished
    }
}

/// When a turn's summary may be asked for again.
nonisolated enum ChatTurnSummaryThrottle {
    static let interval: TimeInterval = 20

    enum Decision: Equatable {
        case now
        case at(Date)
        /// Asked already for this very work.
        case skip
    }

    /// A finished turn asks at once, so the summary catches its end; a live
    /// one waits out `interval` from the last ask.
    static func decide(stamp: ChatTurnSummaryStamp, last: (stamp: ChatTurnSummaryStamp, at: Date)?, now: Date) -> Decision {
        guard let last else { return .now }
        if last.stamp == stamp { return .skip }
        if stamp.isFinished { return .now }
        let next = last.at.addingTimeInterval(interval)
        return now >= next ? .now : .at(next)
    }
}
