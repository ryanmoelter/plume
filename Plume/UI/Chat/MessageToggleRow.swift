import SwiftUI

/// The row closing a foldable message: "Show more" while it is folded, "Hide
/// message" once it is open.
struct MessageToggleRow: View, ThemedView {
    @Environment(\.theme) var theme

    let isExpanded: Bool
    /// The message's key, which tells one message's row from another's.
    let key: String
    let showMoreID: String
    let hideID: String
    let toggle: (() -> Void)?

    var body: some View {
        Button {
            toggle?()
        } label: {
            Label(isExpanded ? "Hide message" : "Show more", systemImage: isExpanded ? "chevron.up" : "chevron.down")
                .font(typography.caption.font)
                .emphasis(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .plumeID(
            isExpanded ? hideID : showMoreID,
            label: key,
            invoke: toggle
        )
        .disabled(toggle == nil)
        .listItemPadding(vertical: false)
    }
}
