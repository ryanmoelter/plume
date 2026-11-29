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
            ghInstalled = await Task.detached {
                ClaudeCLILocator.isAvailable(commandName: "gh", refresh: true)
            }.value
        }
    }
}
