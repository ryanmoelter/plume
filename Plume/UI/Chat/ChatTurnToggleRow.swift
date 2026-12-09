import SwiftUI

/// "Worked for 1m 34s", opening a finished turn. A click folds or unfolds the
/// turn's work, which sits in the rows below it rather than inside this one.
struct ChatTurnToggleRow: View, ThemedView {
    @Environment(\.theme) var theme

    let isExpanded: Bool
    let duration: TimeInterval?
    let key: String
    let toggle: (() -> Void)?

    var body: some View {
        Button {
            toggle?()
        } label: {
            HStack(spacing: 4) {
                Text(label)
                Image(systemName: "chevron.right")
                    .imageScale(.small)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .animation(.easeOut(duration: 0.2), value: isExpanded)
            }
            .font(typography.caption.font)
            .emphasis(.secondary)
            .monospacedDigit()
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(isExpanded ? "Hide this turn's work" : "Show this turn's work")
        .plumeID(
            AccessibilityID.chatTurnToggle,
            label: key,
            value: "\(isExpanded ? "expanded" : "collapsed"): \(label)",
            invoke: toggle
        )
        .disabled(toggle == nil)
        .listItemPadding(vertical: false)
    }

    private var label: String { ChatTurnCollapse.label(duration: duration) }
}
