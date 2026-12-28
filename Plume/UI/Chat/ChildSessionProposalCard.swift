import SwiftUI

extension ToolCall {
    var proposesSubagent: Bool {
        guard case .json(let text) = input,
              let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let presentation = object["presentation"] as? String else { return false }
        return presentation.trimmingCharacters(in: .whitespacesAndNewlines) == StartSessionRequest.Presentation.subagent.rawValue
    }
}

struct StartedSessionRow: View, ThemedView {
    @Environment(\.theme) var theme
    @Environment(\.chatSubagentOpener) private var opener

    let sessionID: String
    let name: String
    let isSubagent: Bool
    let control: String
    let label: String
    let value: String

    var body: some View {
        let subagent = isSubagent ? opener?.plumeSubagent(sessionID: sessionID) : nil
        let open: () -> Void = {
            if let subagent { opener?.open(subagent) }
            else if !isSubagent { ChildSessionCoordinator.shared.select(sessionID: sessionID) }
        }
        Button(action: open) {
            Label("Started as \(name)", systemImage: isSubagent ? StatusSymbol.subagents.name : "arrow.turn.down.right")
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(isSubagent ? "Show this subagent" : "Show this session")
        .font(typography.caption.font)
        .emphasis(.secondary)
        .plumeID(control, label: label, value: value, invoke: open)
        .disabled(isSubagent && subagent == nil)
        .chatTextColumn()
    }
}

/// What a chat's proposal cards act on: the stored proposals of the tab that
/// made them. That is the chat's own tab, or for a child, its parent.
///
/// Nil in the environment where no proposal can start, as inside a
/// subagent's own transcript, and the call then renders as a plain tool row.
struct ChatProposalBoard {
    /// The tab whose chat this is, which owns the proposals made in it.
    let tabID: UUID
    /// Reads the tab's persisted proposals, so a card calling this from
    /// `body` redraws when one is started or dismissed. Empty once the tab
    /// has closed.
    let store: () -> ChildSessionProposalStore
    /// What a session started from `request` could do now, read live from the
    /// tab's session. Nil once the tab has closed.
    let terms: (StartSessionRequest) -> ChildSessionPermissions.Terms?
    /// Starts a proposal, with the terms its card showed.
    let start: (String, ChildSessionPermissions.Terms?) -> Void
    let dismiss: (String) -> Void
}

extension EnvironmentValues {
    @Entry var chatProposalBoard: ChatProposalBoard?
}

/// Each tab's decoded proposals, kept until its JSON changes, so a card's
/// `body` doesn't decode them on every render.
@MainActor
final class ChildSessionProposalStoreCache {
    static let shared = ChildSessionProposalStoreCache()

    private var entries: [UUID: (json: String, store: ChildSessionProposalStore)] = [:]

    func store(for tab: TaskTab) -> ChildSessionProposalStore {
        let json = tab.childProposalsJSON
        if let entry = entries[tab.id], entry.json == json { return entry.store }
        let store = ChildSessionProposalStore(json: json)
        entries[tab.id] = (json, store)
        return store
    }

    func forget(_ tabID: UUID) {
        entries.removeValue(forKey: tabID)
    }
}

/// A `start_session` call that proposed a session rather than starting one:
/// its title and brief, with Start and Dismiss while it is pending, then what
/// became of it.
struct ChildSessionProposalCard: View, ThemedView {
    @Environment(\.theme) var theme

    let proposalID: String
    let board: ChatProposalBoard
    let proposedSubagent: Bool
    /// The call's own title and brief, for a proposal the store doesn't hold.
    let fallback: () -> (title: String, prompt: String)

    @State private var isBriefExpanded = false
    @State private var isBriefTruncated = false

    var body: some View {
        let stored = board.store()
        let expiry = stored.proposal(id: proposalID).flatMap { proposal in
            proposal.status == .pending && proposal.expiresAt > .now ? proposal.expiresAt : nil
        }
        TimelineView(.explicit(expiry.map { [$0] } ?? [])) { _ in
            card(stored)
        }
    }

