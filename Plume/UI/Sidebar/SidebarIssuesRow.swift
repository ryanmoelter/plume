import SwiftUI

struct SidebarIssuesRow: View {
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        HStack(spacing: Spacing.xs) {
            SidebarIconTitle(
                icon: Image(systemName: "checklist").imageScale(.large),
                iconMinWidth: SidebarMetrics.taskIconMinWidth,
                spacing: Spacing.xxs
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
