import Foundation

/// Paces the live turn's activity label, the way the reveal paces text:
/// calls that arrive faster than anyone can read queue up behind the one
/// showing.
///
/// Each activity holds for `hold` while the queue is short. As a backlog
/// builds, each hold shortens in proportion, and anything that arrived more
/// than `maximumLag` ago is skipped unless it is the newest, so the label
/// never falls further behind than that. Waiting for the user, waiting on
/// subagents and the turn finishing show at once, as does a new turn.
///
/// A value, so the row reads what to show at any moment with
/// `displayed(at:)` and never writes state from its body. The per-tab
/// `ChatActivityPacing` keeps it between mounts.
struct ChatActivityPacer: Equatable {
    typealias Activity = ChatTurnCollapse.Activity

    static let hold: TimeInterval = 1.5
    static let maximumLag: TimeInterval = 2
    /// The shortest a backlog shortens a hold to, so a label still flashes
    /// long enough to register.
    static let minimumHold: TimeInterval = 0.25

    struct Arrival: Equatable {
        var activity: Activity
        var at: Date
    }

    private(set) var turnKey: String?
    private(set) var shown: Activity?
    private(set) var shownAt: Date = .distantPast
    private(set) var queue: [Arrival] = []

    /// The newest activity received, which the label catches up to.
    var latest: Activity? { queue.last?.activity ?? shown }

    mutating func receive(_ activity: Activity?, turn key: String?, at now: Date) {
        advance(to: now)
        if key != turnKey || activity.map(Self.bypassesQueue) ?? true || shown.map(Self.bypassesQueue) ?? true {
            turnKey = key
            show(activity, at: now)
            return
        }
        guard let activity, activity != latest else { return }
        queue.append(Arrival(activity: activity, at: now))
        advance(to: now)
    }

    /// What the label shows at `now`.
    func displayed(at now: Date) -> Activity? {
        var copy = self
        copy.advance(to: now)
        return copy.shown
    }

    /// When the label next changes on its own, or nil while nothing waits.
    ///
    /// Advances a copy first: the row keeps one snapshot for as long as no
    /// build replaces it, so the snapshot's own queue soon names past dates.
    func nextChange(after now: Date) -> Date? {
        var copy = self
        copy.advance(to: now)
        guard let front = copy.queue.first else { return nil }
        return min(copy.shownAt.addingTimeInterval(copy.holdForBacklog), front.at.addingTimeInterval(Self.maximumLag))
    }

    private var holdForBacklog: TimeInterval {
        guard queue.count > 1 else { return Self.hold }
        return max(Self.minimumHold, min(Self.hold, Self.maximumLag / Double(queue.count)))
    }

    private mutating func advance(to now: Date) {
        while let front = queue.first {
            if queue.count > 1, now.timeIntervalSince(front.at) > Self.maximumLag {
                queue.removeFirst()
                continue
            }
            let due = min(shownAt.addingTimeInterval(holdForBacklog), front.at.addingTimeInterval(Self.maximumLag))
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

    private static func bypassesQueue(_ activity: Activity) -> Bool {
        switch activity {
        case .waitingForYou, .waitingOnSubagents: true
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

    static func forget(tabID: UUID) {
        byTab.removeValue(forKey: tabID)
    }

    private(set) var pacer = ChatActivityPacer()

    /// Feeds the newest turn's activity in, and returns the pacer to draw it.
    func pace(_ plan: inout ChatTurnCollapse.Plan, at now: Date = Date()) {
        let live = plan.newest.toggles.first { $0.value.activity != nil }
        pacer.receive(live?.value.activity, turn: live?.value.turnKey, at: now)
        if let live { plan.newest.toggles[live.key]?.pacer = pacer }
    }
}
