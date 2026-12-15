import SwiftUI

/// Experimental features, each off until the user opts in.
struct LabsSettingsPane: View {
    @State private var settings = AppSettings.shared

    /// Read in `body`, so the line follows Apple Intelligence turning on or
    /// off while the pane is open.
    private var turnSummaryAvailability: TurnSummaryAvailability { ChatTurnSummaries.defaultModel.availability }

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
                Picker(selection: $settings.labsTurnSummaryMode) {
                    ForEach(TurnSummaryMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                } label: {
                    Text("Turn summaries")
                    Text("Apple Intelligence describes each collapsed turn's work on this Mac: one line in place of \"Worked\", or a few bullets under it.")
                }
                .plumeID(
                    AccessibilityID.labsTurnSummaryPicker,
                    value: settings.labsTurnSummaryMode.rawValue,
                    setValue: { raw in TurnSummaryMode(rawValue: raw).map { settings.labsTurnSummaryMode = $0 } }
                )
                let explanation = turnSummaryAvailability.explanation
                Text(explanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .plumeID("labs-turn-summary-availability", value: explanation)
            }
        }
        .formStyle(.grouped)
    }
}
