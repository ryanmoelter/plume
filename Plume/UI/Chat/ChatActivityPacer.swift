import Foundation

/// Paces the live turn's activity label, the way the reveal paces text:
/// calls that arrive faster than anyone can read queue up behind the one
/// showing.
///
/// Every call the turn makes arrives once, in transcript order, whether or
/// not it finished before a rebuild saw it, so a burst of quick calls still
/// shows each one. Each holds for `hold` while the queue is short. As a
/// backlog builds, each hold shortens in proportion, and anything that
/// arrived more than `maximumLag` ago is skipped unless it is the newest, so
/// the label never falls further behind than that. Once a turn has shown a
/// call, the label keeps it between calls until the next one arrives, so
/// the working verb shows only before the turn's first call. Waiting for
/// the user, waiting on subagents and the turn finishing show at once, and
/// the calls left unanswered through a wait arrive once it ends.
/// A new turn's first call reads as the working verb for `leadIn` first.
/// A turn met partway through, as when a running task opens after launch,
/// shows only its newest call (`isMetPartway`), and a turn that stops and wakes again picks
/// up after the calls it already showed. A new live group, past text the
/// turn showed, starts afresh like a new turn: the calls before that text
/// belong to the group above it, so the new group never names them.
///
/// A value, so the row reads what to show at any moment with
/// `displayed(at:)` and never writes state from its body. The per-tab
/// `ChatActivityPacing` keeps it between mounts.
struct ChatActivityPacer: Equatable {
    typealias Activity = ChatTurnCollapse.Activity
    typealias Call = ChatTurnCollapse.Call

    static let hold: TimeInterval = 1.5
    static let maximumLag: TimeInterval = 2
    /// The shortest a backlog shortens a hold to, so a label still flashes
    /// long enough to register.
    static let minimumHold: TimeInterval = 0.25
    /// How long a new turn's row names the working verb before its first
    /// call.
    static let leadIn: TimeInterval = 0.2
    /// How old a turn must be when the pacer first sees it to count as met
    /// partway with none of its calls answered. Generous, because a turn's
    /// first response can follow several seconds of thinking.
    static let metPartwayAge: TimeInterval = 10

    struct Arrival: Equatable {
        var activity: Activity
        var at: Date
    }

    private(set) var turnKey: String?
    /// The live group the label draws on, within `turnKey`. A build with no
    /// live group, as while a permission prompt shows the call it is parked
    /// on, keeps it, so the group coming back is not a new one.
    private(set) var groupID: String?
    private(set) var shown: Activity?
    private(set) var shownAt: Date = .distantPast
    private(set) var queue: [Arrival] = []
    /// The calls of `seenCallsTurn` that have arrived, so each arrives once.
    private(set) var seenCalls: Set<String> = []
    /// The turn `seenCalls` belongs to. Outlives `turnKey` going nil, so a
    /// turn that wakes again keeps its calls.
    private(set) var seenCallsTurn: String?
    /// Until when the label reads the working verb in place of what it
    /// shows, so a new turn's row takes over from the working indicator on
    /// the same words and wipes to its first call like any other.
    private(set) var leadInUntil: Date?

    /// The newest activity received, which the label catches up to.
    var latest: Activity? { queue.last?.activity ?? shown }

    /// `activity` is what the turn is doing now, `calls` every call it has
    /// made so far, in order, `group` the live group that draws the label,
    /// and `startedAt` when the turn began.
    mutating func receive(
        _ activity: Activity?,
        calls: [Call] = [],
        turn key: String?,
        group: String? = nil,
        startedAt: Date? = nil,
        at now: Date
    ) {
        advance(to: now)
        defer { if let group { groupID = group } }
        if key == turnKey, let group, group != groupID {
            queue = []
            shown = nil
            shownAt = .distantPast
            leadInUntil = activity.map { $0 != .working && !Self.bypassesQueue($0) } == true
                ? now.addingTimeInterval(Self.leadIn)
                : nil
        }
        if key != turnKey {
            let isNewTurn = key != nil && key != seenCallsTurn
            let isMetPartway = isNewTurn && Self.isMetPartway(calls: calls, startedAt: startedAt, at: now)
            turnKey = key
            if isNewTurn {
                seenCallsTurn = key
                seenCalls = isMetPartway ? Set(calls.dropLast().map(\.id)) : []
            }
            queue = []
            shown = nil
            shownAt = .distantPast
            leadInUntil = isNewTurn && !isMetPartway && activity.map { $0 != .working && !Self.bypassesQueue($0) } == true
                ? now.addingTimeInterval(Self.leadIn)
                : nil
        }
        if activity.map(Self.bypassesQueue) ?? true {
            // A call waiting on the user arrives once it is let through, so
            // a call approved and answered at once still names itself.
            seenCalls.formUnion(calls.filter { activity == nil || $0.isAnswered }.map(\.id))
            show(activity, at: now)
            return
        }
        if shown.map(Self.bypassesQueue) == true {
            shown = nil
            shownAt = .distantPast
        }
        for call in calls where seenCalls.insert(call.id).inserted && !call.precedesLiveGroup {
            enqueue(call.activity, at: now)
        }
        if let activity, activity != .working {
            enqueue(activity, at: now)
        } else if shown == nil, queue.isEmpty {
            show(activity, at: now)
        }
        advance(to: now)
    }

