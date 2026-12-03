import SwiftUI

extension EnvironmentValues {
    /// The ids of the chat's messages whose reply reached the parent session
    /// (`RepliesSentToParent`). Empty outside a child session's chat.
    @Entry var chatRepliesSentToParent: Set<String> = []
}

/// Marks a child session's reply that its parent also received.
struct SentToParentTag: View, ThemedView {
    @Environment(\.theme) var theme

    let messageID: String

    var body: some View {
        // A footer that wrapped would change the piece's height
        // (`docs/chat-list.md`), so a narrow column drops the words instead.
        ViewThatFits(in: .horizontal) {
            label(Text("\(icon) Also sent to parent"))
            label(Text(icon)).accessibilityLabel("Also sent to parent")
        }
        .help("This reply also reached the session that started this one")
        .plumeID(AccessibilityID.messageSentToParentTag, label: messageID)
    }

    private var icon: Image { Image(systemName: "arrow.turn.left.up") }

    private func label(_ text: Text) -> some View {
        text
            .font(typography.caption.font)
            .emphasis(.subtle)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
    }
}
