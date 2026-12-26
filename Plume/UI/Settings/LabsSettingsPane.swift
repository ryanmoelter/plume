import SwiftUI

/// Experimental features, each off until the user opts in.
struct LabsSettingsPane: View {
    @State private var settings = AppSettings.shared

    private static let vmSetupGuide = URL(string: "https://github.com/ryanmoelter/plume/blob/main/docs/vm-testing.md")!

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.labsVMsEnabled) {
                    Text("macOS VMs for testing")
                    Text("Run a macOS VM from a device tab or `plume devices --kind=vm`. Needs macOS 27 and a base image.")
                }
                .plumeID(
                    AccessibilityID.labsVMsToggle,
                    value: String(settings.labsVMsEnabled),
                    setValue: { settings.labsVMsEnabled = ($0 == "true" || $0 == "1") }
                )
                Link(destination: Self.vmSetupGuide) {
                    HStack(spacing: 4) {
                        Text("Setup guide")
                        Image(systemName: "arrow.up.right.square")
                    }
                }
                .foregroundStyle(.tint)
                .plumeID("labs-vms-setup-guide-link")
            }
            Section {
                Toggle(isOn: $settings.labsReviewEnabled) {
                    Text("Review")
                    Text("Review a task's changes and GitHub pull requests in a tab.")
                }
                .plumeID(
                    AccessibilityID.labsReviewToggle,
                    value: String(settings.labsReviewEnabled),
                    setValue: { settings.labsReviewEnabled = ($0 == "true" || $0 == "1") }
                )
            }
            Section {
                Toggle(isOn: $settings.labsIssuesEnabled) {
                    Text("Issues")
                    Text("Browse and edit Linear issues in the sidebar or in a task tab.")
                }
                .plumeID(
                    "labs-issues-toggle",
                    value: String(settings.labsIssuesEnabled),
                    setValue: { settings.labsIssuesEnabled = ($0 == "true" || $0 == "1") }
                )
            }
            Section {
                Toggle(isOn: $settings.labsWebTabsEnabled) {
                    Text("Web tabs")
                    Text("Open Claude artifacts and other web pages in a tab beside the chat. Google sign-in doesn't work there.")
                }
                .plumeID(
                    AccessibilityID.labsWebTabsToggle,
                    value: String(settings.labsWebTabsEnabled),
                    setValue: { settings.labsWebTabsEnabled = ($0 == "true" || $0 == "1") }
                )
                if settings.labsWebTabsEnabled { WebSignInRow() }
            }
        }
        .formStyle(.grouped)
    }
}
