import SwiftUI

struct IntegrationsSettingsPane: View {
    @State private var settings = AppSettings.shared
    @State private var ghInstalled: Bool?

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    HStack {
                        if ghInstalled == false {
                            Link(destination: URL(string: "https://cli.github.com")!) {
                                HStack(spacing: 4) {
                                    Text("Install")
                                    Image(systemName: "arrow.up.right.square")
                                }
                            }
                            .buttonStyle(.bordered)
                            .plumeID("settings-install-cli", label: "gh")
                        }
                        Toggle("Show PR status in the sidebar", isOn: $settings.showsPullRequestStatus)
                            .labelsHidden()
                            .toggleStyle(.switch)
                    }
                } label: {
                    Text("Show PR status in the sidebar")
                    Text("Requires `gh` to be installed")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("GitHub")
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
            ghInstalled = await Task.detached {
                ClaudeCLILocator.isAvailable(commandName: "gh", refresh: true)
            }.value
        }
    }
}
