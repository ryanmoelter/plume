import Foundation
import Testing
@testable import Plume

@MainActor
struct PlumeSubagentPresentationTests {
    @Test(arguments: [PlumeMCPTool.startSession.qualifiedName, PlumeMCPTool.startSession.codexName])
    func manualApprovalNamesTheSubagentProvider(_ tool: String) {
        var input: [String: JSONValue] = [
            "title": .string("Review"), "prompt": .string("Review the change"),
            "initiation": .string("user_asked"), "presentation": .string("subagent")
        ]
        func title() -> String {
            PendingPermission(
                id: "request", toolName: tool, displayName: "Start child session",
                input: input, description: nil, decisionReason: nil, toolUseID: nil, agentID: nil, interactive: nil
            ).approvalTitle
        }
        #expect(title() == "Start Claude Code subagent")
        input["provider"] = .string("codex")
        #expect(title() == "Start Codex subagent")
        input["proposal_id"] = .string("task_0123abcd")
        #expect(title() == "Start child session")
        input["proposal_id"] = nil
        input["presentation"] = .string("tab")
        #expect(title() == "Start child session")
    }

    @Test(arguments: AgentProviderKind.allCases)
    func providerAndActivityFollowTheChild(_ provider: AgentProviderKind) {
        let child = TaskTab(kind: .agent, orderIndex: 0)
        child.title = "Review"
        child.provider = provider
        let read = ToolCall(id: "read", name: "Read", summary: ToolCallSummary(name: "Read"), input: .json("{}"))
        let message = ChatMessage(id: "message", role: .assistant, blocks: [.toolCall(read)], timestamp: .now)
        let transcript = Transcript(messages: [message])
        let agent = PlumeSubagentPresentation.presentation(child: child, transcript: transcript, status: .working, model: nil)

        #expect(agent.id == child.id.uuidString)
        #expect(agent.provider == provider)
        #expect(agent.descriptor?.description == "Review")
        #expect(SubagentCaption(subagent: agent).agentType == provider.displayName)
        #expect(agent.transcript.messages == [message])
        #expect(agent.liveWork.calls.map(\.id) == ["read"])
    }

    @Test func completedTurnsFoldAndPendingDecisionsStayVisible() {
        let child = TaskTab(kind: .agent, orderIndex: 0)
        for status in [TaskStatus.awaitingReply, .permissionNeeded, .planApproval, .questionAsked, .error, .interrupted] {
            let agent = PlumeSubagentPresentation.presentation(child: child, transcript: Transcript(), status: status, model: nil)
            #expect(agent.status == (status == .awaitingReply ? .done : status))
        }
    }

    @Test func historicalCardsRememberThePresentation() {
        let name = PlumeMCPTool.startSession.qualifiedName
        func card(_ input: String) -> ChildSessionOfferCard? {
            let call = ToolCall(id: "call", name: name, summary: ToolCallSummary(name: name), input: .json(input))
            return ChildSessionOfferCard.card(for: call, chatTabID: UUID(), terms: { _ in nil })
        }
        #expect(card(#"{"initiation":"offer","presentation":"subagent"}"#)?.isSubagent == true)
        #expect(card(#"{"initiation":"offer"}"#)?.isSubagent == false)
    }
}
