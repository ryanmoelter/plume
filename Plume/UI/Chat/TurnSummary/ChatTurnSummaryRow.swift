import SwiftUI

/// The bullets the turn summary puts under a collapsed turn's or group's
/// row, as a piece of its own so the list measures it.
enum ChatTurnSummaryPiece {
    /// `key` is the turn's key or the group's id.
    static func id(_ key: String) -> String { "\(key)\(idSuffix)" }
    private static let idSuffix = "/summary"

    /// The key a bullets piece's id names, or `pieceID` itself.
    static func key(of pieceID: String) -> String {
        pieceID.hasSuffix(idSuffix) ? String(pieceID.dropLast(idSuffix.count)) : pieceID
    }

    /// The piece after a collapsed row that carries bullets, else nil.
    static func piece(
        after label: some ChatTurnCollapse.RowLabel,
        key: String,
        turnKey: String,
        messageID: String? = nil,
        dimensions: Dimensions
    ) -> ChatPiece? {
        guard !label.isExpanded, let bullets = label.summary?.bullets, !bullets.isEmpty else { return nil }
        let id = id(key)
        var piece = ChatPiece(
            id: id,
            messageID: messageID ?? id,
            role: .assistant,
            content: .turnSummary(bullets),
            wash: .none,
            topInset: dimensions.toolCallSpacing
        )
        piece.turnKey = turnKey
        return piece
    }
}

struct ChatTurnSummaryRow: View, ThemedView {
    @Environment(\.theme) var theme

    let bullets: [String]
    let key: String

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxxs) {
            ForEach(bullets, id: \.self) { bullet in
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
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
