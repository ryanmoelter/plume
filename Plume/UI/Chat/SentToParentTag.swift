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
        Text("\(Image(systemName: "arrow.turn.left.up")) Also sent to parent")
            .font(typography.caption.font)
            .emphasis(.subtle)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .help("This reply also reached the session that started this one")
            .plumeID(AccessibilityID.messageSentToParentTag, label: messageID)
    }
}
