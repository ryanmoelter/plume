import SwiftUI

/// The bullets Labs' turn summary puts under a collapsed turn's toggle row,
/// as a piece of its own so the list measures it.
enum ChatTurnSummaryPiece {
    static func id(_ turnKey: String) -> String { "\(turnKey)/summary" }

    /// The piece after a collapsed toggle that carries bullets, else nil.
    static func piece(after toggle: ChatTurnCollapse.Toggle, dimensions: Dimensions) -> ChatPiece? {
        guard !toggle.isExpanded, let bullets = toggle.summary?.bullets, !bullets.isEmpty else { return nil }
        let id = id(toggle.turnKey)
        var piece = ChatPiece(
            id: id,
            messageID: id,
            role: .assistant,
            content: .turnSummary(bullets),
            wash: .none,
            topInset: dimensions.toolCallSpacing
        )
        piece.turnKey = toggle.turnKey
        return piece
    }
}

struct ChatTurnSummaryRow: View, ThemedView {
    @Environment(\.theme) var theme

    let bullets: [String]
    let key: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(bullets, id: \.self) { bullet in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("•")
                    Text(bullet)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .transition(.opacity)
            }
        }
        .font(typography.caption.font)
        .emphasis(.secondary)
        .animation(.easeInOut(duration: 0.3), value: bullets)
        .frame(maxWidth: .infinity, alignment: .leading)
        .plumeID(AccessibilityID.chatTurnSummary, label: key, value: bullets.joined(separator: "\n"))
        .listItemPadding(vertical: false)
    }
}
