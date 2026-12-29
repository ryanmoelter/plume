import SwiftData
import SwiftUI

/// Picks the value a bulk Remote Control toggle sets.
nonisolated enum RemoteControlBulkTarget {
    /// Turns everything off only when strictly more than half is on.
    static func majorityTarget(for states: [Bool]) -> Bool {
        let onCount = states.filter { $0 }.count
        return !(onCount * 2 > states.count)
    }

    static func negated(_ state: Bool) -> Bool { !state }

    static func needsChange(current: Bool, target: Bool) -> Bool { current != target }
}

/// A tab's Remote Control as the bulk toggles see it.
@MainActor
struct RemoteControlEndpoint {
    private let session: (any AgentSession)?
    /// A Claude Code tab with no running process whose next launch turns
    /// Remote Control back on. It counts as on, and turning it off writes
    /// `off` to the tab.
    private let tabReconnectingOnResume: TaskTab?

    init?(tab: TaskTab) {
        self.init(tab: tab, session: AgentSessionManager.shared.existingSession(for: tab.id))
    }

    init?(tabID: UUID, in context: ModelContext?) {
        let session = AgentSessionManager.shared.existingSession(for: tabID)
        self.init(tab: TaskStore.openTab(tabID, in: context), session: session)
    }

    /// Nil unless the session is live and has Remote Control, or the tab
    /// reconnects on resume.
    init?(tab: TaskTab?, session: (any AgentSession)?) {
        if let session, !session.hasExited,
           session is CodexSession || session is HeadlessSession || session is AntigravitySession {
            self.session = session
            tabReconnectingOnResume = nil
        } else if let tab, tab.reconnectsRemoteControlOnResume(session: session) {
            self.session = nil
            tabReconnectingOnResume = tab
        } else {
            return nil
        }
    }

    private var codexRemote: CodexRemoteControl? {
        (session as? CodexSession)?.effectiveRemoteControl
    }

    private var antigravityRemote: AntigravityRemoteControl? {
        (session as? AntigravitySession)?.remoteControl
    }

    var isOn: Bool {
        if tabReconnectingOnResume != nil { return true }
        if let codexRemote { return codexRemote.isAvailableForRemoteAccess }
        if let antigravityRemote { return antigravityRemote.isAvailableForRemoteAccess }
        return session?.isRemotelyControlled == true
    }

    func setEnabled(_ enabled: Bool) {
        if let tab = tabReconnectingOnResume {
            if !enabled { tab.cancelRemoteControlOnResume() }
        } else if let codexRemote {
            Task { await codexRemote.setEnabled(enabled) }
        } else if let antigravityRemote {
            Task { await antigravityRemote.setEnabled(enabled) }
        } else {
            (session as? HeadlessSession)?.setRemoteControl(enabled: enabled)
        }
    }

    /// A second enable would drop a connected session back to connecting.
    /// An off always reaches a live Claude Code session, even one that reads
    /// off, so it cancels an enable still waiting on the `initialize` reply.
    func setEnabledIfNeeded(_ target: Bool) {
        let cancelsPendingEnable = !target && session is HeadlessSession
        guard cancelsPendingEnable || RemoteControlBulkTarget.needsChange(current: isOn, target: target)
        else { return }
        setEnabled(target)
    }

    static func agents(in task: WorkTask) -> [RemoteControlEndpoint] {
        task.orderedLiveTabs.filter { $0.kind == .agent }.compactMap { RemoteControlEndpoint(tab: $0) }
    }
}

/// The task context menu's Remote Control item for every agent in the task.
struct TaskRemoteControlAllButton: View {
    let task: WorkTask

    static func isOffered(for task: WorkTask) -> Bool {
        RemoteControlEndpoint.agents(in: task).count >= 2
    }

    static func apply(to task: WorkTask) {
        let endpoints = RemoteControlEndpoint.agents(in: task)
        let target = RemoteControlBulkTarget.majorityTarget(for: endpoints.map(\.isOn))
        endpoints.forEach { $0.setEnabledIfNeeded(target) }
    }

    static func title(for task: WorkTask) -> String {
        let states = RemoteControlEndpoint.agents(in: task).map(\.isOn)
        let target = RemoteControlBulkTarget.majorityTarget(for: states)
        return "\(target ? "Connect" : "Disconnect") Remote Control (All)"
    }

    var body: some View {
        Button { Self.apply(to: task) } label: {
            Label(Self.title(for: task), systemImage: StatusSymbol.remoteControl.name)
        }
        .plainMenuIcon()
    }
}
