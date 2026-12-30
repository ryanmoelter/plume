#if DEBUG
import SwiftData
import SwiftUI

struct DebugSettingsPane: View {
    @Environment(\.modelContext) private var context
    @Query private var groups: [TaskGroup]
    @State private var settings = AppSettings.shared

    var body: some View {
        Form {
            Section {
                Button("Seed fixtures") {
                    let existingGroups = (try? context.fetch(FetchDescriptor<TaskGroup>(sortBy: [SortDescriptor(\.orderIndex)]))) ?? []
                    SidebarFixtures.seed(in: context, existingGroups: existingGroups)
                }
                .plumeID(AccessibilityID.settingsSeedFixturesButton)
                .help("Seed a \"\(SidebarFixtures.groupName)\" group covering every sidebar state")
                Button("Seed agent cards") {
                    AgentCardFixtures.seed(in: context)
                }
                .plumeID(AccessibilityID.settingsSeedAgentCardsButton)
                .help("Add a \"\(AgentCardFixtures.taskTitle)\" task with permission, question and plan cards, a side question and a subagent")
                Button("Remove fixtures") {
                    SidebarFixtures.remove(in: context, existingGroups: groups)
                }
                .plumeID(AccessibilityID.settingsRemoveFixturesButton)
                .disabled(!SidebarFixtures.hasFixtures(in: groups))
                .help("Delete the \"\(SidebarFixtures.groupName)\" group and every task in it")
            } header: {
                Text("Fixtures")
            }

            Section("Progress") {
                Toggle("Show progress in the info pane", isOn: $settings.showsCodexProgressInInfoPane)
                    .plumeID(
                        AccessibilityID.settingsCodexProgressInInfoPaneToggle,
                        value: settings.showsCodexProgressInInfoPane ? "on" : "off",
                        invoke: { settings.showsCodexProgressInInfoPane.toggle() }
                    )
            }

            AgentInstallationDebugSection()
            RevealTuningDebugSection()
            MinimapDebugSection()
            UpdatesDebugSection()
            SwitchAnimationsDebugSection()
            FoldMotionDebugSection()
            ThemeDebugSection()
            GreetingDebugSection()
        }
        .formStyle(.grouped)
    }
}
#endif
