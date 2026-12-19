import Foundation

enum PlumeSubagentPresentation {
    static func transcripts(for parentID: UUID) -> [SubagentTranscript] {
        PlumeSubagentStore.shared.children(of: parentID).map { child in
            let transcript = switch child.provider {
            case .claudeCode: TranscriptStore.shared.transcript(forTab: child.id)
            case .codex: CodexItemStore.shared.transcript(forTab: child.id)
            case .antigravity: AntigravityItemStore.shared.transcript(forTab: child.id)
            }
            return presentation(
                child: child,
                transcript: transcript ?? Transcript(),
                status: TaskRowView.status(of: child),
                model: AgentSessionManager.shared.existingSession(for: child.id)?.model
            )
        }
    }

    static func presentation(
        child: TaskTab, transcript: Transcript, status: TaskStatus, model: AgentModel?
    ) -> SubagentTranscript {
        SubagentTranscript(
            id: child.id.uuidString,
            transcript: transcript,
            modifiedAt: transcript.lastActivityAt,
            descriptor: SubagentDescriptor(
                description: child.displayTitle,
                agentType: child.provider.displayName,
                model: model?.id ?? child.modelRaw
            ),
            status: status == .awaitingReply ? .done : status,
            provider: child.provider
        )
    }
}

extension ChatSubagentOpener {
    func plumeSubagent(sessionID: String) -> SubagentTranscript? {
        guard let id = UUID(uuidString: sessionID),
              PlumeSubagentStore.shared.child(id: id) != nil else { return nil }
        return subagents().first { $0.id == id.uuidString }
    }
}
