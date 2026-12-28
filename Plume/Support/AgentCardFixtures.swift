#if DEBUG
import Foundation
import os // Logger string interpolation
import SwiftData

/// A task whose chat shows the cards that need a live agent: a
/// `FakeClaudeCLI` behind its session, an answered `/btw`, and a transcript
/// with a finished subagent and a plan to open.
enum AgentCardFixtures {
    static let taskTitle = "Fake agent cards"
    private static let sessionID = "fake-agent-cards"

    /// Replaces the task an earlier call seeded.
    @discardableResult
    static func seed(in context: ModelContext) -> WorkTask? {
        let groups = (try? context.fetch(FetchDescriptor<TaskGroup>(sortBy: [SortDescriptor(\.orderIndex)]))) ?? []
        let group = groups.first { $0.name == SidebarFixtures.groupName }
            ?? TaskStore.createGroup(in: context, name: SidebarFixtures.groupName, existing: groups)
        for task in group.tasks where task.title == taskTitle {
            TaskStore.delete(task, in: context)
        }
        let task = TaskStore.createTask(in: context, title: taskTitle, group: group, siblings: group.tasks)
        guard let tab = task.orderedTabs.first(where: { $0.kind == .agent }) else { return nil }
        tab.provider = .claudeCode
        tab.transport = .headless
        do {
            let path = try writeTranscript(in: AppPaths.applicationSupport.appending(path: "fixtures/agent-cards"))
            tab.sessionJSONLPath = path
            tab.agentSessionID = sessionID
            TranscriptStore.shared.watch(tabID: tab.id, transcriptPath: path)
        } catch {
            Log.app.error("Couldn't write a fixture transcript: \(error.localizedDescription, privacy: .public)")
        }
        guard let session = AgentSessionManager.shared.session(for: tab.id, taskID: task.id, provider: .claudeCode) as? HeadlessSession
        else { return task }
        FakeClaudeCLI.attach(to: session)
        session.askSideQuestion("What does --name default to?")
        return task
    }

    /// Writes the chat, its plan and its subagent's transcript, and returns
    /// the chat's path.
    static func writeTranscript(in folder: URL) throws -> String {
        let agentID = "fakereview"
        let file = folder.appending(path: "chat.jsonl")
        let plan = folder.appending(path: "add-a-farewell.md")
        let subagents = URL(filePath: SessionJSONLReader.subagentsDirectory(forTranscriptPath: file.path))
        try FileManager.default.createDirectory(at: subagents, withIntermediateDirectories: true)

        try FakeClaudeCLI.plan.write(to: plan, atomically: true, encoding: .utf8)

        var spawnResult = row(3, "user", [[
            "type": "tool_result", "tool_use_id": "toolu_fake", "content": [["type": "text", "text": "The flag reads well."]],
        ]])
        spawnResult["toolUseResult"] = ["agentId": agentID, "status": "completed"]
        try write([
            row(1, "user", "Add a greeting option to the command line tool."),
            row(2, "assistant", [
                ["type": "text", "text": "I'll have the change reviewed first."],
                ["type": "tool_use", "id": "toolu_fake", "name": "Agent",
                 "input": ["description": "Review the flag", "subagent_type": "reviewer", "prompt": "Review the new flag."]],
            ]),
            spawnResult,
            row(4, "assistant", [["type": "text", "text": "The review found nothing to fix. Next I'll run the tests."]]),
            ["type": "attachment", "uuid": "chat-5", "parentUuid": "chat-4", "isSidechain": false, "sessionId": sessionID,
             "timestamp": "2026-12-01T10:00:05.000Z", "attachment": ["type": "plan_mode", "planFilePath": plan.path]],
        ], to: file)

        try write([
            row(1, "user", "Review the new flag.", agentID: agentID),
            row(2, "assistant", [
                ["type": "text", "text": "I'll read the entry point."],
                ["type": "tool_use", "id": "toolu_read", "name": "Read", "input": ["file_path": "/tmp/greeter/main.swift"]],
            ], agentID: agentID),
            row(3, "user", [["type": "tool_result", "tool_use_id": "toolu_read", "content": "print(\"Hello, world\")"]], agentID: agentID),
            row(4, "assistant", [["type": "text", "text": "The flag reads well. `--name` keeps **world** as its default."]], agentID: agentID),
        ], to: subagents.appending(path: "agent-\(agentID).jsonl"))
        try JSONSerialization.data(withJSONObject: [
            "agentType": "reviewer", "description": "Review the flag", "toolUseId": "toolu_fake",
        ]).write(to: subagents.appending(path: "agent-\(agentID).meta.json"))
        return file.path
    }

    private static func row(_ number: Int, _ role: String, _ content: Any, agentID: String? = nil) -> [String: Any] {
        let prefix = agentID ?? "chat"
        var row: [String: Any] = [
            "type": role, "uuid": "\(prefix)-\(number)", "parentUuid": number == 1 ? NSNull() : "\(prefix)-\(number - 1)",
            "isSidechain": agentID != nil, "sessionId": sessionID, "timestamp": "2026-12-01T10:00:0\(number).000Z",
            "message": ["role": role, "content": content],
        ]
        row["agentId"] = agentID
        return row
    }

    private static func write(_ rows: [[String: Any]], to file: URL) throws {
        let lines = try rows.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
    }
}
#endif
