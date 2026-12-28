import Foundation
import Testing
@testable import Plume

@MainActor
struct FakeClaudeCLITests {
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    @Test func eachAnswerBringsTheNextRequestAndTheLastStartsOver() async throws {
        let session = HeadlessSession(tabID: UUID(), taskID: UUID())
        FakeClaudeCLI.attach(to: session, delay: .zero)

        for tool in ["Bash", "AskUserQuestion", "ExitPlanMode", "Bash"] {
            try await waitUntil { !session.pendingPermissions.isEmpty }
            let permission = try #require(session.pendingPermissions.first)
            #expect(session.pendingPermissions.count == 1)
            #expect(permission.toolName == tool)
            #expect((permission.interactive == nil) == (tool == "Bash"))
            session.resolve(permission, with: .deny(message: "No"))
        }
    }

    @Test func aMessageLeavesTheCardUpAndAnInterruptClearsIt() async throws {
        let session = HeadlessSession(tabID: UUID(), taskID: UUID())
        FakeClaudeCLI.attach(to: session, delay: .zero)
        try await waitUntil { !session.pendingPermissions.isEmpty }

        session.submit(text: "Go on")
        try await Task.sleep(for: .milliseconds(50))
        #expect(session.isWorking)
        #expect(session.pendingPermissions.count == 1)

        session.sendNow(appending: [.text("And then stop")])
        #expect(session.deliveringMessages.count == 1)
        try await waitUntil { session.deliveringMessages.isEmpty }
        #expect(session.pendingPermissions.count == 1)

        session.interrupt()
        try await waitUntil { !session.isWorking }
        #expect(session.pendingPermissions.isEmpty)
    }

    @Test func aSideQuestionIsAnswered() async throws {
        let session = HeadlessSession(tabID: UUID(), taskID: UUID())
        FakeClaudeCLI.attach(to: session, delay: .zero)

        session.askSideQuestion("What does --name default to?")

        #expect(session.sideQuestions.first?.state == .running)
        try await waitUntil {
            if case .answered = session.sideQuestions[0].state { true } else { false }
        }
    }

    @Test func theTranscriptHasASubagentAndAPlanToOpen() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }

        let path = try AgentCardFixtures.writeTranscript(in: folder)

        let subagent = try #require(SessionJSONLReader.subagentTranscriptPaths(forTranscriptPath: path).first)
        #expect(SubagentMetadataReader.read(forSubagentPath: subagent)?.toolUseID == "toolu_fake")
        let plan = try #require(TranscriptParser.parse(Data(contentsOf: URL(filePath: path))).planFilePath)
        #expect(try String(contentsOfFile: plan, encoding: .utf8) == FakeClaudeCLI.plan)
    }
}
