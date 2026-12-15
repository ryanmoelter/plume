#if DEBUG
import SwiftUI

struct ToolDescriptionDebugSection: View {
    @State private var settings = AppSettings.shared

    var body: some View {
        Section {
            Picker("Description layout", selection: $settings.toolDescriptionLayout) {
                Text("Replace the command").tag(ToolDescriptionLayout.replace)
                Text("Two lines").tag(ToolDescriptionLayout.twoLines)
            }
            .plumeID(
                AccessibilityID.settingsDebugToolDescriptionLayout,
                value: settings.toolDescriptionLayout.rawValue
            )
        } header: {
            Text("Tool rows")
        } footer: {
            Text("Rows already in the chat list keep their height until the task is reopened.")
                .foregroundStyle(.secondary)
        }
    }
}
#endif