    private func card(_ stored: ChildSessionProposalStore) -> some View {
        let proposal = stored.proposal(id: proposalID)
        let isSubagent = proposal.map { $0.presentation == StartSessionRequest.Presentation.subagent.rawValue } ?? proposedSubagent
        let text = proposal.map { (title: $0.title, prompt: $0.prompt) } ?? fallback()
        let activity = ChildSessionProposalActivity.shared
        let isStarting = activity.isStarting(proposalID, in: board.tabID)
        let state = stored.cardState(id: proposalID, now: .now)
        let terms = state == .pending ? (try? proposal?.request().get()).flatMap(board.terms) : nil
        return VStack(alignment: .leading, spacing: DecisionCard.rowSpacing) {
            DecisionCardHeader(
                title: isSubagent ? "Proposed subagent" : "Proposed session",
                symbol: isSubagent ? StatusSymbol.subagents.name : "arrow.turn.down.right",
                subject: state == .pending ? .inquiry : nil
            )
            Text(text.title)
                .font(typography.body.semibold)
                .lineLimit(1)
                .truncationMode(.tail)
                .chatTextColumn()
            DecisionCardBrief(text: text.prompt, isExpanded: isBriefExpanded, isTruncated: $isBriefTruncated)
                .chatTextColumn()
            if let reason = terms?.reason { DecisionCardCaution(text: reason) }
            footer(state: state, isStarting: isStarting, isSubagent: isSubagent, terms: terms)
            if state != .pending {
                briefToggle.chatTextColumn()
            }
            if let failure = activity.failure(of: proposalID, in: board.tabID, showing: state) {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .font(typography.caption.font)
                    .foregroundStyle(colors.warning)
                    .lineLimit(2)
                    .chatTextColumn()
            }
        }
        .decisionCard(subject: state == .pending ? .inquiry : nil, colors: colors)
        .plumeID(AccessibilityID.proposalCard, label: proposalID)
        .listItemPadding(vertical: false)
    }

    @ViewBuilder
    private func footer(
        state: ChildSessionProposalCardState, isStarting: Bool, isSubagent: Bool, terms: ChildSessionPermissions.Terms?
    ) -> some View {
        switch state {
        case .pending:
            let start = { board.start(proposalID, terms) }
            HStack(spacing: DecisionCard.nestedPadding) {
                briefToggle
                if isStarting {
                    Text("Starting…").emphasis(.secondary)
                }
                Spacer()
                Button("Dismiss", action: dismiss)
                    .plumeID(AccessibilityID.proposalDismissButton, label: proposalID, invoke: dismiss)
                    .disabled(isStarting)
                Button("Start", action: start)
                    .buttonStyle(.borderedProminent)
                    .accessibilityHint(terms?.reason ?? "")
                    .plumeID(AccessibilityID.proposalStartButton, label: proposalID, invoke: start)
                    .disabled(isStarting)
            }
            .font(typography.caption.font)
            .chatTextColumn()
        case .started(let sessionID, let name):
            StartedSessionRow(
                sessionID: sessionID, name: name, isSubagent: isSubagent,
                control: AccessibilityID.proposalStartedRow, label: proposalID, value: name
            )
        case .dismissed:
            settled("Dismissed")
        case .expired:
            settled("Expired")
        case .elsewhere:
            settled("Proposed in another session")
        }
    }

    @ViewBuilder
    private var briefToggle: some View {
        if isBriefTruncated {
            DecisionCardBriefToggle(isExpanded: $isBriefExpanded, plumeID: AccessibilityID.proposalBriefToggle, label: proposalID)
        }
    }

    private func settled(_ text: String) -> some View {
        Text(text)
            .font(typography.caption.font)
            .emphasis(.subtle)
            .plumeID(AccessibilityID.proposalState, label: proposalID, value: text.lowercased())
            .chatTextColumn()
    }

    private func dismiss() { board.dismiss(proposalID) }
}
