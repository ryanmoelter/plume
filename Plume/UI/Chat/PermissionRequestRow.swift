import SwiftUI

extension PendingPermission {
    var approvalTitle: String {
        guard PlumeMCPTool.startSession.matches(toolName),
              StartSessionCall.proposalID(input) == nil,
              case .success(let request) = StartSessionRequest.parse(input),
              request.initiation == .userAsked, request.presentation == .subagent
        else { return displayName }
        return "Start \(request.provider.displayName) subagent"
    }
}

/// One ordinary tool call waiting on approval — Bash, Write, Edit and the
/// rest, whose request carries no structured interactive payload.
///
/// The agent stalls until this is answered, so the row states what will run
/// and offers Allow, or Deny with a reason the model receives as the tool
/// result. When the CLI suggests a rule, mode or folder grant, each one is
/// a further button that allows the call and applies it. Drawn as a
/// `DecisionCard` like the question card beside it — the accent hue is the
/// only thing that says which of the two this is.
struct PermissionRequestRow: View, ThemedView {
    @Environment(\.theme) var theme

    let permission: PendingPermission
    let allow: () -> Void
    let deny: (String) -> Void
    let choose: (PermissionDecisionOption) -> Void
    var accept: (PermissionSuggestion) -> Void = { _ in }

    @State private var denialReason = ""

    var body: some View {
        VStack(alignment: .leading, spacing: DecisionCard.sectionSpacing) {
            header
            if let description = permission.description, !description.isEmpty {
                Text(description)
                    .font(typography.caption.font)
                    .textSelection(.enabled)
                    .chatTextColumn()
            }
            if let reason = permission.decisionReason, !reason.isEmpty {
                Label(reason, systemImage: "exclamationmark.triangle")
                    .font(typography.caption.font)
                    .foregroundStyle(colors.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .chatTextColumn()
            }
            inputFields
            if permission.decisions.isEmpty {
                denialReasonField
                suggestionButtons
                HStack(spacing: DecisionCard.nestedPadding) {
                    Spacer()
                    Button("Deny") { deny(denialReason) }
                        .plumeID(AccessibilityID.permissionDenyButton, label: permission.id, invoke: { deny(denialReason) })
                    Button("Allow", action: allow)
                        .buttonStyle(.borderedProminent)
                        .paneKeyboardShortcut(.defaultAction)
                        .plumeID(AccessibilityID.permissionAllowButton, label: permission.id, invoke: allow)
                }
                .font(typography.caption.font)
                .chatTextColumn()
            } else {
                let defaultOptionID = permission.decisions.first(where: \.allowsAction)?.id
                HStack(spacing: DecisionCard.nestedPadding) {
                    Spacer()
                    ForEach(permission.decisions) { option in
                        Button(option.label) { choose(option) }
                            .paneKeyboardShortcut(option.id == defaultOptionID ? .defaultAction : nil)
                            .plumeID(
                                AccessibilityID.permissionDecisionButton,
                                label: option.id,
                                value: option.label,
                                invoke: { choose(option) }
                            )
                    }
                }
                .font(typography.caption.font)
                .chatTextColumn()
                Text("This provider's approval choices do not support a denial reason.")
                    .font(typography.caption.font)
                    .emphasis(.subtle)
                    .chatTextColumn()
            }
        }
        .decisionCard(subject: .consequential, colors: colors)
    }

    private var header: some View {
        DecisionCardHeader(
            title: permission.approvalTitle,
            symbol: StatusSymbol.permission.name,
            subject: .consequential,
            trailing: permission.agentID == nil
                ? nil
                : (text: "subagent", symbol: StatusSymbol.subagents.name)
        )
    }

    @ViewBuilder
    private var suggestionButtons: some View {
        if !permission.suggestions.isEmpty {
            VStack(alignment: .trailing, spacing: DecisionCard.rowSpacing) {
                ForEach(permission.suggestions) { suggestion in
                    Button { accept(suggestion) } label: {
                        Text(suggestion.label(mcpServerName: permission.mcpServerName))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .help(suggestion.detail)
                    .plumeID(
                        AccessibilityID.permissionSuggestionButton,
                        label: suggestion.label(mcpServerName: permission.mcpServerName),
                        invoke: { accept(suggestion) }
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .font(typography.caption.font)
            .chatTextColumn()
        }
    }

    private var denialReasonField: some View {
        TextField("Reason (optional, sent on deny)", text: $denialReason, axis: .vertical)
            .textFieldStyle(.plain)
            .font(typography.body.medium)
            .decisionField(isFilled: !denialReason.isEmpty)
            .chatTextColumn()
            .plumeID(
                AccessibilityID.permissionDenialReasonField,
                value: denialReason,
                setValue: { denialReason = $0 }
            )
    }

    @ViewBuilder
    private var inputFields: some View {
        let fields = PermissionInputDetails.fields(for: permission.input)
        if !fields.isEmpty {
            // Bounded, so a whole file body scrolls in place instead of
            // pushing the buttons off screen.
            ScrollView {
                VStack(alignment: .leading, spacing: DecisionCard.rowSpacing) {
                    ForEach(fields) { field in
                        fieldRow(field)
                    }
                }
                .padding(DecisionCard.nestedPadding)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 220)
            .background(colors.surfaceTint, in: .rect(cornerRadius: DecisionCard.nestedRadius))
        }
    }

    @ViewBuilder
    private func fieldRow(_ field: PermissionInputDetails.Field) -> some View {
        VStack(alignment: .leading, spacing: Spacing.xxxs) {
            Text(field.key)
                .font(typography.caption.font)
                .emphasis(.subtle)
                .chatTextColumn()
            if field.isCode {
                Text(field.value)
                    .font(typography.caption.mono)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .chatTextColumn()
            } else {
                Text(field.value)
                    .font(typography.caption.font)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .chatTextColumn()
            }
        }
    }
}
