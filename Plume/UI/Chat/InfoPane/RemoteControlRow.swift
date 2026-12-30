import AppKit
import SwiftData
import SwiftUI

/// Remote Control as the info pane shows it, from either CLI.
enum RemoteControlStatus: Equatable {
    /// `reconnectsOnResume` is an exited Claude Code session whose tab will
    /// turn Remote Control back on when it relaunches.
    case off, connecting, on, reconnectsOnResume, failed(String)

    init(claude state: RemoteControlState) {
        switch state {
        case .disconnected: self = .off
        case .connecting: self = .connecting
        case .connected: self = .on
        case .failed(let error): self = .failed(error)
        }
    }

    init(codex remote: CodexRemoteControl) {
        // Pairing/device-management failures do not turn off a live host.
        if remote.status == .connected {
            self = .on
        } else if remote.status == .connecting || remote.operation == .enabling {
            self = .connecting
        } else if let error = remote.operationError {
            self = .failed(error)
        } else if remote.status == .errored {
            self = .failed("Codex could not establish remote access")
        } else {
            self = .off
        }
    }

    init(antigravity remote: AntigravityRemoteControl) {
        // Pairing/unpair failures do not turn off a live host.
        if remote.status == .connected {
            self = .on
        } else if remote.status == .connecting || remote.operation == .enabling {
            self = .connecting
        } else if let error = remote.operationError {
            self = .failed(error)
        } else if remote.status == .errored {
            self = .failed("Antigravity could not establish remote access")
        } else {
            self = .off
        }
    }

    /// Nil for a session that has no Remote Control at all.
    init?(session: any AgentSession) {
        if let codex = session as? CodexSession {
            self.init(codex: codex.effectiveRemoteControl)
        } else if let antigravity = session as? AntigravitySession {
            self.init(antigravity: antigravity.remoteControl)
        } else if let claude = session as? HeadlessSession {
            self.init(claude: claude.remoteControl)
        } else {
            return nil
        }
    }

    var title: String {
        switch self {
        case .off: "Remote Control is off"
        case .connecting: "Remote Control is connecting…"
        case .on: "Remote Control is on"
        case .reconnectsOnResume: "Remote Control reconnects on resume"
        case .failed: "Remote Control failed"
        }
    }

    var accessibilityValue: String {
        switch self {
        case .off: "Off"
        case .connecting: "Connecting"
        case .on: "On"
        case .reconnectsOnResume: "Reconnects on resume"
        case .failed(let message): "Failed: \(message)"
        }
    }

    var symbol: String {
        switch self {
        case .on, .connecting, .reconnectsOnResume: StatusSymbol.remoteControl.name
        case .off, .failed: "\(StatusSymbol.remoteControl.name).slash"
        }
    }
}

