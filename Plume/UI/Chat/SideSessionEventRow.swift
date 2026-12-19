import SwiftUI

/// One line for a `.other` note, such as Plume's wake footer or Desktop's
/// prose: its first line, which selects the session it names. The rest stays
/// out of the chat, since it is written for the model.
struct SideSessionEventRow: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.chatSubagentOpener) private var subagentOpener

    let event: SideSessionEvent

    var body: some View {
        Button(action: select) {
            Label {
                Text(event.sentence)
                    .lineLimit(1)
                    .truncationMode(.tail)
            } icon: {
                Image(systemName: InjectedContent.sideSessionEvent(event).markerSymbol)
                    .imageScale(.small)
            }
            .font(typography.caption.font)
            .emphasis(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(event.sessionID == nil ? "" : "Show this session")
        .plumeID(
            AccessibilityID.sideSessionEventRow,
            label: event.displayName ?? event.sentence,
            value: event.sentence,
            invoke: select
        )
        .disabled(event.sessionID == nil)
        .listItemPadding(vertical: false)
    }

    private func select() {
        guard let sessionID = event.sessionID else { return }
        if let subagentOpener, let subagent = subagentOpener.plumeSubagent(sessionID: sessionID) {
            subagentOpener.open(subagent)
        } else {
            ChildSessionCoordinator.shared.select(sessionID: sessionID)
        }
    }
}
