import SwiftUI

/// The look a turn's toggle row and a live turn's group rows share: a
/// caption, then a chevron that turns as the row opens.
struct ChatTurnRowButton<Caption: View>: View, ThemedView {
    @Environment(\.theme) var theme

    let isExpanded: Bool
    let help: String
    let onToggle: (() -> Void)?
    @ViewBuilder let caption: () -> Caption

    var body: some View {
        Button {
            onToggle?()
        } label: {
            HStack(spacing: 4) {
                caption()
                Image(systemName: "chevron.right")
                    .imageScale(.small)
                    .font(typography.caption.font)
                    .emphasis(.secondary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .animation(.easeOut(duration: 0.2), value: isExpanded)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
