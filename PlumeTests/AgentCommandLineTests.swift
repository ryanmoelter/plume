import Foundation
import Testing
@testable import Plume

/// `plume agent`: its arguments, its wire form and what it prints.
struct AgentCommandLineTests {
    private func parse(_ arguments: String...) throws -> CLIInvocation {
        try CLICommandLine.parse(["agent"] + arguments, executableName: "plume")
    }

    @Test func listTakesJSON() throws {
        #expect(try parse("list") == .agentList(json: false))
        #expect(try parse("list", "--json") == .agentList(json: true))
        #expect(throws: CLIUsageError.self) { try parse("list", "extra") }
    }

    @Test func messageTakesANameATextAndQuietAnywhere() throws {
        #expect(try parse("message", "Fix login", "Done") == .agentMessage(to: "Fix login", text: "Done", quiet: false))
        #expect(try parse("message", "--quiet", "Ben", "Done") == .agentMessage(to: "Ben", text: "Done", quiet: true))
        #expect(try parse("message", "Ben", "Done", "--quiet") == .agentMessage(to: "Ben", text: "Done", quiet: true))
    }

    @Test func messageTextMayStartWithADash() throws {
        #expect(try parse("message", "Ben", "- one\n- two") == .agentMessage(to: "Ben", text: "- one\n- two", quiet: false))
        #expect(try parse("message", "Ben", "--", "--quiet") == .agentMessage(to: "Ben", text: "--quiet", quiet: false))
    }

    @Test func badArgumentsAreUsageErrors() {
        #expect(throws: CLIUsageError.self) { try parse() }
        #expect(throws: CLIUsageError.self) { try parse("send", "Ben", "Hi") }
        #expect(throws: CLIUsageError.self) { try parse("message", "Ben") }
        #expect(throws: CLIUsageError.self) { try parse("message", "Ben", " ") }
        #expect(throws: CLIUsageError.self) { try parse("message", "Ben", "two", "words") }
        #expect(throws: CLIUsageError.self) { try parse("message", "Ben", "Hi", "--quite") }
        #expect(throws: CLIUsageError(message: nil, usage: CLICommandLine.agentUsage)) { try parse("message", "--help") }
    }

    @Test(arguments: [
        (CLIRequest.listAgents(.init(tabID: UUID())), "agent.list"),
        (.listAgents(.init()), "agent.list"),
        (.messageAgent(.init(tabID: UUID(), to: "Ben", text: "Line one\nLine two", quiet: true)), "agent.message"),
        (.messageAgent(.init(tabID: UUID(), to: "Ben", text: "Hi", quiet: false, secret: "c2VjcmV0")), "agent.message"),
    ])
    func requestsRoundTrip(_ request: CLIRequest, name: String) throws {
        let line = try CLILineCodec.encode(request)
        #expect(try CLILineCodec.decode(CLIRequest.self, from: line.dropLast()) == request)
        let json = try JSONSerialization.jsonObject(with: line) as? [String: Any]
        #expect(json?["command"] as? String == name)
    }

    private func listing(_ name: String, isCaller: Bool = false, reason: String? = nil) -> AgentListing {
        AgentListing(
            id: UUID(), name: name, provider: "codex", task: "Login", taskID: UUID(), status: "working",
            statusLabel: "Working", isCaller: isCaller, canReceive: reason == nil, reason: reason
        )
    }

    @Test func responsesRoundTrip() throws {
        var response = CLIResponse.success
        response.agents = [listing("Ben"), listing("TUI", reason: "it runs in a terminal")]
        response.agentReceipt = AgentMessageReceipt(id: UUID(), name: "Ben", delivery: .queued)
        let line = try CLILineCodec.encode(response)
        #expect(try CLILineCodec.decode(CLIResponse.self, from: line.dropLast()) == response)
    }

    @Test func theListIsOneLinePerAgent() {
        let agents = [
            listing("Ana\nLee", isCaller: true, reason: AgentListing.isCallerReason),
            listing("TUI", reason: "it runs in a terminal"),
            listing("Me", isCaller: true, reason: "it runs in a terminal")
        ]
        let lines = AgentListText.text(agents).components(separatedBy: "\n")
        #expect(lines == [
            "* \(agents[0].id.uuidString)  Ana Lee · codex · Working · task: Login · this agent",
            "  \(agents[1].id.uuidString)  TUI · codex · Working · task: Login · can't receive: it runs in a terminal",
            "* \(agents[2].id.uuidString)  Me · codex · Working · task: Login · this agent · can't receive: it runs in a terminal"
        ])
    }

    @Test func aReceiptSaysHowItWasDelivered() {
        func text(_ delivery: AgentDeliveryState) -> String {
            AgentMessageReceipt(id: UUID(), name: "Ben", delivery: delivery).text
        }
        #expect(text(.sent).hasPrefix("Sent to \"Ben\""))
        #expect(text(.queued).contains("when its current turn ends"))
        #expect(text(.held).contains("with its next turn"))
    }

    @Test func aHeldReceiptSaysWhyOnlyWhenPlumeKnows() {
        let id = UUID()
        func text(_ reason: AgentHoldReason?) -> String {
            AgentMessageReceipt(id: id, name: "Ben", delivery: .held, holdReason: reason).text
        }
        let start = "Held for \"Ben\" (\(id.uuidString))"
        let lost = " If Plume quits first, the message is lost."
        let end = "; it reads the message with its next turn, and this message doesn't start one.\(lost)"
        let afterPlan = "; it reads the message with the user's feedback on the plan, or after the turn their answer starts.\(lost)"
        #expect(text(.stoppedByUser) == "\(start), because the user stopped it\(end)")
        #expect(text(.planAwaitsAnswer) == "\(start), because its plan waits for the user's answer\(afterPlan)")
        #expect(text(.quiet) == "\(start), because you sent it with --quiet\(end)")
        #expect(text(nil) == start + end)
    }

    @Test func aReceiptThatNeedsTheUserSaysSoAndStillNamesItsRecipient() throws {
        let receipt = AgentMessageReceipt(id: UUID(), name: "Ben", delivery: .held, needsUser: true)
        #expect(receipt.text.contains("because it may act without asking the user"))
        #expect(receipt.text.hasSuffix("If Plume quits first, the message is lost."))
        #expect(AgentMessageReceipt.recipient(in: receipt.text)?.id == receipt.id)
    }

    /// What a `plume` from before `needsUser` decodes.
    @Test func anOlderToolStillReadsTheReceipt() throws {
        struct OldReceipt: Decodable {
            var delivery: AgentDeliveryState
            var holdReason: AgentHoldReason?
        }
        let data = try JSONEncoder().encode(AgentMessageReceipt(id: UUID(), name: "Ben", delivery: .held, needsUser: true))
        let old = try JSONDecoder().decode(OldReceipt.self, from: data)
        #expect(old.delivery == .held && old.holdReason == nil)
    }
}
