import SwiftUI

/// One line for a note no session sent, such as Plume's wake footer or Desktop's
/// prose: its first line, which selects the session it names. The rest stays
/// out of the chat, since it is written for the model. A note that names no
/// session, such as a quota alert, is plain text: a disabled button would dim it.
struct SideSessionEventRow: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.chatSubagentOpener) private var subagentOpener

    let event: SideSessionEvent

    var body: some View {
        Group {
            if event.sessionID == nil {
                line.plumeID(
                    AccessibilityID.sideSessionEventRow,
                    label: event.displayName ?? event.sentence,
                    value: event.sentence
                )
            } else {
                Button(action: select) { line }
                    .buttonStyle(.plain)
                    .help("Show this session")
                    .plumeID(
                        AccessibilityID.sideSessionEventRow,
                        label: event.displayName ?? event.sentence,
                        value: event.sentence,
                        invoke: select
                    )
            }
        }
        .listItemPadding(vertical: false)
    }

    private var line: some View {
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

    private func select() {
        guard let sessionID = event.sessionID else { return }
        if let subagentOpener, let subagent = subagentOpener.plumeSubagent(sessionID: sessionID) {
            subagentOpener.open(subagent)
        } else {
            ChildSessionCoordinator.shared.select(sessionID: sessionID)
        }
    }
}
