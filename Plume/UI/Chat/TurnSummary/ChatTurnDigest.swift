import Foundation

/// A turn reduced to the text a summarizer reads: what opened it, each tool
/// call's label, the prose between calls, and the start of the final reply.
///
/// A live turn's digest names the request as its goal and lists only the
/// calls that have answered: no prose, no input and no final reply. Given the
/// request as if it were work, a call still running, or the agent's "Now
/// I'll …", the model lists steps the agent has yet to take as done.
nonisolated enum ChatTurnDigest {
    struct Entry: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case request
            /// A live turn's request, which it is still working on.
            case goal
            case tool
            /// A live turn's call that has answered.
            case done
            case note
            case input
            case reply
        }

        var kind: Kind
        var text: String

        var line: String {
            switch kind {
            case .request: "Request: \(text)"
            case .goal: "Goal, not done yet: \(text)"
            case .tool: "Step: \(text)"
            case .done: "Done: \(text)"
            case .note: "Said: \(text)"
            case .input: "Input: \(text)"
            case .reply: "Final reply: \(text)"
            }
        }
    }

    static let requestLimit = 400
    static let noteLimit = 200
    static let replyLimit = 300
    static let omittedLine = "(earlier steps omitted)"

    /// Nil-free and in order. Empty when the turn did nothing a summary
    /// could name, such as a Codex turn with no items yet, or a live turn
    /// with no call answered.
    static func entries(
        opener: ChatMessage,
        work: some BidirectionalCollection<ChatMessage>,
        isFinished: Bool = true
    ) -> [Entry] {
        var result: [Entry] = []
        if let request = prose(of: opener) {
            result.append(Entry(kind: isFinished ? .request : .goal, text: trimmed(request, to: requestLimit)))
        }
        let replyID = isFinished ? work.last(where: { $0.role == .assistant })?.id : nil
        var workEntries = 0
        for message in work {
            switch message.role {
            case .user:
                if isFinished, let text = prose(of: message) {
                    result.append(Entry(kind: .input, text: trimmed(text, to: noteLimit)))
                }
            case .notice:
                continue
            case .assistant:
                let replyStart = message.id == replyID ? closingTextStart(of: message.blocks) : message.blocks.count
                var reply: [String] = []
                for (index, block) in message.blocks.enumerated() {
                    switch block {
                    case .toolCall(let call):
                        if isFinished {
                            result.append(Entry(kind: .tool, text: label(of: call)))
                        } else if call.result != nil || !call.resultImages.isEmpty {
                            result.append(Entry(kind: .done, text: label(of: call)))
                        } else {
                            continue
                        }
                        workEntries += 1
                    case .markdown(let text):
                        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard isFinished, !text.isEmpty else { continue }
                        if index >= replyStart {
                            reply.append(text)
                        } else {
                            result.append(Entry(kind: .note, text: trimmed(text, to: noteLimit)))
                            if isFinished { workEntries += 1 }
                        }
                    case .thinking, .injected, .notice, .image:
                        continue
                    }
                }
                if !reply.isEmpty {
                    result.append(Entry(kind: .reply, text: trimmed(reply.joined(separator: " "), to: replyLimit)))
                }
            }
        }
        return workEntries == 0 ? [] : result
    }

    /// The label the live turn's row gives the call.
    static func label(of call: ToolCall) -> String {
        let summary = call.summary
        return summary.description ?? summary.shortDetail.map { "\(summary.name): \($0)" } ?? summary.name
    }

    static func render(_ entries: [Entry]) -> String {
        entries.map(\.line).joined(separator: "\n")
    }

    /// The rendered entries within `budget` tokens. Over it, the oldest work
    /// goes first, keeping the request and the reply, so the summary
    /// describes where the turn ended up.
    static func fitted(
        _ entries: [Entry],
        budget: Int,
        count: (String) async throws -> Int
    ) async throws -> String {
        var kept = entries
        var omitted = false
        func text() -> String {
            guard omitted else { return render(kept) }
            var lines = kept.map(\.line)
            lines.insert(omittedLine, at: kept.first.map { !isWork($0) } == true ? 1 : 0)
            return lines.joined(separator: "\n")
        }
        // A cheap first cut, so the exact count runs a few times at most.
        while estimatedTokens(text()) > budget, dropOldestWork(from: &kept) { omitted = true }
        for _ in 0..<6 {
            let tokens = try await count(text())
            guard tokens > budget else { return text() }
            let excess = Double(tokens - budget) / Double(max(tokens, 1))
            let workCount = kept.count(where: isWork)
            let drops = max(1, Int((Double(workCount) * excess).rounded(.up)))
            var dropped = false
            for _ in 0..<drops where dropOldestWork(from: &kept) { dropped = true }
            if dropped {
                omitted = true
            } else {
                shortenEnds(of: &kept)
            }
        }
        return text()
    }

    /// About four characters a token, rounded up a little for code.
    static func estimatedTokens(_ text: String) -> Int {
        Int((Double(text.utf8.count) / 3.5).rounded(.up))
    }

    private static func isWork(_ entry: Entry) -> Bool {
        entry.kind != .request && entry.kind != .goal && entry.kind != .reply
    }

    private static func dropOldestWork(from entries: inout [Entry]) -> Bool {
        guard let index = entries.firstIndex(where: isWork) else { return false }
        entries.remove(at: index)
        return true
    }

    private static func shortenEnds(of entries: inout [Entry]) {
        for index in entries.indices {
            entries[index].text = trimmed(entries[index].text, to: max(40, entries[index].text.count / 2))
        }
    }

    private static func prose(of message: ChatMessage) -> String? {
        let parts = message.blocks.compactMap { block -> String? in
            switch block {
            case .markdown(let text): text
            case .injected(let kind, let text): kind.slashCommandLine?.line ?? kind.bodyText(text)
            default: nil
            }
        }
        let text = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Where the closing run of prose begins, after the last tool call.
    private static func closingTextStart(of blocks: [ChatBlock]) -> Int {
        guard let lastCall = blocks.lastIndex(where: { if case .toolCall = $0 { true } else { false } }) else {
            return 0
        }
        return lastCall + 1
    }

    static func trimmed(_ text: String, to limit: Int) -> String {
        let flat = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard flat.count > limit else { return flat }
        return String(flat.prefix(limit)).trimmingCharacters(in: .whitespaces) + "…"
    }
}
