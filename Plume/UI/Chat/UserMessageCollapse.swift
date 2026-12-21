import SwiftUI

/// How much of the user's own long message shows while it is folded.
///
/// Like `AgentMessageCollapse`, a folded message keeps the pieces it has
/// unfolded, just fewer of them, so toggling adds or removes rows below the
/// ones already showing.
enum UserMessageCollapse {
    /// Lines a folded message shows.
    static let lineLimit = 10
    /// A message that would hide fewer lines than this stays whole: the
    /// "Show more" row would take nearly the room it saves.
    static let minimumHiddenLines = 4
    /// The fewest lines a clipped last piece shows. A piece that would show
    /// fewer is dropped instead, and the piece before it takes the fade.
    static let minimumTailLines = 2

    /// Wrapped lines the markdown would take at `width`, from a rough average
    /// glyph width. It only decides where to cut, so being a line or two out
    /// costs nothing.
    static func estimatedLines(_ markdown: String, width: CGFloat) -> Int {
        let perLine = max(20, Int(width / 7))
        return markdown
            .split(separator: "\n", omittingEmptySubsequences: true)
            .reduce(0) { $0 + max(1, ($1.count + perLine - 1) / perLine) }
    }

    static func isCollapsible(lineCounts: [Int]) -> Bool {
        lineCounts.reduce(0, +) >= lineLimit + minimumHiddenLines
    }

    /// Where a folded message ends: how many of its pieces show, and the
    /// line count the last of them is clipped to, nil when it shows whole.
    static func cut(lineCounts: [Int]) -> (count: Int, tailLineLimit: Int?) {
        var used = 0
        for (index, lines) in lineCounts.enumerated() {
            let remaining = lineLimit - used
            if lines < remaining {
                used += lines
                continue
            }
            if lines == remaining { return (index + 1, nil) }
            if index > 0, remaining < minimumTailLines { return (index, nil) }
            return (index + 1, max(remaining, minimumTailLines))
        }
        return (lineCounts.count, nil)
    }
}

/// The row closing a foldable user message, inside its bubble: "Show more"
/// while it is folded, "Hide message" once it is open.
struct UserMessageToggleRow: View, ThemedView {
    @Environment(\.theme) var theme

    let isExpanded: Bool
    /// The message's id, which tells one message's row from another's.
    let key: String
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
            isExpanded ? AccessibilityID.userMessageHide : AccessibilityID.userMessageShowMore,
            label: key,
            invoke: toggle
        )
        .disabled(toggle == nil)
        .listItemPadding(vertical: false)
    }
}
