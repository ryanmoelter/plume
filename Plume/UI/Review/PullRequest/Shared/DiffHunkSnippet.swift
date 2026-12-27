import SwiftUI

/// A few lines of code, one per row, washed by kind: the end of a thread's
/// hunk, or the lines a stale draft was written on.
struct DiffHunkSnippet: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.colorScheme) private var colorScheme

    nonisolated struct Line: Hashable, Sendable {
        var number: Int?
        let text: String
        var kind: DiffHunkTail.Kind = .context
        /// The lines a comment is on.
        var isMarked = false
    }

    let lines: [Line]

    var body: some View {
        let widestNumber = String(repeating: "0", count: String(lines.compactMap(\.number).max() ?? 0).count)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(spacing: Spacing.xs) {
                    if let number = line.number {
                        ZStack(alignment: .trailing) {
                            Text(verbatim: widestNumber).hidden()
                            Text(verbatim: "\(number)")
                        }
                        .fixedSize()
                        .emphasis(.subtle)
                    }
                    Text(marker(line.kind))
                        .frame(width: 10, alignment: .center)
                        .emphasis(.subtle)
                    Text(line.text.isEmpty ? " " : line.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .font(typography.caption.mono)
                .padding(.horizontal, Spacing.xs)
                .padding(.vertical, 1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(line.isMarked ? colors.attention.opacity(0.16) : wash(line.kind))
            }
        }
    }

    private func marker(_ kind: DiffHunkTail.Kind) -> String {
        switch kind {
        case .added: "+"
        case .removed: "−"
        case .context: ""
        }
    }

    private func wash(_ kind: DiffHunkTail.Kind) -> Color {
        switch kind {
        case .added: ChatRole.success(for: colorScheme).opacity(0.14)
        case .removed: ChatRole.danger(for: colorScheme).opacity(0.14)
        case .context: .clear
        }
    }
}
