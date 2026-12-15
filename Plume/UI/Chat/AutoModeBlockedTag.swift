import SwiftUI

/// Marks a tool call auto mode's classifier refused, beside its summary. The
/// row's result already says so in the CLI's words; this says it at a glance.
struct AutoModeBlockedTag: View, ThemedView {
    @Environment(\.theme) var theme

    let toolUseID: String

    var body: some View {
        Label("Blocked by auto mode", systemImage: "hand.raised")
            .labelStyle(.titleAndIcon)
            .lineLimit(1)
            .fixedSize()
            .font(typography.caption.font)
            .foregroundStyle(colors.danger)
            .help("Auto mode's safety check refused this action. Expand the row for its reason.")
            .plumeID(AccessibilityID.toolCallAutoModeBlocked, label: toolUseID)
    }
}
