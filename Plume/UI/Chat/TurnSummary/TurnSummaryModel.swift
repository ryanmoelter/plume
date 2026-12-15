import Foundation
import FoundationModels

/// What Labs' turn summary shows on a collapsed turn.
nonisolated enum TurnSummaryMode: String, CaseIterable, Sendable {
    /// The row reads "Worked for 1m 34s".
    case off
    /// A finished turn's row says what happened in place of "Worked".
    case oneLine
    /// A few bullets under the row, kept current while the turn runs.
    case bullets

    var title: String {
        switch self {
        case .off: "Off"
        case .oneLine: "One line"
        case .bullets: "Bullets"
        }
    }
}

nonisolated enum TurnSummaryAvailability: Equatable, Sendable {
    case available
    case deviceNotEligible
    case appleIntelligenceNotEnabled
    case modelNotReady
    case unknown

    init(_ availability: SystemLanguageModel.Availability) {
        switch availability {
        case .available: self = .available
        case .unavailable(.deviceNotEligible): self = .deviceNotEligible
        case .unavailable(.appleIntelligenceNotEnabled): self = .appleIntelligenceNotEnabled
        case .unavailable(.modelNotReady): self = .modelNotReady
        case .unavailable: self = .unknown
        }
    }

    /// What Settings says under the picker. Nil when the model is ready.
    var explanation: String? {
        switch self {
        case .available: nil
        case .deviceNotEligible: "This Mac can't run Apple Intelligence, so turns keep their usual label."
        case .appleIntelligenceNotEnabled: "Apple Intelligence is off. Turn it on in System Settings to summarize turns."
        case .modelNotReady: "Apple Intelligence is still getting ready. Summaries start once it is."
        case .unknown: "Apple Intelligence isn't available right now."
        }
    }
}

nonisolated enum TurnSummaryError: Error, Equatable {
    case contextSizeExceeded
    case unusableReply
}

/// Summarizes a turn's digest. Its async methods run on the caller's
/// executor, so `ChatTurnSummaryJob` calls them off the main actor.
nonisolated protocol TurnSummaryModel: Sendable {
    var availability: TurnSummaryAvailability { get }
    /// Tokens the model takes in and gives back, all told.
    var contextSize: Int { get }
    func tokenCount(for text: String) async throws -> Int
    /// The model's raw reply. Throws `TurnSummaryError.contextSizeExceeded`
    /// when the digest didn't fit.
    func summarize(digest: String, mode: TurnSummaryMode) async throws -> String
}

/// Apple's on-device model.
nonisolated struct OnDeviceTurnSummaryModel: TurnSummaryModel {
    static let oneLineInstructions = """
        You summarize one turn of work by an AI coding agent, from a log of what it did. \
        Reply with a single short sentence of at most ten words saying what the agent actually did, \
        in plain past tense, such as "Fixed the flaky login test" or "Added image paste to the composer". \
        Be specific: name the feature, file or bug. No preamble, no quotes, no final period.
        """

    static let bulletsInstructions = """
        You summarize one turn of work by an AI coding agent, from a log of what it did. \
        Reply with two to five bullets, one per line, each starting with "- ". \
        Each bullet is a short phrase in plain past tense saying what the agent did, \
        such as "- Read the login tests" or "- Fixed a race in the session cache". \
        Be specific: name files, commands and bugs. No preamble, no headings, nothing but the bullets.
        """

    var availability: TurnSummaryAvailability { TurnSummaryAvailability(SystemLanguageModel.default.availability) }

    var contextSize: Int { SystemLanguageModel.default.contextSize }

    func tokenCount(for text: String) async throws -> Int {
        if #available(macOS 26.4, *) {
            return try await SystemLanguageModel.default.tokenCount(for: text)
        }
        return ChatTurnDigest.estimatedTokens(text)
    }

    static func isContextSizeExceeded(_ error: any Error) -> Bool {
        if case LanguageModelSession.GenerationError.exceededContextWindowSize = error { return true }
        if #available(macOS 27.0, *), case LanguageModelError.contextSizeExceeded = error { return true }
        return false
    }

    func summarize(digest: String, mode: TurnSummaryMode) async throws -> String {
        let session = LanguageModelSession(
            model: .default,
            instructions: mode == .bullets ? Self.bulletsInstructions : Self.oneLineInstructions
        )
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: mode == .bullets ? 160 : 40)
        do {
            return try await session.respond(to: "Log of the turn:\n" + digest, options: options).content
        } catch let error where Self.isContextSizeExceeded(error) {
            throw TurnSummaryError.contextSizeExceeded
        }
    }
}

/// Reduces a model's reply to what a row can show.
nonisolated enum TurnSummaryReply {
    static let maximumBullets = 5

    /// The first non-empty line, without a lead-in, wrapping quotes, a list
    /// marker or a final period.
    static func oneLine(_ reply: String) -> String? {
        guard let line = lines(of: reply).first else { return nil }
        var text = line
        for prefix in ["summary:", "one line:"] where text.lowercased().hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”*`.")).trimmingCharacters(in: .whitespaces)
        guard let first = text.first else { return nil }
        return first.uppercased() + text.dropFirst()
    }

    /// Up to `maximumBullets` bullets, each without its marker.
    static func bullets(_ reply: String) -> [String] {
        let bullets = lines(of: reply)
            .filter { !$0.hasSuffix(":") }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"“”*`.")).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
        var seen: Set<String> = []
        return Array(bullets.filter { seen.insert($0).inserted }.prefix(maximumBullets))
    }

    private static func lines(of reply: String) -> [String] {
        reply.split(whereSeparator: \.isNewline).compactMap { raw in
            var line = raw.trimmingCharacters(in: .whitespaces)
            if let marker = line.firstMatch(of: /^(?:[-*•]|\d+[.)])\s+/) {
                line = String(line[marker.range.upperBound...])
            }
            line = line.trimmingCharacters(in: .whitespaces)
            return line.isEmpty ? nil : line
        }
    }
}
