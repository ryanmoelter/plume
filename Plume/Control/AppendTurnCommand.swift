#if DEBUG
import AppKit
import Foundation
import SwiftData

extension InProcessControlBackend {
    func appendTurn(_ params: AppendTurnParams) async throws -> SwitchLatencyReport {
        guard let window = CLICommandHandler.shared.frontmostWindow else { throw ControlError.noWindow }
        guard let taskID = window.selectedTaskID(),
              let task = try window.context.fetch(.init(predicate: #Predicate<WorkTask> { $0.id == taskID })).first
        else { throw ControlError.notFound("a selected task") }
        guard let tab = task.orderedTabs.first(where: { $0.id == task.selectedTabID }) ?? task.orderedTabs.first,
              let path = TranscriptStore.shared.watchedPath(forTab: tab.id)
        else { throw ControlError.badParams("the selected task's tab watches no transcript") }
        if let refusal = AppendTurnTarget.refusal(
            path: path,
            seedPaths: AppendTurnTarget.seedPaths(in: ProcessInfo.processInfo.environment),
            hasLiveProcess: Self.hasLiveProcess(tabID: tab.id)
        ) {
            throw ControlError.unsupported(refusal)
        }

        let activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .latencyCritical], reason: "Measuring transcript appends"
        )
        defer { ProcessInfo.processInfo.endActivity(activity) }
        var parent = SyntheticTurn.lastMessageUUID(inFileAt: path)
        var samples: [SwitchLatencyMeasurement] = []
        for round in 0..<params.repeatCount {
            let turn = SyntheticTurn(parentUUID: parent, index: round, withReply: params.reply)
            parent = turn.lastUUID
            let sample = try await withCheckedThrowingContinuation { continuation in
                SwitchLatencyProbe.begin(
                    "append \(round + 1)",
                    tabID: tab.id,
                    timeout: params.timeout,
                    awaitingMessageID: turn.promptUUID
                ) { continuation.resume(returning: $0) }
                do {
                    try turn.append(toFileAt: path)
                } catch {
                    SwitchLatencyProbe.cancel()
                    continuation.resume(throwing: error)
                }
            }
            samples.append(sample)
            try await Task.sleep(for: .seconds(params.settle))
        }
        return SwitchLatencyReport(samples: samples)
    }

    private static func hasLiveProcess(tabID: UUID) -> Bool {
        SurfaceManager.shared.existingSession(for: tabID).map { !$0.hasExited } ?? false
            || AgentSessionManager.shared.existingSession(for: tabID).map { !$0.hasExited } ?? false
    }
}

/// Whether `appendTurn` may write to a tab's transcript. It never writes inside
/// Claude Code's projects directory, since a later `--resume` would feed the
/// synthetic rows to the model, and a process this instance cannot see (the
/// installed app, a terminal `claude --resume`) may be writing there. Outside
/// it, a seeded fixture is always writable and anything else only while no
/// process of this instance backs the tab.
nonisolated enum AppendTurnTarget {
    /// Nil when the append may go ahead, else why it may not.
    static func refusal(
        path: String,
        seedPaths: [String],
        hasLiveProcess: Bool,
        projectsDirectory: URL = SessionJSONLReader.projectsDirectory
    ) -> String? {
        let target = canonical(path)
        let projects = canonical(projectsDirectory.path)
        if isInside(target, directory: projects) {
            return "appendTurn never writes inside Claude Code's projects directory (\(projects)); seed the task with a scratch copy through PLUME_SEED_TRANSCRIPT_PATH"
        }
        if Set(seedPaths.map(canonical)).contains(target) || !hasLiveProcess { return nil }
        return "appendTurn writes only to a PLUME_SEED_TRANSCRIPT_PATH fixture or a transcript no agent process is writing, and an agent process backs this tab"
    }

    /// The paths `SmokeHarness` seeds.
    static func seedPaths(in environment: [String: String]) -> [String] {
        let paths = (environment["PLUME_SEED_TRANSCRIPT_PATH"] ?? "").split(separator: ",").map(String.init)
            + [environment["PLUME_SEED_CHILD_TRANSCRIPT_PATH"]].compactMap(\.self)
        return paths.map { NSString(string: $0).expandingTildeInPath }
    }

    /// Case-insensitive, as the volume is.
    private static func isInside(_ path: String, directory: String) -> Bool {
        let path = path.lowercased(), directory = directory.lowercased()
        return path == directory || path.hasPrefix(directory + "/")
    }

    /// `realpath` of the longest prefix that exists, then the rest resolved
    /// lexically. `resolvingSymlinksInPath` leaves a path whose file is
    /// missing untouched, and strips `/private` only from one that exists.
    private static func canonical(_ path: String) -> String {
        var head = path
        var tail: [String] = []
        while head != "/", !head.isEmpty {
            if let resolved = realpath(head, nil) {
                head = String(cString: resolved)
                free(resolved)
                break
            }
            tail.insert((head as NSString).lastPathComponent, at: 0)
            head = (head as NSString).deletingLastPathComponent
        }
        for component in tail where component != "." {
            head = component == ".." ? (head as NSString).deletingLastPathComponent : (head as NSString).appendingPathComponent(component)
        }
        return head
    }
}

