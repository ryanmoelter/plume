import SwiftUI

/// A `start_session` call that offered a session: its title and brief, with
/// "New session" and "Do it here" while the call waits on the user, then what
/// became of it.
struct ChildSessionOfferCard: View, ThemedView {
    @Environment(\.theme) var theme

    let call: ToolCall
    let state: ChildSessionOfferCardState
    let text: (title: String, prompt: String)
    let failure: String?
    let isSubagent: Bool
    /// What the session could do now, while the card can start it.
    let terms: ChildSessionPermissions.Terms?

    /// The card for `call`, or nil when the call failed for another reason
    /// and should render as a plain tool row. `chatTabID` is the tab whose
    /// chat shows the row: a copy of the row in another tab's transcript,
    /// as a fork's, reads only from the call's result.
    @MainActor
    static func card(
        for call: ToolCall, chatTabID: UUID, terms: (StartSessionRequest) -> ChildSessionPermissions.Terms?
    ) -> ChildSessionOfferCard? {
        guard let arguments = ChildSessionFormats.offerArguments(of: call) else { return nil }
        let live = ChildSessionOfferBoard.shared.offer(call.id).flatMap { $0.parentTabID == chatTabID ? $0 : nil }
        let session = AgentSessionManager.shared.existingSession(for: chatTabID)
        guard let state = ChildSessionOfferCardState.reading(
            live: live?.state, result: call.result, didFail: call.didFail,
            turnIsRunning: session.map { $0.isWorking && !$0.hasExited } ?? false
        ) else { return nil }
        let text = live.map { (title: $0.request.title, prompt: $0.request.prompt) } ?? arguments
        return ChildSessionOfferCard(
            call: call, state: state, text: text, failure: live?.failure,
            isSubagent: live.map { $0.request.presentation == .subagent } ?? call.proposesSubagent,
            terms: live.flatMap { $0.state.isLive ? terms($0.request) : nil }
        )
    }

    @State private var isBriefExpanded = false
    @State private var isBriefTruncated = false

    var body: some View {
        VStack(alignment: .leading, spacing: DecisionCard.rowSpacing) {
            DecisionCardHeader(
                title: isSubagent ? "Proposed subagent" : "Proposed session",
                symbol: isSubagent ? StatusSymbol.subagents.name : "arrow.turn.down.right",
                subject: state.isLive ? .inquiry : nil
            )
            Text(text.title)
                .font(typography.body.semibold)
                .lineLimit(1)
                .truncationMode(.tail)
                .chatTextColumn()
            DecisionCardBrief(text: text.prompt, isExpanded: isBriefExpanded, isTruncated: $isBriefTruncated)
                .chatTextColumn()
            if let reason = terms?.reason { DecisionCardCaution(text: reason) }
            footer
            if !state.isLive {
                briefToggle.chatTextColumn()
            }
            if let failure, state == .pending {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .font(typography.caption.font)
                    .foregroundStyle(colors.warning)
                    .lineLimit(2)
                    .chatTextColumn()
            }
        }
        .decisionCard(subject: state.isLive ? .inquiry : nil, colors: colors)
        .plumeID(AccessibilityID.offerCard, label: call.id)
        .listItemPadding(vertical: false)
    }

    @ViewBuilder
    private var footer: some View {
        switch state {
        case .pending, .starting:
            let isStarting = state == .starting
            HStack(spacing: DecisionCard.nestedPadding) {
                briefToggle
                if isStarting {
                    Text("Starting…").emphasis(.secondary)
                }
                Spacer()
                Button("Do it here", action: doItHere)
                    .plumeID(AccessibilityID.offerDoItHereButton, label: call.id, invoke: doItHere)
                    .disabled(isStarting)
                Button(isSubagent ? "Start subagent" : "New session", action: newSession)
                    .buttonStyle(.borderedProminent)
                    .accessibilityHint(terms?.reason ?? "")
                    .plumeID(AccessibilityID.offerNewSessionButton, label: call.id, invoke: newSession)
                    .disabled(isStarting)
            }
            .font(typography.caption.font)
            .plumeID(AccessibilityID.offerState, label: call.id, value: state.word)
            .chatTextColumn()
        case .started(let sessionID, let name):
            StartedSessionRow(
                sessionID: sessionID, name: name, isSubagent: isSubagent,
                control: AccessibilityID.offerState, label: call.id, value: "\(state.word): \(name)"
            )
        case .declined:
            settled("Doing it here")
        case .withdrawn:
            settled("Interrupted")
        case .unanswered:
            settled("Never answered")
        case .waiting:
            settled("Waiting…")
        }
    }

    @ViewBuilder
    private var briefToggle: some View {
        if isBriefTruncated {
            DecisionCardBriefToggle(isExpanded: $isBriefExpanded, plumeID: AccessibilityID.offerBriefToggle, label: call.id)
        }
    }

    private func settled(_ text: String) -> some View {
        Text(text)
            .font(typography.caption.font)
            .emphasis(.subtle)
            .plumeID(AccessibilityID.offerState, label: call.id, value: state.word)
            .chatTextColumn()
    }

    private func newSession() { ChildSessionOfferBoard.shared.answer(call.id, .newSession, showing: terms) }
    private func doItHere() { ChildSessionOfferBoard.shared.answer(call.id, .doItHere) }
}
