import Foundation

/// A turn reduced to the text a summarizer reads: what opened it, each tool
/// call's label, the prose between calls, and the start of the final reply.
///
/// A live turn's digest lists only the calls that have answered: no request,
/// no prose, no input and no final reply. Given the request, even marked as
/// not done, a call still running, or the agent's "Now I'll …", the model
/// lists steps the agent has yet to take as done.
nonisolated enum ChatTurnDigest {
    /// How a turn handed over to the user, rather than stopping short.
    enum Ask: Equatable, Hashable, Sendable {
        case question
        case plan

        init?(_ message: ChatMessage) {
            guard let call = ChatTurnCollapse.askCall(of: message) else { return nil }
            switch call.interactive {
            case .plan: self = .plan
            case .questions, nil: self = .question
            }
        }
    }

    struct Entry: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case request
            case tool
            /// A live turn's call that has answered.
            case done
            case note
            case input
            case reply
            /// A finished turn that was cut off before its closing prose.
            case noReply
            /// A finished turn that ended by asking the user something.
            case asked(Ask)
        }

        var kind: Kind
        var text: String
        /// How many calls in a row had this label.
        var repeats = 1

        var line: String {
            switch kind {
            case .request: "Request: \(text)"
            case .tool: "Step: \(text)" + (repeats > 1 ? " (\(repeats) times)" : "")
            case .done: "Done: \(text)"
            case .note: "Said: \(text)"
            case .input: "Input: \(text)"
            case .reply: "Final reply: \(text)"
            case .noReply: "Final reply: none, the turn stopped first"
            case .asked(.question): "Ended: asked the user a question"
            case .asked(.plan): "Ended: presented a plan for the user to approve"
            }
        }
    }

    static let requestLimit = 400
    static let noteLimit = 200
    static let replyLimit = 600
    static let omittedLine = "(earlier steps omitted)"

    /// Nil-free and in order. Empty when the turn did nothing a summary
    /// could name, such as a Codex turn with no items yet, or a live turn
    /// with no call answered. Without `endsInReply`, as for a group's run of
    /// work, nothing in `work` is a reply and its end is no stop.
    static func entries(
        opener: ChatMessage,
        work: some BidirectionalCollection<ChatMessage>,
        isFinished: Bool = true,
        isInterrupted: Bool = false,
        endsInReply: Bool = true,
        asked: Ask? = nil
    ) -> [Entry] {
        var result: [Entry] = []
        if isFinished, let request = prose(of: opener) {
            result.append(Entry(kind: .request, text: trimmed(request, to: requestLimit)))
        }
        let replyID = isFinished && endsInReply ? ChatTurnCollapse.replyMessage(of: work, replyIsFinal: true)?.id : nil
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
                            let text = label(of: call) + (call.didFail ? " (failed)" : "")
                            if let last = result.last, last.kind == .tool, last.text == text {
                                result[result.count - 1].repeats += 1
                            } else {
                                result.append(Entry(kind: .tool, text: text))
                            }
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
        guard workEntries > 0 else { return [] }
        if isFinished, endsInReply, let asked {
            result.append(Entry(kind: .asked(asked), text: ""))
        } else if isFinished, endsInReply, !result.contains(where: { $0.kind == .reply }), stoppedEarly(work, isInterrupted: isInterrupted) {
            result.append(Entry(kind: .noReply, text: ""))
        }
        return result
    }

    /// Whether the turn was cut off: the user interrupted it (the interruption
    /// opens the next turn, so the caller passes it in), or its last reply
    /// stopped for a reason other than `end_turn`. A turn that ended normally
    /// without prose, as one whose last message is an image, is complete, and
    /// so is one whose last reply names no stop reason.
    static func stoppedEarly(_ work: some BidirectionalCollection<ChatMessage>, isInterrupted: Bool) -> Bool {
        if isInterrupted { return true }
        guard let last = work.last(where: { $0.role == .assistant }), let reason = last.stopReason else { return false }
        return reason != "end_turn"
    }

    /// The model's own description, else the tool's name and detail. A command's
    /// leading `cd <worktree> &&` and an MCP tool's `mcp__server__` prefix
    /// carry no meaning a summary could use, and cost the small model words.
    static func label(of call: ToolCall) -> String {
        let summary = call.summary
        if summary.descriptionIsModelWritten, let description = summary.description { return description }
        let name = toolName(call)
        guard let detail = detail(of: call) else { return name }
        return "\(name): \(trimmed(detail, to: ToolCallSummary.maxDetailLength))"
    }

    private static func toolName(_ call: ToolCall) -> String {
        let name = isMCP(call) ? call.name : call.summary.name
        let parts = name.split(separator: "__", omittingEmptySubsequences: true)
        guard name.hasPrefix("mcp__"), parts.count == 3 else { return name }
        return "\(parts[1]) \(parts[2].replacing("_", with: " "))"
    }

    /// Claude's MCP calls are named `mcp__server__tool`; Codex's carry that
    /// name too, under a summary named "MCP".
    private static func isMCP(_ call: ToolCall) -> Bool {
        call.summary.name.hasPrefix("mcp__") || (call.summary.name == "MCP" && call.name.hasPrefix("mcp__"))
    }

    private static func detail(of call: ToolCall) -> String? {
        if isMCP(call), case .json(let json) = call.input,
           let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] {
            return ["title", "query", "id"].lazy.compactMap { object[$0] as? String }.first
        }
        guard var detail = call.summary.detail else { return nil }
        let wrapper = "\(call.summary.name)("
        if detail.hasPrefix(wrapper), detail.hasSuffix(")") {
            detail = String(detail.dropFirst(wrapper.count).dropLast())
        }
        if call.summary.name == "Bash", let range = detail.firstRange(of: /^cd\s+("[^"]*"|'[^']*'|\S+)\s*&&\s*/) {
            detail.removeSubrange(range)
        }
        if detail.hasPrefix("?: ") { detail.removeFirst(3) }
        return detail.isEmpty ? nil : detail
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
        entry.kind != .request && entry.kind != .reply && entry.kind != .noReply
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
            case .injected(let kind, let text): prose(of: kind, text)
            default: nil
            }
        }
        let text = parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// What a summary can use of an injected line. A skill's body, a
    /// command's output and the harness's notes are not the user's input,
    /// and a task notification is XML whose only readable part is its
    /// summary.
    private static func prose(of kind: InjectedContent, _ raw: String) -> String? {
        switch kind {
        case .userMessage, .pastedContent, .interrupted:
            return kind.bodyText(raw)
        case .slashCommand:
            return kind.slashCommandLine?.line
        case .agentMessage:
            return [kind.markerLabel, kind.bodyText(raw)].compactMap(\.self).joined(separator: ": ")
        case .taskNotification:
            let summary = raw.firstMatch(of: /<summary>([^<]*)<\/summary>/).map { ": \($0.1)" } ?? ""
            return (kind.markerLabel ?? "") + summary
        case .shellCommand, .sideSessionEvent, .limitContinue:
            return kind.markerLabel
        case .skill, .commandOutput, .commandCaveat, .shellOutput, .systemNote, .compactSummary:
            return nil
        }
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