/// The info pane's Remote Control row, driving the same `setRemoteControl`
/// the typed `/rc` does.
struct RemoteControlRow: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.modelContext) private var context
    let session: any AgentSession
    var childTabIDs: [UUID] = []
    @State private var showsCodexDetails = false
    @State private var showsAntigravityDetails = false

    private var codexRemote: CodexRemoteControl? {
        (session as? CodexSession)?.effectiveRemoteControl
    }

    private var antigravityRemote: AntigravityRemoteControl? {
        (session as? AntigravitySession)?.remoteControl
    }

    /// The tab of an exited Claude Code session whose next launch turns
    /// Remote Control back on.
    private var tabReconnectingOnResume: TaskTab? {
        guard let claude = session as? HeadlessSession,
              let tab = TaskStore.openTab(claude.tabID, in: context),
              tab.reconnectsRemoteControlOnResume(session: claude)
        else { return nil }
        return tab
    }

    private var status: RemoteControlStatus {
        if tabReconnectingOnResume != nil { return .reconnectsOnResume }
        return RemoteControlStatus(session: session) ?? .off
    }

    private var isEnabled: Bool {
        if let remote = codexRemote { return remote.isAvailableForRemoteAccess }
        if let remote = antigravityRemote { return remote.isAvailableForRemoteAccess }
        switch status {
        case .on, .connecting, .reconnectsOnResume: return true
        case .off, .failed: return false
        }
    }

    private var childEndpoints: [RemoteControlEndpoint] {
        childTabIDs.compactMap { RemoteControlEndpoint(tabID: $0, in: context) }
    }

    private var childrenTitle: String {
        "\(isEnabled ? "Disconnect" : "Connect") Remote Control + Children"
    }

    private func toggleChildren() {
        let enabled = RemoteControlBulkTarget.negated(isEnabled)
        childEndpoints.forEach { $0.setEnabledIfNeeded(enabled) }
        toggle(to: enabled)
    }

    var body: some View {
        menu
            .help(helpText)
            .plumeMenuItem(
                AccessibilityID.infoPaneRemoteControlChildrenItem,
                value: childrenTitle,
                isPresent: !childEndpoints.isEmpty,
                invoke: toggleChildren
            )
            .sheet(isPresented: $showsCodexDetails) {
            if let remote = codexRemote { CodexRemoteControlPanel(remote: remote) }
        }
            .sheet(isPresented: $showsAntigravityDetails) {
            if let remote = antigravityRemote { AntigravityRemoteControlPanel(remote: remote) }
        }
    }

    private var menu: some View {
        Menu {
            Button(isEnabled ? "Disconnect Remote Control" : "Connect Remote Control", action: toggle)
                .disabled(codexRemote?.operation == .disabling || antigravityRemote?.operation == .disabling)
            if !childEndpoints.isEmpty {
                Button(action: toggleChildren) {
                    Text(childrenTitle)
                    Text("For this agent and its children")
                }
            }
            if codexRemote != nil {
                Button("Pair and Manage Devices…") { showsCodexDetails = true }
            } else if antigravityRemote != nil {
                Button("Pair and Manage Devices…") { showsAntigravityDetails = true }
            } else if let claude = session as? HeadlessSession,
                      case .connected(let link) = claude.remoteControl,
                      let url = link.shareableURL {
                Button("Copy Remote Control Link") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url, forType: .string)
                }
            }
        } label: {
            HStack(spacing: InfoPaneLayout.columnSpacing) {
                InfoPaneIcon {
                    IconTransition(symbol: status.symbol) {
                        Image(systemName: $0)
                    }
                }
                    .foregroundStyle(tint)
                FadeWipeText(status.title) {
                    Text($0)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: Spacing.xxs)
                Image(systemName: "ellipsis")
                    .foregroundStyle(colors.selection)
                    .frame(width: InfoPaneLayout.iconColumnWidth)
            }
        }
        .menuStyle(.button)
        .buttonStyle(InfoPaneRowButtonStyle())
        .menuIndicator(.hidden)
        .accessibilityLabel("Remote Control")
        .accessibilityValue(status.accessibilityValue)
        .plumeID(AccessibilityID.infoPaneRemoteControlMenu, value: status.accessibilityValue,
                 invoke: codexRemote != nil ? { showsCodexDetails = true } : antigravityRemote != nil ? { showsAntigravityDetails = true } : nil)
    }

    private func toggle() { toggle(to: !isEnabled) }

    private func toggle(to enabled: Bool) {
        if let tab = tabReconnectingOnResume {
            if !enabled { tab.cancelRemoteControlOnResume() }
        } else if let remote = codexRemote {
            if enabled { showsCodexDetails = true }
            Task { await remote.setEnabled(enabled) }
        } else if let remote = antigravityRemote {
            if enabled { showsAntigravityDetails = true }
            Task { await remote.setEnabled(enabled) }
        } else if let claude = session as? HeadlessSession {
            claude.setRemoteControl(enabled: enabled)
        }
    }

    private var tint: AnyShapeStyle {
        switch status {
        case .on: AnyShapeStyle(colors.attention)
        case .failed: AnyShapeStyle(colors.danger)
        case .connecting, .reconnectsOnResume, .off: AnyShapeStyle(Emphasis.primary.textHierarchy)
        }
    }

    private var helpText: String {
        switch status {
        case .on:
            codexRemote != nil
                ? "Remote Control is on — manage this Codex host and paired devices"
                : antigravityRemote != nil
                    ? "Remote Control is on — manage this Antigravity host and connected devices"
                    : "Remote Control is on — this session is on claude.ai/code"
        case .connecting: "Connecting to Remote Control…"
        case .reconnectsOnResume: "Remote Control turns back on with this session's next message"
        case .failed(let message): "Remote Control failed: \(message)"
        case .off:
            codexRemote != nil
                ? "Remote Control — pair a device with this Codex host"
                : antigravityRemote != nil
                    ? "Remote Control — connect this Antigravity host for remote access"
                    : "Remote Control — drive this session from your phone or claude.ai/code"
        }
    }
}
