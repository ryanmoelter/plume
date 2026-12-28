import SwiftUI

/// Request IDs are unique only within the session that must answer them.
struct PendingPermissionDock: View, ThemedView {
    @Environment(\.theme) var theme
    let tabID: UUID
    var onOpenPlan: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.s) {
            if let session = AgentSessionManager.shared.existingSession(for: tabID) {
                ForEach(session.pendingPermissions) { permission in
                    row(for: permission, in: session)
                }
                asyncQuestionRows(in: session)
            }
            ForEach(PlumeSubagentStore.shared.children(of: tabID), id: \.id) { child in
                if let session = AgentSessionManager.shared.existingSession(for: child.id) {
                    ForEach(session.pendingPermissions) { permission in
                        VStack(alignment: .leading, spacing: DecisionCard.rowSpacing) {
                            Label("\(child.displayTitle) · \(child.provider.displayName)", systemImage: StatusSymbol.subagents.name)
                                .font(typography.caption.semibold)
                                .chatTextColumn()
                                .plumeID("subagent-permission", label: child.displayTitle, value: permission.id)
                            row(for: permission, in: session)
                        }
                    }
                    asyncQuestionRows(in: session, childLabel: "\(child.displayTitle) · \(child.provider.displayName)")
                }
            }
        }
    }

    @ViewBuilder
    private func asyncQuestionRows(in session: any AgentSession, childLabel: String? = nil) -> some View {
        if let codex = session as? CodexSession {
            ForEach(codex.asyncQuestions) { request in
                VStack(alignment: .leading, spacing: DecisionCard.rowSpacing) {
                    if let childLabel {
                        Label(childLabel, systemImage: StatusSymbol.subagents.name)
                            .font(typography.caption.semibold)
                            .chatTextColumn()
                    }
                    InteractiveToolRow(
                        payload: .questions(request.questions),
                        isPending: true,
                        answer: { answer in
                            if case .questions(let answers) = answer {
                                codex.answerAsyncQuestion(request, answers: answers)
                            }
                        },
                        dismiss: { codex.dismissAsyncQuestion(request) },
                        keyedByID: true,
                        canSubmit: codex.canAnswerAsyncQuestion(request)
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func row(for permission: PendingPermission, in session: any AgentSession) -> some View {
        if let request = permission.codexElicitation, let codex = session as? CodexSession {
            CodexElicitationRow(request: request, permissionID: permission.id, isChild: session.tabID != tabID || permission.agentID != nil) {
                codex.answerElicitation(permission, action: $0, content: $1)
            }
        } else if let interactive = permission.interactive {
            InteractiveToolRow(
                payload: interactive,
                isPending: true,
                answer: { answer in
                    switch answer {
                    case .questions(let answers):
                        session.answer(permission, answers: answers)
                    case .approvePlan:
                        session.approvePlan(permission)
                    case .rejectPlan(let reason):
                        session.resolve(permission, with: .deny(message: denialMessage(reason)))
                    }
                },
                openPlan: session.tabID == tabID ? onOpenPlan : nil
            )
        } else {
            PermissionRequestRow(
                permission: permission,
                allow: { session.resolve(permission, with: .allow(updatedInput: permission.input)) },
                deny: { session.resolve(permission, with: .deny(message: denialMessage($0))) },
                choose: { session.resolve(permission, with: $0) },
                accept: { session.resolve(permission, accepting: $0) }
            )
        }
    }

    /// The model reads this as the tool result, so an empty field still needs
    /// to say something. Built through `PlanResolution` so its fixed prefix
    /// is how a settled transcript row later tells a rejection's result text
    /// apart from an approval's — the user's own reason is free text and
    /// can't be told apart from an approval message any other way.
    private func denialMessage(_ reason: String) -> String {
        PlanResolution.denialMessage(reason: reason)
    }
}
