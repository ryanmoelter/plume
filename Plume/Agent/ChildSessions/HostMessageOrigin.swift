import Foundation

/// Who a host message speaks for, so one the user takes off a queue goes
/// back to its sender instead of into the composer.
enum HostMessageOrigin: Equatable {
    /// Notes from child sessions, waking their parent.
    case notes([ChildSessionWakePolicy.Note])
    /// Notes from outside the recipient's child sessions, each naming its
    /// sender in `childID`. With `wakes` they may start a turn by themselves.
    case outsideNotes([ChildSessionWakePolicy.Note], wakes: Bool = true)
    /// Notes riding in front of a message the user wrote.
    case preamble(ChildSessionWakePolicy.Taken)
    /// The parent's brief or message to a child.
    case fromParent(text: String)
}

/// Why a session hands back host messages its agent never read.
enum HostMessageReturn {
    /// The user took them off the queue or withdrew them.
    case withdrawnByUser
    /// The session failed or stopped first, or had no turn to put them in.
    case undelivered
}

extension HostMessage {
    /// Notes as a message of their own. The wake footer talks about the
    /// recipient's child sessions, so notes from elsewhere alone get none.
    init(notes: [ChildSessionWakePolicy.Note], wakes: Bool = true, sessionsStillWorking: Bool = false) {
        let text = ChildSessionCoordinator.joined(notes)
        let isFromOutside = notes.allSatisfy { $0.kind == .fromOutside }
        let footer = isFromOutside ? "" : "\n\n" + ChildSessionFormats.wakeFooter(sessionsStillWorking: sessionsStillWorking)
        self.init(
            display: [.text(ChildSessionFormats.summary(ofNotes: text))],
            wire: [.text(text + footer)],
            origin: isFromOutside ? .outsideNotes(notes, wakes: wakes) : .notes(notes)
        )
    }

    /// The notes it delivers as a turn of its own.
    var notes: [ChildSessionWakePolicy.Note] {
        switch origin {
        case .notes(let notes), .outsideNotes(let notes, _): notes
        case .preamble, .fromParent, nil: []
        }
    }

    /// Without the quota alerts on `windows`, or any for nil. Nil when it
    /// held nothing else.
    func withoutQuotaAlerts(on windows: Set<String>?) -> HostMessage? {
        without { $0.isQuotaAlert(on: windows) }
    }

    /// Without the notes `isDropped` matches. Nil when it held nothing else.
    func without(_ isDropped: (ChildSessionWakePolicy.Note) -> Bool) -> HostMessage? {
        func isKept(_ note: ChildSessionWakePolicy.Note) -> Bool { !isDropped(note) }
        switch origin {
        case .notes(let notes), .outsideNotes(let notes, _):
            let kept = notes.filter(isKept)
            if kept.count == notes.count { return self }
            return kept.isEmpty ? nil : HostMessage(
                notes: kept, wakes: mayStartTurn,
                sessionsStillWorking: wire.plainText.hasSuffix(ChildSessionFormats.wakeFooterWhileWorking)
            )
        case .preamble(let taken):
            let kept = ChildSessionWakePolicy.Taken(held: taken.held.filter(isKept), waking: taken.waking.filter(isKept))
            if kept == taken { return self }
            return kept.all.isEmpty ? nil : HostMessage(preamble: kept)
        case .fromParent, nil:
            return self
        }
    }

    init(preamble taken: ChildSessionWakePolicy.Taken) {
        let text = ChildSessionCoordinator.joined(taken.all)
        self.init(display: [.text(text)], wire: [.text(text)], origin: .preamble(taken))
    }

    /// Starting no turn, when it holds only quota alerts on any of `windows`.
    func holdingQuotaAlerts(onAnyOf windows: Set<String>) -> HostMessage {
        guard case .outsideNotes(let notes, wakes: true) = origin,
              notes.allSatisfy({ $0.isQuotaAlert(onAnyOf: windows) })
        else { return self }
        return HostMessage(display: display, wire: wire, origin: .outsideNotes(notes, wakes: false))
    }
}

extension [QueuedMessage] {
    /// Rewrites the host messages, dropping those `rewrite` returns nil for.
    /// Returns the ones left with nothing that may start a turn, taken out.
    mutating func rewriteHostMessages(_ rewrite: (HostMessage) -> HostMessage?) -> [HostMessage] {
        var held: [HostMessage] = []
        let rewritten = compactMap { message -> QueuedMessage? in
            guard !message.parts.hosts.isEmpty else { return message }
            let parts = message.parts.compactMap { part -> QueuedMessage.Part? in
                guard case .host(let host) = part else { return part }
                return rewrite(host).map { .host($0) }
            }
            if parts == message.parts { return message }
            guard parts.userBlocks != nil || parts.hosts.contains(where: \.mayStartTurn) else {
                held += parts.hosts
                return nil
            }
            return QueuedMessage(id: message.id, parts: parts, isRecoveryContinue: message.isRecoveryContinue, opensChat: message.opensChat)
        }
        if rewritten != self { self = rewritten }
        return held
    }

    /// Takes out the messages neither the user nor the parent session sent.
    mutating func takeUnasked() -> [HostMessage] {
        let unasked = filter { !$0.parts.areAskedFor }
        if !unasked.isEmpty { removeAll { !$0.parts.areAskedFor } }
        return unasked.flatMap(\.parts.hosts)
    }
}
