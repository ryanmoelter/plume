import SwiftUI

struct IntegrationsSettingsPane: View {
    @State private var settings = AppSettings.shared
    @State private var installedCommands: Set<String>?

    var body: some View {
        Form {
            Section("Code Hosting") {
                Toggle("Show pull and merge request status in the sidebar", isOn: $settings.showsPullRequestStatus)
                    .toggleStyle(.switch)
                setup(
                    "GitHub",
                    command: "gh",
                    installURL: URL(string: "https://cli.github.com")!
                )
                setup(
                    "GitLab",
                    command: "glab",
                    installURL: URL(string: "https://gitlab.com/gitlab-org/cli#installation")!
                )
            }

            LinearSettingsSection()

            RemoteDevicesSettingsSection()

            Section {
                Stepper(value: $settings.maxConcurrentSimulators, in: DeviceLimits.maxSimulatorsRange) {
                    Text("Booted at once: \(settings.maxConcurrentSimulators)")
                    Text("Counts simulators booted by hand too. At the limit, `plume devices` shuts down the one it booted that has been idle longest.")
                        .foregroundStyle(.secondary)
                }
                .plumeID(
                    "settings.maxSimulators",
                    value: String(settings.maxConcurrentSimulators),
                    setValue: { value in Int(value).map { settings.maxConcurrentSimulators = $0 } }
                )
            } header: {
                Text("Simulators")
            }
        }
        .formStyle(.grouped)
        .task {
            installedCommands = await Task.detached {
                Set(["gh", "glab"].filter { ClaudeCLILocator.isAvailable(commandName: $0, refresh: true) })
            }.value
        }
    }

    private func setup(_ name: String, command: String, installURL: URL) -> some View {
        LabeledContent {
            if installedCommands?.contains(command) == false {
                Link(destination: installURL) {
                    Label("Install", systemImage: "arrow.up.right.square")
                }
                .buttonStyle(.bordered)
                .plumeID("settings-install-cli", label: command)
            }
        } label: {
            Text(name)
            Text("Sign in from Terminal with \(command) auth login")
                .foregroundStyle(.secondary)
        }
    }
}
