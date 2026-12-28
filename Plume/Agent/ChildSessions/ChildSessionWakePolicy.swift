import Foundation

/// When notes from child sessions reach their parent, for one parent tab.
///
/// - A note that wakes reaches the parent once the parent is idle and none of
///   its children is working, as a turn of its own. Until then such notes
///   batch.
/// - A message that wakes does not wait for working children: it reaches an
///   idle parent `messageDebounce` after it arrived, so a burst of messages
///   makes one turn. Every other waking note waiting then goes with it.
///   Removal notices alone wait that long even when no child works, because
///   the user may remove several messages in a row.
/// - A note that does not wake (an interrupted child turn, or a child started
///   with `wake_when_done: false`) is held and rides in front of the parent's
///   next turn. A turn report replaces the same child's held report; a
///   message is never dropped or replaced.
/// - A note that needs the user waits for the user's own next message, and no
///   other turn carries it. One from a limited sender comes to need the user
///   if its reader is no longer limited when it is due.
/// - After the user interrupts the parent, nothing wakes it: every note waits
///   for the user's next message, or for one from the session that started it.
///   Nothing wakes it while a plan of its waits for the user's answer either.
nonisolated struct ChildSessionWakePolicy: Equatable {
    struct Note: Equatable {
        enum Kind: Equatable {
            case turnReport
            /// What a child sent with `send_message`.
            case message
            /// What no child sent: another agent's `plume agent message`,
            /// or Plume's own text. It waits and wakes as a message does.
            case fromOutside
        }

        /// The tab it came from, or nil for Plume's own text and for a sender
        /// Plume couldn't verify, who is told nothing about the message.
        let childID: UUID?
        let text: String
        var kind: Kind = .turnReport
        /// The child's chat message this turn report quotes, if any.
        var replyID: String?
        /// The quota windows an alert reports on. Empty for any other note.
        var quotaWindows: Set<String> = []
        /// Names the note while the chat shows it waiting.
        var waitingID: UUID?
        /// False for the only word an agent gets that a session of its own is
        /// running.
        var isRemovable = true
        /// Whether its sender asked that it wake no one.
        var isQuiet = false
        /// Whether only a message the user writes may carry it, because its
        /// reader could act on it without asking.
        var needsUser = false
        /// Whether its sender might have to ask the user for what a reader
        /// that isn't limited does without asking.
        var isFromLimitedSender = false
        /// Whether it tells its reader that the user removed a message of its.
        var isRemovalNotice = false

        /// Whether it is an alert on none but `windows`, or any alert for nil.
        func isQuotaAlert(on windows: Set<String>?) -> Bool {
            !quotaWindows.isEmpty && windows.map(quotaWindows.isSubset(of:)) ?? true
        }

        func isQuotaAlert(onAnyOf windows: Set<String>) -> Bool { !quotaWindows.isDisjoint(with: windows) }

        /// Whether it goes when the user removes the notes `ids` name.
        func isRemoved(by ids: Set<UUID>) -> Bool { isRemovable && waitingID.map(ids.contains) ?? false }
    }

    /// What decides whether a batch may wake the parent now.
    struct Activity: Equatable {
        var parentIsWorking = false
        var childIsWorking = false
        /// A finished plan waits for the user's answer, which a turn no one
        /// asked for would get ahead of.
        var parentAwaitsPlanAnswer = false
        /// Whether the parent's `RecipientAccess` is `.limited`.
        var parentIsLimited = true
        var now = Date()
    }

    /// How long a waking message that can't go at once waits for others to
    /// join its turn.
    static let messageDebounce: TimeInterval = 2

    /// A child working longer than this stops holding its parent's wakes, so
    /// one that never finishes cannot hold them forever.
    static let workingLimit: TimeInterval = 30 * 60

    /// Whether a child mid-turn since `workingSince` still holds wakes at
    /// `now`. A turn with no start time counts as just begun.
    static func holdsWakes(workingSince: Date?, now: Date) -> Bool {
        guard let workingSince else { return true }
        return now.timeIntervalSince(workingSince) < workingLimit
    }

    private(set) var held: [Note] = []
    private(set) var waking: [Note] = []
    private(set) var isInterrupted = false
    /// When the oldest waking message still waiting arrived.
    private var messageWaitingSince: Date?

    var isEmpty: Bool { held.isEmpty && waking.isEmpty }
    var hasWakingNotes: Bool { !waking.isEmpty }

    /// When a waking message stops waiting for working children.
    var messageWakeDeadline: Date? {
        messageWaitingSince?.addingTimeInterval(Self.messageDebounce)
    }

    /// The notes to deliver now as a turn of their own, or nil. A note that
    /// does not wake can still release a batch: it may be the last working
    /// child's turn ending.
    mutating func noteArrived(_ note: Note, wakes: Bool, _ activity: Activity) -> [Note]? {
        if note.kind == .turnReport {
            held.removeAll { $0.isTurnReport(from: note.childID) }
            waking.removeAll { $0.isTurnReport(from: note.childID) }
        }
        if wakes {
            waking.append(note)
            if note.kind != .turnReport, messageWaitingSince == nil { messageWaitingSince = activity.now }
        } else {
            held.append(note)
        }
        return dueWake(activity)
    }

    /// Drops the waiting quota alerts on `windows` alone, or all of them for
    /// nil: a newer alert replaces them, or nothing watches any more.
    mutating func withdrawQuotaAlerts(on windows: Set<String>?) {
        drop { $0.isQuotaAlert(on: windows) }
    }

    /// Drops the waiting notes `ids` name, and returns them.
    mutating func removeWaiting(_ ids: Set<UUID>) -> [Note] {
        defer { drop { $0.isRemoved(by: ids) } }
        return (held + waking).filter { $0.isRemoved(by: ids) }
    }

    private mutating func drop(where isDropped: (Note) -> Bool) {
        held.removeAll(where: isDropped)
        waking.removeAll(where: isDropped)
        if !waking.contains(where: { $0.kind != .turnReport }) { messageWaitingSince = nil }
    }

    /// Keeps the waiting quota alerts on any of `windows` from waking the
    /// parent, which could not run the turn.
    mutating func holdQuotaAlerts(onAnyOf windows: Set<String>) {
        let alerts = waking.filter { $0.isQuotaAlert(onAnyOf: windows) }
        guard !alerts.isEmpty else { return }
        held += alerts
        waking.removeAll { $0.isQuotaAlert(onAnyOf: windows) }
        if !waking.contains(where: { $0.kind != .turnReport }) { messageWaitingSince = nil }
    }

    /// The notes to deliver now that the parent's turn has ended, or nil.
    /// `activity.parentIsWorking` is true when the parent went straight on to
    /// a queued message, whose end delivers them instead.
    mutating func parentTurnFinished(interrupted: Bool, _ activity: Activity) -> [Note]? {
        if interrupted { isInterrupted = true }
        return dueWake(activity)
    }

    /// The notes to deliver now that a child stopped counting as working
    /// without finishing a turn: it closed, or it ran past the limit.
    mutating func childrenChanged(_ activity: Activity) -> [Note]? {
        dueWake(activity)
    }

    /// Notes a wake could not deliver, held for the user's next message.
    /// A turn report already waiting from the same child is newer, so it stays.
    mutating func deliveryFailed(_ notes: [Note]) {
        held = notes.filter(isNotSuperseded) + held
    }

    /// Notes taken for a turn that never carried them go back where they
    /// were, so a waking one can still wake the parent.
    mutating func notesPutBack(_ taken: Taken, _ activity: Activity) -> [Note]? {
        held = taken.held.filter(isNotSuperseded) + held
        waking = taken.waking.filter(isNotSuperseded) + waking
        if messageWaitingSince == nil, waking.contains(where: { $0.kind != .turnReport }) {
            messageWaitingSince = activity.now
        }
        return dueWake(activity)
    }

    /// Whether `note` is not a turn report older than one already waiting.
    private func isNotSuperseded(_ note: Note) -> Bool {
        note.kind != .turnReport || !(held + waking).contains { $0.isTurnReport(from: note.childID) }
    }

    /// Whether `note` is waiting for the user's next message rather than
    /// for a turn to end.
    func waitsForUser(_ note: Note) -> Bool {
        held.contains(note) || (isInterrupted && waking.contains(note))
    }

    /// Whether `note` goes out on its own, with no message from the user.
    func waitsForTurnEnd(_ note: Note) -> Bool {
        !isInterrupted && waking.contains(note)
    }

    /// The notes taken in one go, split by whether they were waking.
    struct Taken: Equatable {
        var held: [Note] = []
        var waking: [Note] = []
        var all: [Note] { held + waking }
    }

    /// Every note, to go in front of the message the user is sending.
    mutating func userWillSend() -> Taken {
        isInterrupted = false
        return takeAll()
    }

    /// The session that started this one gave it work again, so notes wake it
    /// as before.
    mutating func parentPutToWork() { isInterrupted = false }

    /// The work never arrived, so the interrupt still stands.
    mutating func parentCouldNotReach() { isInterrupted = true }

    /// What a message Plume sends in the user's name carries, such as the one
    /// that resumes a turn the CLI cut off.
    mutating func plumeWillSend(parentIsLimited: Bool) -> Taken {
        isInterrupted = false
        if !parentIsLimited { holdLimitedSendersNotes() }
        return takeAllButThoseNeedingUser()
    }

    /// The held notes no child sent, for a turn someone other than the user
    /// starts. None while the tab is interrupted.
    mutating func takeHeldFromOutside(parentIsLimited: Bool) -> [Note] {
        guard !isInterrupted else { return [] }
        if !parentIsLimited { holdLimitedSendersNotes() }
        func isTaken(_ note: Note) -> Bool { note.kind == .fromOutside && !note.needsUser }
        defer { held.removeAll(where: isTaken) }
        return held.filter(isTaken)
    }

    private mutating func holdLimitedSendersNotes() {
        func isMoved(_ note: Note) -> Bool { note.isFromLimitedSender && !note.needsUser }
        guard (held + waking).contains(where: isMoved) else { return }
        held += waking.filter(isMoved)
        waking.removeAll(where: isMoved)
        for index in held.indices where isMoved(held[index]) { held[index].needsUser = true }
        if !waking.contains(where: { $0.kind != .turnReport }) { messageWaitingSince = nil }
    }

    private mutating func dueWake(_ activity: Activity) -> [Note]? {
        guard !isInterrupted, !activity.parentIsWorking, !activity.parentAwaitsPlanAnswer, !waking.isEmpty
        else { return nil }
        // Only for an idle parent: while Codex starts a turn, a limited one's access is unknown.
        if !activity.parentIsLimited { holdLimitedSendersNotes() }
        guard !waking.isEmpty else { return nil }
        if activity.childIsWorking || waking.allSatisfy(\.isRemovalNotice) {
            guard let messageWakeDeadline, activity.now >= messageWakeDeadline else { return nil }
        }
        return takeAllButThoseNeedingUser().all
    }

    private mutating func takeAllButThoseNeedingUser() -> Taken {
        let kept = held.filter(\.needsUser)
        held.removeAll(where: \.needsUser)
        defer { held = kept }
        return takeAll()
    }

    private mutating func takeAll() -> Taken {
        defer {
            held = []
            waking = []
            messageWaitingSince = nil
        }
        return Taken(held: held, waking: waking)
    }
}

nonisolated private extension ChildSessionWakePolicy.Note {
    func isTurnReport(from child: UUID?) -> Bool {
        kind == .turnReport && childID == child
    }
}
