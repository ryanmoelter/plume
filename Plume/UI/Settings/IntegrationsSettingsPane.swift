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
                    Text("Simulators: \(settings.maxConcurrentSimulators)")
                }
                .plumeID(
                    "settings.maxSimulators",
                    value: String(settings.maxConcurrentSimulators),
                    setValue: { value in Int(value).map { settings.maxConcurrentSimulators = $0 } }
                )
                Stepper(value: $settings.maxConcurrentEmulators, in: DeviceLimits.emulators.range) {
                    Text("Emulators: \(settings.maxConcurrentEmulators)")
                }
                .plumeID(
                    "settings.maxEmulators",
                    value: String(settings.maxConcurrentEmulators),
                    setValue: { value in Int(value).map { settings.maxConcurrentEmulators = $0 } }
                )
                Stepper(value: $settings.maxConcurrentVMs, in: DeviceLimits.vms.range) {
                    Text("VMs: \(settings.maxConcurrentVMs)")
                }
                .plumeID(
                    "settings.maxVMs",
                    value: String(settings.maxConcurrentVMs),
                    setValue: { value in Int(value).map { settings.maxConcurrentVMs = $0 } }
                )
                Stepper(value: $settings.maxBootedDevices, in: DeviceLimits.total.range) {
                    Text("Total: \(settings.maxBootedDevices)")
                }
                .plumeID(
                    "settings.maxBootedDevices",
                    value: String(settings.maxBootedDevices),
                    setValue: { value in Int(value).map { settings.maxBootedDevices = $0 } }
                )
            } header: {
                Text("Devices")
            } footer: {
                Text("Limits devices booted at once, including simulators and emulators started by hand. At a limit, Plume shuts down a device it booted that has been idle longest.")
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
