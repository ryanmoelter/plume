import Foundation
import FoundationModels
import Testing
@testable import Plume

/// Runs real transcripts' turns through the on-device turn summary, for
/// tuning its prompts. Skipped unless `PLUME_SUMMARY_EVAL` names a config
/// file (`TEST_RUNNER_PLUME_SUMMARY_EVAL` through `xcodebuild`), so CI never
/// runs it. `docs/chat-list.md` describes the config.
@MainActor
struct TurnSummaryEvalTests {
    private struct Config: Decodable {
        struct Turn: Decodable {
            var id: String
            var path: String
            var key: String
        }

        struct Variant: Decodable {
            var name: String
            var oneLine: String?
            var bullets: String?
        }

        var out: String
        /// Transcripts whose turns to list instead of summarizing.
        var list: [String]?
        var turns: [Turn]?
        var variants: [Variant]?
        /// Where each turn's fitted and whole digests go, for another model.
        var digestDirectory: String?
    }

    private nonisolated static var configPath: String? { ProcessInfo.processInfo.environment["PLUME_SUMMARY_EVAL"] }

    @Test(.enabled(if: configPath != nil)) func summarizeRealTurns() async throws {
        let config = try JSONDecoder().decode(Config.self, from: Data(contentsOf: URL(fileURLWithPath: Self.configPath ?? "")))
        var results: [[String: Any]] = []
        for path in config.list ?? [] {
            let messages = try Self.messages(at: path)
            for turn in Self.turns(in: messages) {
                let entries = ChatTurnDigest.entries(opener: turn.opener, work: turn.work)
                results.append([
                    "path": path,
                    "key": turn.opener.id,
                    "calls": entries.count { $0.kind == .tool },
                    "interrupted": turn.isInterrupted,
                    "tokens": ChatTurnDigest.estimatedTokens(ChatTurnDigest.render(entries)),
                    "request": String(entries.first { $0.kind == .request }?.text.prefix(100) ?? "")
                ])
            }
        }
        let model = OnDeviceTurnSummaryModel()
        let budget = max(model.contextSize - ChatTurnSummaryJob.reservedTokens, 400)
        for spec in config.turns ?? [] {
            let messages = try Self.messages(at: spec.path)
            guard let turn = Self.turns(in: messages).first(where: { $0.opener.id == spec.key }) else {
                results.append(["id": spec.id, "error": "turn not found"])
                continue
            }
            let entries = ChatTurnDigest.entries(opener: turn.opener, work: turn.work)
            let whole = ChatTurnDigest.render(entries)
            let fitted = try await ChatTurnDigest.fitted(entries, budget: budget, count: { try await model.tokenCount(for: $0) })
            if let directory = config.digestDirectory {
                try fitted.write(toFile: "\(directory)/\(spec.id).fitted.txt", atomically: true, encoding: .utf8)
                try whole.write(toFile: "\(directory)/\(spec.id).whole.txt", atomically: true, encoding: .utf8)
                let bullets = OnDeviceTurnSummaryModel.bulletsInstructions(limit: OnDeviceTurnSummaryModel.bulletLimit(forDigest: fitted))
                try bullets.write(toFile: "\(directory)/\(spec.id).bullets-instructions.txt", atomically: true, encoding: .utf8)
                try OnDeviceTurnSummaryModel.oneLineInstructions
                    .write(toFile: "\(directory)/oneLine-instructions.txt", atomically: true, encoding: .utf8)
            }
            var result: [String: Any] = [
                "id": spec.id,
                "calls": entries.count { $0.kind == .tool },
                "wholeTokens": try await model.tokenCount(for: whole),
                "truncated": fitted != whole
            ]
            for variant in config.variants ?? [Config.Variant(name: "app")] {
                var outputs: [String: Any] = [:]
                for mode in [TurnSummaryMode.oneLine, .bullets] {
                    let override = (mode == .oneLine ? variant.oneLine : variant.bullets)?
                        .replacing("{limit}", with: String(OnDeviceTurnSummaryModel.bulletLimit(forDigest: fitted)))
                    let started = Date()
                    let reply: String
                    do {
                        reply = try await Self.summarize(fitted, mode: mode, instructions: override, model: model)
                    } catch {
                        outputs[mode.rawValue] = ["error": String(describing: error)]
                        continue
                    }
                    let display = ChatTurnSummaryJob.display(of: reply, mode: mode)
                    outputs[mode.rawValue] = [
                        "raw": reply,
                        "oneLine": display?.oneLine ?? "",
                        "bullets": display?.bullets ?? [],
                        "seconds": Date().timeIntervalSince(started)
                    ]
                }
                result[variant.name] = outputs
            }
            results.append(result)
        }
        let data = try JSONSerialization.data(withJSONObject: results, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: config.out))
    }

    @concurrent
    private static func summarize(
        _ digest: String,
        mode: TurnSummaryMode,
        instructions: String?,
        model: OnDeviceTurnSummaryModel
    ) async throws -> String {
        guard let instructions else { return try await model.summarize(digest: digest, mode: mode, isFinished: true, bulletLimit: OnDeviceTurnSummaryModel.bulletLimit(forDigest: digest)) }
        let session = LanguageModelSession(model: .default, instructions: instructions)
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: mode == .bullets ? 160 : 40)
        return try await session.respond(to: "Log of the turn:\n" + digest, options: options).content
    }

    private struct Turn {
        var opener: ChatMessage
        var work: ArraySlice<ChatMessage>
        var isInterrupted: Bool
    }

    private static func messages(at path: String) throws -> [ChatMessage] {
        TranscriptParser.parse(try Data(contentsOf: URL(fileURLWithPath: path))).messages
    }

    /// Every finished turn, split the way `ChatTurnSummaries` reads one.
    private static func turns(in messages: [ChatMessage]) -> [Turn] {
        let plan = ChatTurnCollapse.plan(for: messages, status: .awaitingReply, policy: ChatTurnCollapse.Policy())
        var result: [Turn] = []
        var index = 0
        while index < messages.count {
            let key = messages[index].id
            guard index + 1 < messages.count, plan.member(messages[index + 1].id)?.turnKey == key else {
                index += 1
                continue
            }
            var end = index + 1
            while end < messages.count, plan.member(messages[end].id)?.turnKey == key { end += 1 }
            let interrupted = end < messages.count && messages[end].isInterruption
            result.append(Turn(opener: messages[index], work: messages[(index + 1)..<end], isInterrupted: interrupted))
            index = end
        }
        return result
    }
}
