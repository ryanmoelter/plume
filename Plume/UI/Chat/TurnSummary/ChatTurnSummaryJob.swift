import Foundation

/// What a turn's toggle shows from Labs' turn summary.
nonisolated enum TurnSummaryDisplay: Equatable, Sendable {
    case oneLine(String)
    case bullets([String])

    var oneLine: String? {
        if case .oneLine(let text) = self { text } else { nil }
    }

    var bullets: [String] {
        if case .bullets(let bullets) = self { bullets } else { [] }
    }
}

/// One summary, from a turn's messages to the model's cleaned reply, run
/// off the main actor.
nonisolated enum ChatTurnSummaryJob {
    enum Outcome: Equatable, Sendable {
        /// The digest hashes to `previousHash`, so the summary stands.
        case unchanged
        case nothingToSummarize
        case summary(digestHash: Int, display: TurnSummaryDisplay)
        case failed(String)
    }

    /// Room for the instructions and the reply, out of the context.
    static let reservedTokens = 700

    @concurrent
    static func run(
        opener: ChatMessage,
        work: ArraySlice<ChatMessage>,
        isFinished: Bool = true,
        mode: TurnSummaryMode,
        model: any TurnSummaryModel,
        previousHash: Int?
    ) async -> Outcome {
        let entries = ChatTurnDigest.entries(opener: opener, work: work, isFinished: isFinished)
        guard !entries.isEmpty else { return .nothingToSummarize }
        let digestHash = ChatTurnDigest.render(entries).hashValue
        if digestHash == previousHash { return .unchanged }
        let budget = max(model.contextSize - reservedTokens, 400)
        do {
            let reply: String
            do {
                let digest = try await ChatTurnDigest.fitted(entries, budget: budget, count: { try await model.tokenCount(for: $0) })
                reply = try await model.summarize(digest: digest, mode: mode, isFinished: isFinished)
            } catch TurnSummaryError.contextSizeExceeded {
                let digest = try await ChatTurnDigest.fitted(entries, budget: budget / 2, count: { try await model.tokenCount(for: $0) })
                reply = try await model.summarize(digest: digest, mode: mode, isFinished: isFinished)
            }
            guard let display = display(of: reply, mode: mode) else { return .failed("unusable reply") }
            return .summary(digestHash: digestHash, display: display)
        } catch {
            return .failed(String(describing: error))
        }
    }

    static func display(of reply: String, mode: TurnSummaryMode) -> TurnSummaryDisplay? {
        switch mode {
        case .off:
            return nil
        case .oneLine:
            return TurnSummaryReply.oneLine(reply).map(TurnSummaryDisplay.oneLine)
        case .bullets:
            let bullets = TurnSummaryReply.bullets(reply)
            return bullets.isEmpty ? nil : .bullets(bullets)
        }
    }
}
