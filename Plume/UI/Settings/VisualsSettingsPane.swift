import SwiftUI

struct VisualsSettingsPane: View {
    @State private var settings = AppSettings.shared

    /// Read in `body`, so the line follows Apple Intelligence turning on or
    /// off while the pane is open.
    private var turnSummaryAvailability: TurnSummaryAvailability { ChatTurnSummaries.defaultModel.availability }

    var body: some View {
        Form {
            ThemeSettingsSection()

            Section {
                SidebarTaskPreview()
                Toggle("Show task color bar", isOn: $settings.sidebarShowsTaskColorBar)
                    .plumeID(
                        AccessibilityID.settingsSidebarShowsTaskColorBarToggle,
                        value: settings.sidebarShowsTaskColorBar ? "on" : "off",
                        invoke: { settings.sidebarShowsTaskColorBar.toggle() }
                    )
                Toggle("Color task names", isOn: $settings.sidebarColorsTaskNames)
                .plumeID(
                    AccessibilityID.settingsSidebarColorsTaskNamesToggle,
                    value: settings.sidebarColorsTaskNames ? "on" : "off",
                    invoke: { settings.sidebarColorsTaskNames.toggle() }
                )
                Toggle("Color task icons", isOn: $settings.sidebarColorsTaskIcons)
                    .plumeID(
                        AccessibilityID.settingsSidebarColorsTaskIconsToggle,
                        value: settings.sidebarColorsTaskIcons ? "on" : "off",
                        invoke: { settings.sidebarColorsTaskIcons.toggle() }
                    )
                Toggle("Suggest filled icons", isOn: $settings.sidebarSuggestsFilledIcons)
                    .plumeID(
                        AccessibilityID.settingsSidebarSuggestsFilledIconsToggle,
                        value: settings.sidebarSuggestsFilledIcons ? "on" : "off",
                        invoke: { settings.sidebarSuggestsFilledIcons.toggle() }
                    )
                Toggle("Use two-tone icons", isOn: $settings.sidebarTwoToneIcons)
                    .plumeID(
                        AccessibilityID.settingsSidebarTwoToneIconsToggle,
                        value: settings.sidebarTwoToneIcons ? "on" : "off",
                        invoke: { settings.sidebarTwoToneIcons.toggle() }
                    )
                Toggle("Bold task names", isOn: $settings.sidebarBoldTaskNames)
                    .plumeID(
                        AccessibilityID.settingsSidebarBoldTaskNamesToggle,
                        value: settings.sidebarBoldTaskNames ? "on" : "off",
                        invoke: { settings.sidebarBoldTaskNames.toggle() }
                    )
                Toggle("Bold agents that need attention", isOn: $settings.sidebarBoldsAgentsNeedingAttention)
                    .plumeID(
                        AccessibilityID.settingsSidebarBoldAgentAttentionToggle,
                        value: settings.sidebarBoldsAgentsNeedingAttention ? "on" : "off",
                        invoke: { settings.sidebarBoldsAgentsNeedingAttention.toggle() }
                    )
            } header: {
                Text("Sidebar")
            }

            Section {
                LabeledContent {
                    HStack {
                        Slider(
                            value: $settings.chatFontSize,
                            in: AppSettings.chatFontSizeRange,
                            step: 1
                        )
                        Text("\(Int(settings.chatFontSize)) pt")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                } label: {
                    Text("Text size")
                }

                LabeledContent {
                    HStack {
                        Slider(
                            value: $settings.codeFontSizeMultiplier,
                            in: AppSettings.codeFontSizeMultiplierRange,
                            step: 0.05
                        )
                        Text("\(Int(settings.codeFontSizeMultiplier * 100))%")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                } label: {
                    Text("Code size")
                    Text("Relative to text size")
                        .foregroundStyle(.secondary)
                }

                Toggle(isOn: $settings.collapsesFinishedTurns) {
                    Text("Collapse each turn's work")
                    Text("Folds a turn's tool calls and thinking behind one row, while it works and after it finishes")
                        .foregroundStyle(.secondary)
                }
                .plumeID(
                    AccessibilityID.settingsCollapseFinishedTurnsToggle,
                    value: settings.collapsesFinishedTurns ? "on" : "off",
                    invoke: { settings.collapsesFinishedTurns.toggle() }
                )

                Picker(selection: $settings.turnSummaryMode) {
                    ForEach(TurnSummaryMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                } label: {
                    Text("Turn summaries")
                    Text("Apple Intelligence describes each collapsed turn's work on this Mac: one line in place of \"Worked\", or a few bullets under it.")
                }
                .plumeID(
                    AccessibilityID.turnSummaryPicker,
                    value: settings.turnSummaryMode.rawValue,
                    setValue: { raw in TurnSummaryMode(rawValue: raw).map { settings.turnSummaryMode = $0 } }
                )
                .disabled(!settings.collapsesFinishedTurns)
                let explanation = turnSummaryAvailability.explanation
                Text(explanation)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .plumeID("turn-summary-availability", value: explanation)
            } header: {
                Text("Chat")
            }

            Section {
                Toggle("Animate chat message motion", isOn: $settings.animateChatMotion)
                Toggle("Fade streamed text in as it arrives", isOn: $settings.animateCharacterReveal)
            } header: {
                Text("Animation")
            }
        }
        .formStyle(.grouped)
    }
}
