import SwiftData
import SwiftUI

/// Whether a task's context menu should offer to toggle Remote Control, and
/// which tab it would act on.
///
/// Only the headless transport qualifies — a terminal tab runs its CLI's own
/// TUI, which offers remote control itself. A task with more than one agent
/// tab has no single tab for the toggle to mean, so it needs exactly one.
enum TaskRemoteControl {
    static func toggleableTab(in task: WorkTask) -> TaskTab? {
        let agentTabs = task.orderedLiveTabs.filter { $0.kind == .agent }
        guard agentTabs.count == 1,
              let tab = agentTabs.first,
              tab.provider.supportsRemoteControl,
              tab.transport == .headless
        else { return nil }
        return tab
    }
}

/// The task context menu's Remote Control toggle, shown only when
/// `TaskRemoteControl.toggleableTab` finds a tab for it to act on.
///
/// Codex pairing stays in the statusline's Remote Control menu: turning the
/// host on needs no paired device, so the toggle never opens that sheet.
struct TaskRemoteControlToggle: View {
    @Environment(\.modelContext) private var context
    let tabID: UUID

    private var session: (any AgentSession)? {
        AgentSessionManager.shared.existingSession(for: tabID)
    }

    /// Turning it off here is the only way to stop the next message
    /// relaunching it.
    private var tabReconnectingOnResume: TaskTab? {
        guard let tab = TaskStore.openTab(tabID, in: context),
              tab.reconnectsRemoteControlOnResume(session: session)
        else { return nil }
        return tab
    }

    private var reconnectsOnResume: Bool { tabReconnectingOnResume != nil }

    private var codexRemote: CodexRemoteControl? {
        (session as? CodexSession)?.effectiveRemoteControl
    }

    private var antigravityRemote: AntigravityRemoteControl? {
        (session as? AntigravitySession)?.remoteControl
    }

    private var isOn: Bool {
        if let codexRemote { return codexRemote.isAvailableForRemoteAccess }
        if let antigravityRemote { return antigravityRemote.isAvailableForRemoteAccess }
        return reconnectsOnResume || session?.isRemotelyControlled == true
    }

    private func setEnabled(_ enabled: Bool) {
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

    var body: some View {
        Toggle(isOn: Binding(get: { isOn }, set: setEnabled)) {
            let symbol = StatusSymbol.remoteControl.name
            Label("Remote Control", systemImage: isOn ? symbol : "\(symbol).slash")
        }
            .plainMenuIcon()
            .plumeID(AccessibilityID.taskRemoteControlToggle)
            // Nothing to turn on before the tab's agent has run or once it's
            // exited, nor anything to toggle while Codex is still turning
            // the host off.
            .disabled(
                (!reconnectsOnResume && (session == nil || session?.hasExited == true))
                    || codexRemote?.operation == .disabling
                    || antigravityRemote?.operation == .disabling
            )
    }
}
