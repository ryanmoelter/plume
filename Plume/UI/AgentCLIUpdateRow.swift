import AppKit
import SwiftUI

struct AgentCLIUpdateRow: View {
    let provider: AgentProviderKind
    let title: String
    let state: AgentCLIUpdateState?
    let idPrefix: String
    let onUpdate: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @State private var copiedCommand: String?
    @State private var copyCount = 0

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xs) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Label {
                        Text(title)
                    } icon: {
                        AgentProviderIcon(provider: provider)
                    }
                    Text(versionText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: Spacing.xxs)
                action
            }

            if let release = state?.release, release.isOutdated,
               case .manual(let command?) = release.action {
                VStack(alignment: .leading, spacing: Spacing.xxs) {
                    Text(command)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                    Text("Run in Terminal, then check again in Settings → Agents.")
                        .font(.caption)
                }
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if let error = state?.error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(ChatRole.danger(for: colorScheme))
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(error)
                    .plumeID("\(idPrefix)-error", label: provider.rawValue, value: error)
            }
        }
        .controlSize(.small)
        .plumeID("\(idPrefix)-row", label: provider.rawValue, value: versionText)
        .task(id: copyCount) {
            guard copiedCommand != nil else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copiedCommand = nil
        }
    }

    private var versionText: String {
        if state?.needsVerification == true {
            return "Couldn’t verify installed version"
        }
        guard let release = state?.release else {
            return state?.isChecking == true ? "Checking for updates…" : "Installed"
        }
        let installed = "Installed \(release.installed)"
        if release.isOutdated {
            return "\(installed) · Available \(release.latest)"
        }
        return state?.error == nil ? "\(installed) · Up to date" : installed
    }

    @ViewBuilder
    private var action: some View {
        if let state, state.isUpdating || (state.needsVerification && state.isChecking) {
            let title = state.needsVerification ? "Checking…" : "Updating…"
            HStack(spacing: Spacing.xs) {
                ProgressView()
                Text(title)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .fixedSize()
            .plumeID("\(idPrefix)-progress", label: provider.rawValue, value: title)
        } else if state?.needsVerification == true {
            updateButton("Check Again")
        } else if let release = state?.release, release.isOutdated {
            switch release.action {
            case .automatic:
                updateButton(state?.isUpdateFailure == true ? "Retry" : "Update")
            case .manual(let command?):
                Button(copiedCommand == command ? "Copied" : "Copy Command") { copy(command) }
                    .buttonStyle(.bordered)
                    .help("Copy the update command to run in Terminal")
                    .plumeID("\(idPrefix)-copy-command", label: provider.rawValue, value: command, invoke: { copy(command) })
            case .manual(nil):
                let url = AgentCLIInstallation.downloadURL(for: provider)
                Link(destination: url) {
                    Label("Update Instructions", systemImage: "arrow.up.right.square")
                }
                .buttonStyle(.bordered)
                .plumeID("\(idPrefix)-instructions", label: provider.rawValue, invoke: { openURL(url) })
            }
        }
    }

    private func updateButton(_ title: String) -> some View {
        Button(title, action: onUpdate)
            .buttonStyle(.bordered)
            .plumeID("\(idPrefix)-update", label: provider.rawValue, value: title, invoke: onUpdate)
            .disabled(state?.isChecking == true)
    }

    private func copy(_ command: String) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(command, forType: .string) {
            copiedCommand = command
            copyCount += 1
        }
    }
}
