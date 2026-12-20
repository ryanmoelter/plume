import Foundation

/// What a turn's toggle shows from the turn summary.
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

/// One summary, from a turn's or a group's messages to the model's cleaned
/// reply, run off the main actor.
nonisolated enum ChatTurnSummaryJob {
    enum Outcome: Equatable, Sendable {
        /// The digest hashes to `previousHash`, so the summary stands.
        case unchanged
        case nothingToSummarize
        case summary(digestHash: Int, display: TurnSummaryDisplay)
        /// The model answered, but with nothing a row can show.
        case unusableReply
        /// The model threw, which may pass.
        case failed(String)
    }

    /// Room for the instructions and the reply, out of the context.
    static let reservedTokens = 700

    @concurrent
    static func run(
        opener: ChatMessage,
        work: ArraySlice<ChatMessage>,
        isFinished: Bool = true,
        isInterrupted: Bool = false,
        endsInReply: Bool = true,
        asked: ChatTurnDigest.Ask? = nil,
        mode: TurnSummaryMode,
        model: any TurnSummaryModel,
        previousHash: Int?
    ) async -> Outcome {
        let entries = ChatTurnDigest.entries(
            opener: opener, work: work, isFinished: isFinished, isInterrupted: isInterrupted, endsInReply: endsInReply,
            asked: asked
        )
        guard !entries.isEmpty else { return .nothingToSummarize }
        let digestHash = ChatTurnDigest.render(entries).hashValue
        if digestHash == previousHash { return .unchanged }
        let bulletLimit = isFinished
            ? OnDeviceTurnSummaryModel.bulletLimit(steps: entries.count { $0.kind == .tool })
            : TurnSummaryReply.maximumBullets
        let budget = max(model.contextSize - reservedTokens, 400)
        do {
            let reply: String
            do {
                let digest = try await ChatTurnDigest.fitted(entries, budget: budget, count: { try await model.tokenCount(for: $0) })
                reply = try await model.summarize(digest: digest, mode: mode, isFinished: isFinished, bulletLimit: bulletLimit)
            } catch TurnSummaryError.contextSizeExceeded {
                let digest = try await ChatTurnDigest.fitted(entries, budget: budget / 2, count: { try await model.tokenCount(for: $0) })
                reply = try await model.summarize(digest: digest, mode: mode, isFinished: isFinished, bulletLimit: bulletLimit)
            }
            let doneLabels = isFinished ? nil : entries.filter { $0.kind == .done }.map(\.text)
            guard let display = display(of: reply, mode: mode, doneLabels: doneLabels, bulletLimit: bulletLimit) else { return .unusableReply }
            return .summary(digestHash: digestHash, display: display)
        } catch {
            return .failed(String(describing: error))
        }
    }

    /// A live turn's bullets keep only those `doneLabels` back, so none
    /// that names a step still to come survives. With none left the reply
    /// is unusable, and the turn keeps its last summary.
    static func display(of reply: String, mode: TurnSummaryMode, doneLabels: [String]? = nil, bulletLimit: Int = TurnSummaryReply.maximumBullets) -> TurnSummaryDisplay? {
        switch mode {
        case .off:
            return nil
        case .oneLine:
            return TurnSummaryReply.oneLine(reply).map(TurnSummaryDisplay.oneLine)
        case .bullets:
            var bullets = TurnSummaryReply.bullets(reply, limit: bulletLimit)
            if let doneLabels { bullets = TurnSummaryReply.bullets(bullets, backedBy: doneLabels) }
            return bullets.isEmpty ? nil : .bullets(bullets)
        }
    }
}
