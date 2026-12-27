import SwiftUI

struct SidebarIssuesRow: View {
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            SidebarIconTitle(
                icon: Image(systemName: "checklist").imageScale(.large),
                iconMinWidth: SidebarMetrics.taskIconMinWidth,
                spacing: 5
            ) {
                Text("Issues")
            }
            Spacer(minLength: Spacing.xxs)
        }
        .padding(.vertical, SidebarMetrics.pinnedRowContentPadding)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Issues")
        .plumeID(AccessibilityID.sidebarIssuesRow, value: isSelected ? "selected" : nil, invoke: onSelect)
    }
}
