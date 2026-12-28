import SwiftUI

/// The continue Plume sends after a usage limit or an early stop, as a short
/// "Continue" bubble in the user's place that says Plume sent it. A paragraph of prompt in the user's
/// voice would read as something they wrote; it is a click away.
///
/// The splitter treats it as an injected line, so it draws its own bubble
/// with the user bubble's fill, padding and edge.
struct LimitContinueRow: View, ThemedView {
    @Environment(\.theme) var theme

    let text: String
    let key: String

    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Button(action: toggle) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.xs) {
                    Text("Continue")
                        .font(typography.body.font)
                    Text("Sent by Plume")
                        .font(typography.caption.font)
                        .emphasis(.secondary)
                    Image(systemName: "chevron.right")
                        .imageScale(.small)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .emphasis(.secondary)
                }
                .padding(Spacing.s)
                .background(colors.surfaceTint, in: .rect(cornerRadius: CornerRadius.large))
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(isExpanded ? "Hide the prompt Plume sent" : "Show the prompt Plume sent")
            .plumeID(
                AccessibilityID.limitContinueBubble,
                label: key,
                value: isExpanded ? "expanded" : "collapsed",
                invoke: toggle
            )
            if isExpanded {
                InjectedContentBody(kind: .limitContinue, text: text)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .listItemPadding(vertical: false)
    }

    private func toggle() {
        withAnimation(.easeOut(duration: 0.2)) { isExpanded.toggle() }
    }
}
