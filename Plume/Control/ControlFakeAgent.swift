#if DEBUG
import Foundation
import os

/// An agent with no process behind a seeded Claude Code tab. It writes each
/// message it gets to the tab's scratch transcript, so the chat shows it, and
/// ends the turn at once.
@MainActor
enum ControlFakeAgent {
    static func attach(to tab: TaskTab) throws {
        guard let task = tab.task, tab.transport == .headless, tab.provider == .claudeCode else {
            throw ControlError.badParams("a fake agent needs a headless Claude Code tab")
        }
        let existing = AgentSessionManager.shared.existingSession(for: tab.id)
        if (existing as? HeadlessSession)?.debugLineSink != nil { return }
        guard let path = TranscriptStore.shared.watchedPath(forTab: tab.id) else {
            throw ControlError.badParams("tab \(tab.id) watches no transcript; seed it with PLUME_SEED_TRANSCRIPT_PATH")
        }
        if let refusal = AppendTurnTarget.refusal(
            path: path,
            seedPaths: AppendTurnTarget.seedPaths(in: ProcessInfo.processInfo.environment),
            hasLiveProcess: existing.map { !$0.hasExited } ?? false
        ) {
            throw ControlError.unsupported(refusal)
        }
        let session = HeadlessSession(tabID: tab.id, taskID: task.id)
        session.debugLineSink = { [weak session] line in
            guard let prompt = prompt(in: line) else { return }
            let turn = SyntheticTurn(
                parentUUID: SyntheticTurn.lastMessageUUID(inFileAt: path), prompt: prompt.text, promptUUID: prompt.uuid
            )
            do {
                try turn.append(toFileAt: path)
            } catch {
                Log.agent.error("A fake agent could not write its transcript: \(error.localizedDescription, privacy: .public)")
            }
            Task { @MainActor in
                guard let result = StreamJSONDecoder.decode(
                    line: #"{"type":"result","subtype":"success","is_error":false,"result":""}"#
                ) else { return }
                session?.handle(result)
            }
        }
        AgentSessionManager.shared.debugHold(session)
        ChildSessionCoordinator.shared.attach(to: session, task: task, tab: tab)
    }

    /// The user turn a line for the CLI carries, or nil for a control request.
    static func prompt(in line: String) -> (text: String, uuid: String)? {
        guard let object = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
              object["type"]?.stringValue == "user",
              case .array(let blocks)? = object["message"]?["content"]
        else { return nil }
        let text = blocks.compactMap { $0["text"]?.stringValue }.joined(separator: "\n\n")
        return (text, object["uuid"]?.stringValue ?? UUID().uuidString)
    }
}
#endif