/// A prompt, and optionally its reply, shaped like the rows Claude Code
/// writes, chained onto the transcript's last message.
nonisolated struct SyntheticTurn {
    let promptUUID: String
    let replyUUID: String?
    let lines: [String]

    var lastUUID: String { replyUUID ?? promptUUID }

    init(parentUUID: String?, index: Int, withReply: Bool, now: Date = Date()) {
        self.init(
            parentUUID: parentUUID, prompt: "Synthetic prompt \(index + 1)",
            reply: withReply ? "Synthetic reply \(index + 1), with **some** `markdown`." : nil, now: now
        )
    }

    init(
        parentUUID: String?, prompt: String, promptUUID: String = UUID().uuidString, reply: String? = nil, now: Date = Date()
    ) {
        self.promptUUID = promptUUID
        replyUUID = reply != nil ? UUID().uuidString : nil
        let timestamp = ISO8601DateFormatter.withFractionalSeconds.string(from: now)
        var rows: [[String: Any]] = [[
            "parentUuid": parentUUID ?? NSNull(),
            "isSidechain": false,
            "type": "user",
            "message": ["role": "user", "content": [["type": "text", "text": prompt]]],
            "uuid": promptUUID,
            "timestamp": timestamp,
        ]]
        if let replyUUID, let reply {
            rows.append([
                "parentUuid": promptUUID,
                "isSidechain": false,
                "type": "assistant",
                "message": [
                    "id": "msg_synthetic_\(replyUUID)",
                    "type": "message",
                    "role": "assistant",
                    "model": "synthetic",
                    "content": [["type": "text", "text": reply]],
                    "stop_reason": "end_turn",
                ],
                "uuid": replyUUID,
                "timestamp": timestamp,
            ])
        }
        lines = rows.compactMap { row in
            (try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]))
                .flatMap { String(data: $0, encoding: .utf8) }
        }
    }

    /// Refuses a file that ends mid-line: its last row may still be being
    /// written, and finishing it is not this turn's to do.
    func append(toFileAt path: String) throws {
        let handle: FileHandle
        do {
            handle = try FileHandle(forUpdating: URL(fileURLWithPath: path))
        } catch {
            throw ControlError.io("can't open the transcript for writing: \(error.localizedDescription)")
        }
        defer { try? handle.close() }
        do {
            let end = try handle.seekToEnd()
            if end > 0 {
                try handle.seek(toOffset: end - 1)
                guard try handle.read(upToCount: 1) == Data("\n".utf8) else {
                    throw ControlError.unsupported("the transcript ends mid-line, so appendTurn won't write to it")
                }
                try handle.seekToEnd()
            }
            try handle.write(contentsOf: Data((lines.joined(separator: "\n") + "\n").utf8))
        } catch let error as ControlError {
            throw error
        } catch {
            throw ControlError.io("can't write the transcript: \(error.localizedDescription)")
        }
    }

    /// The uuid of the file's last user or assistant row, from its tail.
    static func lastMessageUUID(inFileAt path: String, tailBytes: UInt64 = 4 << 20) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let end = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: end > tailBytes ? end - tailBytes : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let type = row["type"] as? String, type == "user" || type == "assistant",
                  let uuid = row["uuid"] as? String
            else { continue }
            return uuid
        }
        return nil
    }
}

private extension ISO8601DateFormatter {
    nonisolated static var withFractionalSeconds: ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }
}
#endif
