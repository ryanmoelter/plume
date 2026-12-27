import SwiftUI

/// A thinking block, collapsed by default and presented as a tool call is.
///
/// Real transcripts sometimes carry a thinking block with no text (verified
/// against captured sessions) — render nothing for that case rather than an
/// empty expander with nothing to disclose.
struct ThinkingRow: View, ThemedView {
    @Environment(\.theme) var theme

    let text: String
    /// Names the row to the control server.
    let key: String

    @State private var expanded = false

    var body: some View {
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            DisclosureGroup(isExpanded: $expanded) {
                // Bounded and scrolling inside itself, so expanding a long
                // reasoning block cannot hand the lazy stack an item many
                // times its neighbours' height.
                ScrollView {
                    Text(text)
                        .font(typography.body.font)
                        .emphasis(.subtle)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: ChatPieceMetrics.maxDisclosedHeight)
                .padding(.top, Spacing.xxs)
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: ToolCallRow.iconSpacing) {
                    Image(systemName: "brain").frame(width: ToolCallRow.iconWidth)
                    Text(Self.title)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .font(typography.caption.font)
                .emphasis(.secondary)
            }
            .disclosureGroupStyle(FirstLineChevronStyle(
                controlID: AccessibilityID.thinkingRow,
                key: key,
                accessibilityLabel: AttributedString(Self.title),
                accessibilityHint: "Shows or hides the reasoning"
            ))
            .listItemPadding(vertical: false)
        }
    }

    private static let title = "Thinking"
}

#Preview {
    VStack(alignment: .leading) {
        ThinkingRow(text: "Let me consider the tradeoffs here...", key: "1")
        ThinkingRow(text: "", key: "2")
    }
    .padding()
}