    /// Moves the turn a sent row opened to its transcript copy's key, so
    /// the swap doesn't count as a new turn and drop the queue.
    mutating func moveTurn(_ moves: [String: String]) {
        if let key = turnKey, let new = moves[key] { turnKey = new }
        if let key = seenCallsTurn, let new = moves[key] { seenCallsTurn = new }
    }

    /// What the label shows at `now`.
    func displayed(at now: Date) -> Activity? {
        var copy = self
        copy.advance(to: now)
        if let leadInUntil, now < leadInUntil, copy.shown.map(Self.bypassesQueue) == false { return .working }
        return copy.shown
    }

    /// When the label next changes on its own, or nil while nothing waits.
    ///
    /// Advances a copy first: the row keeps one snapshot for as long as no
    /// build replaces it, so the snapshot's own queue soon names past dates.
    func nextChange(after now: Date) -> Date? {
        var copy = self
        copy.advance(to: now)
        if let leadInUntil, now < leadInUntil { return min(leadInUntil, copy.nextDue ?? leadInUntil) }
        return copy.nextDue
    }

    private var nextDue: Date? {
        queue.first.map(due)
    }

    /// The working verb holds nothing back: a call waiting behind it shows
    /// as soon as it arrives.
    private func due(_ front: Arrival) -> Date {
        guard let shown, shown != .working else { return front.at }
        return min(shownAt.addingTimeInterval(holdForBacklog), front.at.addingTimeInterval(Self.maximumLag))
    }

    private var holdForBacklog: TimeInterval {
        guard queue.count > 1 else { return Self.hold }
        return max(Self.minimumHold, min(Self.hold, Self.maximumLag / Double(queue.count)))
    }

    private mutating func enqueue(_ activity: Activity, at now: Date) {
        guard activity != latest else { return }
        queue.append(Arrival(activity: activity, at: now))
    }

    private mutating func advance(to now: Date) {
        while let front = queue.first {
            if queue.count > 1, now.timeIntervalSince(front.at) > Self.maximumLag {
                queue.removeFirst()
                continue
            }
            let due = due(front)
            guard now >= due else { return }
            queue.removeFirst()
            shown = front.activity
            shownAt = max(due, front.at)
        }
    }

    private mutating func show(_ activity: Activity?, at now: Date) {
        queue = []
        shown = activity
        shownAt = now
    }

    /// A turn first seen with several calls is usually one the pacer met
    /// partway through, but a fresh turn's first response can hold parallel
    /// calls. So it counts only with an answered call or an old start.
    private static func isMetPartway(calls: [Call], startedAt: Date?, at now: Date) -> Bool {
        guard calls.count > 1 else { return false }
        if calls.contains(where: \.isAnswered) { return true }
        guard let startedAt else { return false }
        return now.timeIntervalSince(startedAt) > metPartwayAge
    }

    private static func bypassesQueue(_ activity: Activity) -> Bool {
        switch activity {
        case .waitingForYou: true
        case .tool, .describedTool, .working: false
        }
    }
}

/// Each tab's `ChatActivityPacer`, outliving the chat's views so switching
/// tasks and back does not replay a backlog.
@MainActor
final class ChatActivityPacing {
    private static var byTab: [UUID: ChatActivityPacing] = [:]

    static func forTab(_ tabID: UUID) -> ChatActivityPacing {
        if let existing = byTab[tabID] { return existing }
        let pacing = ChatActivityPacing()
        byTab[tabID] = pacing
        return pacing
    }

    static func existing(tabID: UUID) -> ChatActivityPacing? {
        byTab[tabID]
    }

    static func forget(tabID: UUID) {
        byTab.removeValue(forKey: tabID)
    }

    private(set) var pacer = ChatActivityPacer()
    private var proposed: ChatActivityPacer?
    /// Each subagent's own pacer, by subagent id, with what it last received.
    var subagentPacers: [String: (work: SubagentLiveWork, pacer: ChatActivityPacer)] = [:]

    /// Feeds the newest turn's activity and calls into a copy of the pacer,
    /// and puts that copy on the live turn's newest group to draw. Nothing
    /// is kept until `commit`, so a plan the list paces and then throws
    /// away, as it does while a reply reveals after its turn, never moves
    /// the queue.
    func pace(_ plan: inout ChatTurnCollapse.Plan, at now: Date = Date()) {
        let live = plan.newest.live
        var next = pacer
        next.receive(
            live?.activity,
            calls: live == nil ? [] : plan.newest.liveCalls,
            turn: live?.turnKey,
            group: plan.newest.liveGroup?.id,
            startedAt: live?.startedAt,
            at: now
        )
        proposed = next
        if live != nil { plan.newest.updateLiveGroup { $0.pacer = next } }
    }

    /// Keeps the pacer the last `pace` proposed, once the list knows which
    /// plan it draws.
    func commit() {
        guard let proposed else { return }
        pacer = proposed
        self.proposed = nil
    }

    func moveTurn(_ moves: [String: String]) {
        guard !moves.isEmpty else { return }
        pacer.moveTurn(moves)
    }
}
