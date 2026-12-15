import SwiftUI

/// Picks the value a bulk Remote Control toggle sets.
nonisolated enum RemoteControlBulkTarget {
    /// Turns everything off only when strictly more than half is on.
    static func majorityTarget(for states: [Bool]) -> Bool {
        let onCount = states.filter { $0 }.count
        return !(onCount * 2 > states.count)
    }

    static func negated(_ state: Bool) -> Bool { !state }
}

/// A tab's session as the bulk toggles see it.
@MainActor
struct RemoteControlEndpoint {
    let session: any AgentSession

    /// Nil unless the session is live and has Remote Control.
    init?(tabID: UUID) {
        guard let session = AgentSessionManager.shared.existingSession(for: tabID),
              !session.hasExited,
              session is CodexSession || session is HeadlessSession
        else { return nil }
        self.session = session
    }

    private var codexRemote: CodexRemoteControl? {
        (session as? CodexSession)?.effectiveRemoteControl
    }

    var isOn: Bool {
        if let codexRemote { return codexRemote.isAvailableForRemoteAccess }
        return session.isRemotelyControlled
    }

    func setEnabled(_ enabled: Bool) {
        if let codexRemote {
            Task { await codexRemote.setEnabled(enabled) }
        } else {
            (session as? HeadlessSession)?.setRemoteControl(enabled: enabled)
        }
    }

    static func liveChildren(of tabID: UUID) -> [RemoteControlEndpoint] {
        ChildSessionIndex.shared.children(of: tabID).compactMap { RemoteControlEndpoint(tabID: $0.id) }
    }

    static func liveAgents(in task: WorkTask) -> [RemoteControlEndpoint] {
        task.orderedLiveTabs.filter { $0.kind == .agent }.compactMap { RemoteControlEndpoint(tabID: $0.id) }
    }
}

/// The task context menu's Remote Control item for every agent in the task.
struct TaskRemoteControlAllButton: View {
    let task: WorkTask

    static func isOffered(for task: WorkTask) -> Bool {
        RemoteControlEndpoint.liveAgents(in: task).count >= 2
    }

    static func apply(to task: WorkTask) {
        let endpoints = RemoteControlEndpoint.liveAgents(in: task)
        let target = RemoteControlBulkTarget.majorityTarget(for: endpoints.map(\.isOn))
        endpoints.forEach { $0.setEnabled(target) }
    }

    static func title(for task: WorkTask) -> String {
        let states = RemoteControlEndpoint.liveAgents(in: task).map(\.isOn)
        let target = RemoteControlBulkTarget.majorityTarget(for: states)
        return "Turn \(target ? "On" : "Off") Remote Control for All Agents"
    }

    var body: some View {
        Button { Self.apply(to: task) } label: {
            Label(Self.title(for: task), systemImage: StatusSymbol.remoteControl.name)
        }
        .plainMenuIcon()
        .plumeID(AccessibilityID.taskRemoteControlAllButton, label: TitleStore.shared.displayTitle(for: task))
    }
}
