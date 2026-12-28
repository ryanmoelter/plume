import SwiftUI

/// The sidebar row under Home that opens the Reviews surface. Shown only
/// while the Review lab is on.
struct SidebarReviewsRow: View {
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        HStack(spacing: Spacing.xs) {
            SidebarIconTitle(
                icon: Image(systemName: PullRequestChipContent.awaitingReviewSymbol).imageScale(.large),
                iconMinWidth: SidebarMetrics.taskIconMinWidth,
                spacing: Spacing.xxs
            ) {
                Text("Reviews")
            }
            Spacer(minLength: Spacing.xxs)
        }
        .padding(.vertical, SidebarMetrics.pinnedRowContentPadding)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Reviews")
        .plumeID(AccessibilityID.sidebarReviewsRow, value: isSelected ? "selected" : nil, invoke: onSelect)
    }
}
