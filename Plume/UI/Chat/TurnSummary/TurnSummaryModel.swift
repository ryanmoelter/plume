import Foundation
import FoundationModels

/// What a collapsed turn's summary shows.
nonisolated enum TurnSummaryMode: String, CaseIterable, Sendable {
    /// The row reads "Worked for 1m 34s".
    case off
    /// A finished turn's row says what happened in place of "Worked".
    case oneLine
    /// A few bullets under the row, kept current while the turn runs.
    case bullets

    /// What runs: summaries need collapsed turns to sit on.
    func effective(collapsesTurns: Bool) -> TurnSummaryMode {
        collapsesTurns ? self : .off
    }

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

    /// What Settings says under the picker.
    var explanation: String {
        switch self {
        case .available: "Runs on Apple Intelligence, on this Mac."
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
    /// when the digest didn't fit. A digest of a turn that isn't finished
    /// (`ChatTurnDigest`) needs instructions that keep to what it lists as
    /// done.
    func summarize(digest: String, mode: TurnSummaryMode, isFinished: Bool, bulletLimit: Int) async throws -> String
}

/// Apple's on-device model.
nonisolated struct OnDeviceTurnSummaryModel: TurnSummaryModel {
    /// No instruction gives an example summary: the model copies an
    /// example's nouns into turns that never touched them. Both describe
    /// the work rather than what it turned up, since a reader skimming
    /// collapsed turns wants what each set out to do and whether it did.
    static let oneLineInstructions = """
        You summarize one turn of work by an AI coding agent, from a log of it. \
        Reply with one short sentence of at most twelve words that starts with a past-tense verb for what the agent did, \
        the way a commit message would, never with Summarized. \
        Say what the user asked for and whether the agent did it, the way a colleague would describe the work in passing. \
        Never report what the work turned up: no counts, numbers, IDs, versions or other figures. \
        Never describe the log or the summary itself, and never ask a question. \
        Use only what the log says: never add a file, feature or task it doesn't name. \
        If the final reply is none, the turn stopped early: say what it was doing, never that it finished. \
        Never quote a command or code. No preamble, no quotes, no final period.
        """

    static func bulletsInstructions(limit: Int) -> String {
        """
        You summarize one turn of work by an AI coding agent, from a log of it. \
        Reply with at most \(limit) bullets, one per line, each starting with "- ". \
        Each bullet is one outcome of the turn: a change the agent made, a check it ran or a question it answered. \
        An outcome usually took many steps, so most turns have only two or three. \
        Write each as a short phrase that starts with a past-tense verb for what the agent did. \
        Take the outcomes mostly from the agent's notes and final reply, and use the steps to fill gaps. \
        Never write one bullet per step, and never repeat an outcome. \
        Never report what the work turned up: no counts, numbers, IDs or other figures. \
        Never describe the log or the summary itself. \
        Use only what the log says: never add a file, feature or task it doesn't name. \
        If the final reply is none, the turn stopped early: never claim its last step finished. \
        Never describe waiting, tools or how the agent works. \
        Never quote a command or code. No preamble, no headings, no summary line, nothing but the bullets.
        """
    }

    static let liveBulletsInstructions = """
        You summarize the work so far of one turn by an AI coding agent that is still running, from a log of it. \
        Reply with one bullet per "Done" line, at most four, one per line, each starting with "- ". \
        Each bullet restates one done step as a short phrase in plain past tense. \
        Use only what the log says: never add a file, feature or task it doesn't name. \
        Never describe waiting, tools, upcoming steps or how the agent works. \
        Never quote a command or code. No preamble, no headings, no "Summary:" line, nothing but the bullets.
        """

    /// The most bullets a finished turn gets. A turn of up to three steps gets
    /// one a step; a longer one gets three, plus one for every eight steps
    /// past that, never more than six, so the model has to merge steps that
    /// served one goal.
    static func bulletLimit(forDigest digest: String) -> Int {
        bulletLimit(steps: digest.split(separator: "\n").count { $0.hasPrefix("Step: ") })
    }

    static func bulletLimit(steps: Int) -> Int {
        steps <= 3 ? max(steps, 1) : max(3, min(TurnSummaryReply.maximumBullets, 2 + steps / 8))
    }

    /// Reads the model's availability, which is observable, so a view that
    /// calls it updates when Apple Intelligence turns on or off.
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

    func summarize(digest: String, mode: TurnSummaryMode, isFinished: Bool, bulletLimit: Int) async throws -> String {
        let instructions = switch mode {
        case .bullets: isFinished ? Self.bulletsInstructions(limit: bulletLimit) : Self.liveBulletsInstructions
        case .off, .oneLine: Self.oneLineInstructions
        }
        let session = LanguageModelSession(model: .default, instructions: instructions)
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
    static let maximumBullets = 6

    /// The first non-empty line, without a lead-in, wrapping quotes, a list
    /// marker or a final period. A question, which the model sometimes asks
    /// back instead of summarizing, is no summary.
    static func oneLine(_ reply: String) -> String? {
        guard let line = lines(of: reply).first else { return nil }
        var text = line
        for prefix in ["summary:", "one line:"] where text.lowercased().hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        }
        text = cleaned(text)
        guard let first = text.first, !text.hasSuffix("?") else { return nil }
        return first.uppercased() + text.dropFirst()
    }

    /// A `**pair**` that opens at a line start, whitespace or punctuation other
    /// than `/`, and closes before whitespace, punctuation or the line end, so
    /// a glob like `src/**/Chat/**/*.swift` is no bold, and `**/` opens none.
    private static var boldPair: Regex<(Substring, Substring, Substring)> { /(^|\s|[\p{P}--[\/]])\*\*(?!\/)(\S|\S.*?\S)\*\*(?![^\s\p{P}])/ }

    /// Up to `maximumBullets` bullets, each without its marker. A "Summary:"
    /// line restates the bullets, and in a live turn it tends to claim the
    /// goal as done. A bullet about the agent's process, such as "Awaiting
    /// next call", names no step.
    static func bullets(_ reply: String, limit: Int = maximumBullets) -> [String] {
        let bullets = lines(of: reply)
            .filter { !$0.hasSuffix(":") && !$0.lowercased().hasPrefix("summary:") && !describesProcess($0) }
            .map(cleaned)
            .filter { !$0.isEmpty }
            .map { $0.prefix(1).uppercased() + $0.dropFirst() }
        var seen: Set<String> = []
        return Array(bullets.filter { seen.insert($0).inserted }.prefix(min(limit, maximumBullets)))
    }

    /// The bullets that share a word with some done step's label, so a
    /// bullet naming a step the log never lists goes. With more than one
    /// label, a word every label has, like the verb of a repeated step,
    /// tells them apart from nothing and doesn't count. A bullet with no
    /// word to judge stays.
    static func bullets(_ bullets: [String], backedBy labels: [String]) -> [String] {
        let labelWords = labels.map(words(of:))
        let shared = labelWords.count > 1 ? labelWords.dropFirst().reduce(labelWords.first ?? []) { $0.intersection($1) } : []
        let telling = labelWords.reduce(into: Set<String>()) { $0.formUnion($1) }.subtracting(shared)
        return bullets.filter { bullet in
            let words = words(of: bullet)
            return words.isEmpty || !words.isDisjoint(with: telling)
        }
    }

    private static let stopWords: Set<String> = [
        "a", "an", "and", "or", "the", "of", "to", "in", "on", "for", "with", "from", "at", "by",
        "it", "its", "is", "was", "were", "be", "been", "did", "done", "then", "that", "this", "all"
    ]

    /// Lowercased words without stop words, each without a common suffix,
    /// so "Checked" meets "Check". A file name like `a.swift` stays whole.
    private static func words(of text: String) -> Set<String> {
        let tokens = text.lowercased().split { !($0.isLetter || $0.isNumber || "._-/".contains($0)) }
        return Set(tokens.compactMap { token -> String? in
            let word = token.trimmingCharacters(in: CharacterSet(charactersIn: "._-/"))
            guard !word.isEmpty, !stopWords.contains(word) else { return nil }
            guard word.allSatisfy(\.isLetter) else { return word }
            for suffix in ["ing", "ed", "es", "s"] where word.hasSuffix(suffix) && word.count - suffix.count >= 3 {
                return String(word.dropLast(suffix.count))
            }
            return word
        })
    }

    static func describesProcess(_ line: String) -> Bool {
        line.lowercased().contains(/\b(awaiting|waiting|wait for|next call|next step|tool call)\b|\busing\b.*\btools?\b/)
    }

    /// Without backticks or bold markers, which the row draws as plain
    /// text, and without quotes or emphasis that wrap the whole line, or a
    /// final period. Anything else inside stays: a file name like `.env` is
    /// part of the summary.
    static func cleaned(_ line: String) -> String {
        var text = withoutFinalPeriod(line.replacing("`", with: "").replacing(boldPair, with: { $0.output.1 + $0.output.2 }).trimmingCharacters(in: .whitespaces))
        for (open, close) in [("\"", "\""), ("“", "”"), ("*", "*")]
        where text.count > open.count + close.count && text.hasPrefix(open) && text.hasSuffix(close) {
            let inner = text.dropFirst(open.count).dropLast(close.count)
            guard !inner.contains(open), !inner.contains(close) else { continue }
            text = String(inner).trimmingCharacters(in: .whitespaces)
        }
        return withoutFinalPeriod(text)
    }

    /// An ellipsis stays.
    private static func withoutFinalPeriod(_ text: String) -> String {
        guard text.hasSuffix("."), !text.hasSuffix("..") else { return text }
        return String(text.dropLast()).trimmingCharacters(in: .whitespaces)
    }

    private static func lines(of reply: String) -> [String] {
        reply.split(whereSeparator: \.isNewline).compactMap { raw in
            var line = raw.trimmingCharacters(in: .whitespaces)
            if let marker = line.firstMatch(of: /^(?:(?:[-*•]|\d+[.)])\s+)+/) {
                line = String(line[marker.range.upperBound...])
            }
            line = line.trimmingCharacters(in: .whitespaces)
            return line.isEmpty ? nil : line
        }
    }
}
