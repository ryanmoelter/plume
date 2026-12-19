import Testing
import Foundation
@testable import Plume

/// A subagent whose spawning call the CLI marked `interrupted` on resume reads
/// `.stopped`, and a mid-step transcript derives `.interrupted`, unless a later
/// resume or an agent-keyed completion says otherwise.
struct SubagentInterruptedResultTests {
    private func interruptedLine(kind: String = "interrupted", toolUseID: String = "toolu_1") -> String {
        #"{"type":"user","uuid":"p1","toolDenialKind":"\#(kind)","toolUseResult":"[Tool call interrupted]","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(toolUseID)","content":"[Tool call interrupted]","is_error":true}]}}"#
    }

    private func results(_ lines: [String]) -> SubagentSpawnResults {
        SubagentSpawnResults(parentData: Data(lines.joined(separator: "\n").utf8))
    }

    @Test func anInterruptedResultStopsTheSubagentItNames() {
        let results = results([interruptedLine()])

        #expect(results.signal(forAgentID: "a1", toolUseID: "toolu_1") == .stopped)
        #expect(results.signal(forAgentID: "a1", toolUseID: "toolu_other") == nil)
        #expect(results.signal(forAgentID: "a1", toolUseID: nil) == nil)
    }

    @Test func aMidStepTranscriptDerivesInterrupted() {
        let signal = results([interruptedLine()]).signal(forAgentID: "a1", toolUseID: "toolu_1")
        let line = #"{"type":"assistant","uuid":"s1","isSidechain":true,"message":{"role":"assistant","content":[{"type":"tool_use","id":"t1","name":"Read","input":{}}]}}"#
        let transcript = TranscriptParser.parse(Data(line.utf8), includeSidechain: true)

        #expect(SubagentStatusDeriver.derive(transcript: transcript, parentSignal: nil) == .working)
        #expect(SubagentStatusDeriver.derive(transcript: transcript, parentSignal: signal) == .interrupted)
    }

    @Test func aResumeAfterTheInterruptionLaunchesAgain() {
        let resume = #"{"type":"user","uuid":"p2","toolUseResult":{"resumedAgentId":"a1"}}"#
        let results = results([interruptedLine(), resume])

        #expect(results.signal(forAgentID: "a1", toolUseID: "toolu_1") == .launched)
    }

    @Test func aCompletionAfterTheInterruptionWins() {
        let completed = #"{"type":"user","uuid":"p2","toolUseResult":{"agentId":"a1","status":"completed"}}"#
        let results = results([interruptedLine(), completed])

        #expect(results.signal(forAgentID: "a1", toolUseID: "toolu_1") == .completed)
    }

    @Test func anotherDenialKindIsNotAnInterruption() {
        #expect(results([interruptedLine(kind: "rejected")]).signal(forAgentID: "a1", toolUseID: "toolu_1") == nil)
    }

    @Test func theDenialKindDecodesBesideABareStringResult() throws {
        let entry = try JSONDecoder().decode(TranscriptEntry.self, from: Data(interruptedLine().utf8))

        #expect(entry.toolDenialKind == "interrupted")
        #expect(entry.toolUseResult == nil)
    }
}
