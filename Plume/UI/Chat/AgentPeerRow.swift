import SwiftUI

/// The other agent in a message between agents: a status row that opens it,
/// joined by a connector to the bubble holding the message, above or below it
/// (`AgentPeerLink.sitsAbove`).
///
/// The row lines up with the bubble rather than the prose column, so the
/// connector leaves the bubble's edge and meets the badge at any window
/// width.
struct AgentPeerRow: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.chatSubagentOpener) private var subagentOpener
    @Environment(\.chatSessionDirectory) private var sessionDirectory

    let link: AgentPeerLink

    var body: some View {
        let resolved = resolve()
        StatusRow(title: resolved.title, caption: resolved.caption, columns: StatusRowColumns(), onOpen: resolved.open) {
            resolved.badge
        }
        .help(resolved.title)
        .plumeID(
            link.direction == .to ? AccessibilityID.agentMessageRecipientRow : AccessibilityID.agentMessageSenderRow,
            label: resolved.title,
            value: resolved.status?.rawValue ?? link.relation(),
            invoke: resolved.open
        )
        .padding(.leading, Connector.width - StatusRowColumns.washInset)
        .background(alignment: .topLeading) {
            if link.joinsMessage {
                Connector(sitsAbove: link.sitsAbove, pointsAtRow: link.direction == .to, bendY: StatusRowColumns.verticalPadding + typography.body.lineHeight / 2)
                    .stroke(Emphasis.secondary.textHierarchy, style: StrokeStyle(lineWidth: 1, lineCap: .round, lineJoin: .round))
            }
        }
        .frame(maxWidth: dimensions.contentWidth, alignment: .leading)
    }

    private struct Resolved {
        var title: String
        var caption: Text
        var status: TaskStatus?
        var badge: AnyView
        var open: (() -> Void)?
    }

    private func resolve() -> Resolved {
        switch link.peer {
        case .subagent(let reference?):
            if let subagentOpener, let subagent = subagentOpener.subagent(named: reference) {
                return Resolved(
                    title: subagent.descriptor?.description ?? subagent.id,
                    caption: caption(lead: subagentLead(subagent), relation: link.relation()),
                    status: subagent.status,
                    badge: AnyView(StatusBadge(status: subagent.status)),
                    open: { subagentOpener.open(subagent) }
                )
            }
        case .session(let reference, _), .unrelatedSession(let reference):
            if let subagentOpener, let reference, let subagent = subagentOpener.plumeSubagent(sessionID: reference) {
                return Resolved(
                    title: subagent.descriptor?.description ?? subagent.title,
                    caption: caption(lead: subagentLead(subagent), relation: link.direction == .to ? "To subagent" : "From subagent"),
                    status: subagent.status,
                    badge: AnyView(StatusBadge(status: subagent.status)),
                    open: { subagentOpener.open(subagent) }
                )
            }
            if let sessionDirectory, let reference, let session = sessionDirectory.session(reference) {
                let facts = session.facts
                return Resolved(
                    title: facts.title,
                    caption: caption(
                        lead: link.event.map { Text($0) } ?? Text(facts.status.label),
                        relation: link.relation(isParent: session.isParent, isRelated: session.isRelated)
                    ),
                    status: facts.status,
                    badge: AnyView(StatusBadge(
                        status: facts.status,
                        isUnread: facts.isUnread,
                        showsElapsed: false,
                        showsRestingGlyph: true
                    )),
                    open: { sessionDirectory.select(facts.id) }
                )
            }
        case .subagent(nil), .unknown:
            break
        }
        return Resolved(
            title: link.fallbackTitle,
            caption: caption(lead: link.event.map { Text($0) }, relation: link.relation()),
            badge: AnyView(
                Image(systemName: "bubble.left.and.bubble.right")
                    .imageScale(.small)
                    .emphasis(.secondary)
            )
        )
    }

    /// What a sent message's row leads with: how long the subagent has run,
    /// in tabular digits so it doesn't jitter as it ticks.
    private func subagentLead(_ subagent: SubagentTranscript) -> Text? {
        if let event = link.event { return Text(event) }
        return SubagentCaption(subagent: subagent).elapsedText.map { Text($0).monospacedDigit() }
    }

    private func caption(lead: Text?, relation: String) -> Text {
        guard let lead else { return Text(relation) }
        return lead + Text(" · \(relation)")
    }

    /// A line from the bubble's edge to the row's badge, bending at the
    /// title, with its head where the message goes: at the row for one sent,
    /// at the bubble for one received.
    private nonisolated struct Connector: Shape {
        /// Room left of the badge: the line and the arrowhead.
        static let width: CGFloat = 34
        /// Past the bubble's rounded corner, on its flat edge.
        private static let lineX: CGFloat = 11
        private static let tipX: CGFloat = 27
        private static let bend: CGFloat = 5
        /// About the head of `arrow.turn.down.right` at body size.
        private static let head: CGFloat = 4.5
        /// Clear space between the connector and the bubble.
        private static let bubbleGap: CGFloat = 3

        let sitsAbove: Bool
        let pointsAtRow: Bool
        let bendY: CGFloat

        func path(in rect: CGRect) -> Path {
            let x = rect.minX + Self.lineX
            let tip = rect.minX + Self.tipX
            let y = rect.minY + bendY
            // Toward the bubble: down from a row above it, up from one below.
            let toward: CGFloat = sitsAbove ? 1 : -1
            let bubbleEnd = (sitsAbove ? rect.maxY : rect.minY) - toward * Self.bubbleGap
            var path = Path()
            path.move(to: CGPoint(x: x, y: bubbleEnd))
            path.addLine(to: CGPoint(x: x, y: y + toward * Self.bend))
            path.addQuadCurve(to: CGPoint(x: x + Self.bend, y: y), control: CGPoint(x: x, y: y))
            path.addLine(to: CGPoint(x: tip, y: y))
            if pointsAtRow {
                path.move(to: CGPoint(x: tip - Self.head, y: y - Self.head))
                path.addLine(to: CGPoint(x: tip, y: y))
                path.addLine(to: CGPoint(x: tip - Self.head, y: y + Self.head))
            } else {
                let back = bubbleEnd - toward * Self.head
                path.move(to: CGPoint(x: x - Self.head, y: back))
                path.addLine(to: CGPoint(x: x, y: bubbleEnd))
                path.addLine(to: CGPoint(x: x + Self.head, y: back))
            }
            return path
        }
    }
}
