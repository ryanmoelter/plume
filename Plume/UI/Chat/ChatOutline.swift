import Foundation

/// The conversation reduced to what the minimap needs: the things the user
/// said or was asked, carrying their opening line, with each run of agent
/// output between them collapsed into one weighted entry. `MinimapLayout`
/// turns it into the minimap's rows.
struct ChatOutline: Equatable {
    var entries: [Entry] = []

    struct Entry: Equatable, Identifiable {
        /// The id of the piece to scroll to, which is the first of whatever
        /// this entry covers.
        var id: String
        /// The message this entry starts in, so a prompt long enough to split
        /// across pieces stays one landmark.
        var messageID: String
        var kind: Kind
        /// How much room this entry takes in the conversation, relative to
        /// the other entries. Never a measured layout height.
        var weight: CGFloat
        /// Every piece this entry stands for, so the panel can tell whether
        /// any of it is on screen.
        var pieceIDs: Set<String> = []
    }

    enum Kind: Equatable {
        /// Something the user typed, carrying its first line.
        case prompt(String)
        /// A question the agent asked, which is the user's turn to answer.
        case question(String)
        /// A plan the agent proposed, which is the user's turn to approve.
        case plan(String)
        /// The user stopping the agent mid-turn.
        case interruption
        /// A shell command the user ran with `!`.
        case shellCommand(String)
        /// Everything the agent produced between two pieces of user input.
        case response

        /// Whether the user said this or was asked it, as opposed to the
        /// agent's own output. What earns a bookmark on the minimap.
        var isUserInput: Bool { self != .response }

        /// Whether the user themselves is the one who produced this, as
        /// opposed to being asked something by the agent. `.question` and
        /// `.plan` earn a bookmark too (`isUserInput`), but `userInputKind`
        /// builds both from an assistant tool call, so neither is something
        /// the user sent — only something the user has yet to answer.
        var isSentByUser: Bool {
            switch self {
            case .prompt, .shellCommand, .interruption: true
            case .question, .plan, .response: false
            }
        }

        /// The line this entry carries, empty for a run of agent output.
        var text: String {
            switch self {
            case .prompt(let text), .question(let text), .plan(let text),
                 .shellCommand(let text): text
            case .interruption: "Interrupted"
            case .response: ""
            }
        }

        /// What marks this as something other than the user's own words.
        /// The user's messages carry no icon: they are the common case, and
        /// a mark against every one of them would be noise rather than a
        /// distinction.
        var symbol: String? {
            switch self {
            case .response: nil
            // A slash command reaches the map as the message the user
            // typed, which is the one the chat shows too. The leading slash
            // already marks it; this only makes the map say so as plainly
            // as the row does.
            case .prompt(let text): text.hasPrefix("/") ? "chevron.forward.square" : nil
            case .question: StatusSymbol.question.name
            case .plan: StatusSymbol.plan.name
            case .interruption: StatusSymbol.interruption.name
            case .shellCommand: "terminal"
            }
        }
    }

    var isEmpty: Bool { entries.isEmpty }
}

/// Builds the outline from the same pieces the list renders.
///
/// Weight is a crude estimate — character count, plus a flat allowance for
/// the things that take room without carrying much text. Nothing here is fed
/// by a measured layout height; the constants are meant to be tuned by eye.
enum ChatOutlineBuilder {
    /// Roughly the characters a line of the chat's reading measure holds,
    /// borrowed from `ChatPieceMetrics`' own estimate.
    static let charactersPerLine: CGFloat = 60

    /// What a collapsed tool call is worth. It draws one short row whatever
    /// it contains, so its text length says nothing about its height.
    static let toolCallWeight: CGFloat = 40

    /// A code block is denser and taller per character than prose, and a long
    /// one is bounded rather than growing without limit.
    static let codeBlockWeight: CGFloat = 120

    /// An image draws at a fixed size regardless of its payload, whose
    /// characters are base64 and would otherwise dwarf everything.
    static let imageWeight: CGFloat = 200

    /// What a prompt occupies. It draws as one line of text whatever its
    /// length, so a fixed weight is what keeps the map's own geometry —
    /// which is what the scroll position is read from — agreeing with what
    /// is actually on screen.
    static let promptWeight: CGFloat = 22

    /// The floor for a run of responses. Small: the map exists to find
    /// prompts, so a response only has to show that *something* sits between
    /// two of them.
    static let minimumWeight: CGFloat = 4

    /// Sets the size of responses against a prompt's fixed `promptWeight`.
    /// At 1.8 a median response run (about 800) comes out near 13.5.
    static let responseScale: CGFloat = 1.8

    /// Makes every tenfold increase in length double a response's height.
    static let responseExponent: CGFloat = log10(2)

    /// About 1.5× a 99th-percentile run: tall enough to read as huge without
    /// a single pathological run owning the map.
    static let maximumResponseWeight: CGFloat = 45

    /// Compresses a run of agent output into the room it gets on the map.
    ///
    /// Response lengths run to orders of magnitude — a one-line answer
    /// against a turn with forty tool calls — so at true scale the longest
    /// runs own the map entirely. A fractional power pulls that range in
    /// while staying monotonic, and unlike a logarithm it keeps a fixed ratio
    /// per order of magnitude, so long runs still stand out.
    static func compress(_ weight: CGFloat) -> CGFloat {
        guard weight > 0 else { return minimumWeight }
        return min(maximumResponseWeight, max(minimumWeight, responseScale * pow(weight, responseExponent)))
    }

    static func outline(from pieces: [ChatPiece]) -> ChatOutline {
        outline(from: pieces, weighing: weight(of:))
    }

    /// `weighing` must return what `weight(of:)` would, which lets a caller
    /// that keeps pieces across builds reuse each one's.
    static func outline(from pieces: [ChatPiece], weighing: (ChatPiece) -> CGFloat) -> ChatOutline {
        var entries: [ChatOutline.Entry] = []

        for piece in pieces {
            guard piece.messageID != ChatPieceSplitter.workingID else { continue }
            let weight = weighing(piece)

            if let kind = userInputKind(of: piece) {
                // A prompt long enough to split across pieces is still one
                // thing the user said, so the later pieces join the entry
                // rather than repeating it down the map. Its text and its
                // scroll target stay the first piece's, which is where the
                // prompt starts.
                if let last = entries.last, last.kind.isUserInput, last.messageID == piece.messageID {
                    entries[entries.count - 1].pieceIDs.insert(piece.id)
                    continue
                }
                entries.append(
                    ChatOutline.Entry(
                        id: piece.id,
                        messageID: piece.messageID,
                        kind: kind,
                        weight: weight,
                        pieceIDs: [piece.id]
                    )
                )
                continue
            }

            // Everything else is the agent working. A run of it between two
            // pieces of user input reads as one area, however many messages
            // the transcript split it into.
            if entries.last?.kind == .response {
                entries[entries.count - 1].weight += weight
                entries[entries.count - 1].pieceIDs.insert(piece.id)
            } else {
                entries.append(
                    ChatOutline.Entry(
                        id: piece.id,
                        messageID: piece.messageID,
                        kind: .response,
                        weight: weight,
                        pieceIDs: [piece.id]
                    )
                )
            }
        }

        for index in entries.indices {
            entries[index].weight = entries[index].kind.isUserInput
                ? promptWeight
                : compress(entries[index].weight)
        }
        return ChatOutline(entries: entries)
    }

    /// A question or plan, which is not the user's message but is the
    /// user's turn, so it anchors like a prompt. `ChatTurnCollapse` ends a
    /// turn at one for the same reason.
    nonisolated static func userInputKind(of call: ToolCall) -> ChatOutline.Kind? {
        switch call.interactive {
        case .questions(let questions): .question(questions.first?.question ?? "Question")
        case .plan(let markdown, _): .plan(PlanSummary.title(of: markdown) ?? "Plan")
        case nil: nil
        }
    }

    /// What the user said or was asked, or nil for the agent's own output.
    ///
    /// The user's role alone is not the test. A transcript records plenty
    /// under that role that the user never typed — an interruption marker, a
    /// slash command's caveat and output, a background task reporting back —
    /// and anchoring on those would put a landmark where nothing was said.
    /// `InjectedContent.isSentByUser` draws that line, and
    /// `ChatMessage.isSentByUser` applies it to whole messages for the
    /// chat's turns, so the map and the turns agree on what the user sent.
    private static func userInputKind(of piece: ChatPiece) -> ChatOutline.Kind? {
        if case .toolCall(let call, _) = piece.content, let kind = userInputKind(of: call) { return kind }
        guard piece.role == .user else { return nil }
        // Another agent's message arrives under the user's role but is not
        // the user speaking, so it anchors nothing.
        guard piece.wash != .agentBubble else { return nil }
        switch piece.content {
        case .injected(let content, let text):
            guard content.isSentByUser else { return nil }
            // An interruption is the user reaching for the conversation
            // rather than writing in it, and it marks where a turn was cut
            // short — which is exactly what a reader scans back for.
            if content == .interrupted { return .interruption }
            if content == .limitContinue { return .prompt(content.markerLabel ?? "") }
            // A `!` command is the user acting on the conversation, not the
            // agent producing output, so it anchors the map the way a prompt
            // does. Only the command — its output is the agent's half.
            if case .shellCommand(let command) = content {
                return .shellCommand(firstLine(of: command))
            }
            return .prompt(firstLine(of: text))
        case .markdown, .codeSegment, .listSegment, .image, .imageGroup:
            return .prompt(firstLine(of: promptText(of: piece).replacingOccurrences(of: String(ReferenceChipText.placeholder), with: "")))
        case .userMessageToggle:
            // Always follows its prompt's pieces, so it joins that entry.
            return .prompt("")
        default:
            return nil
        }
    }

    /// The opening line, which is all the panel has room for.
    private static func firstLine(of text: String) -> String {
        text
            .split(separator: "\n", omittingEmptySubsequences: true)
            .first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }

    private static func promptText(of piece: ChatPiece) -> String {
        switch piece.content {
        case .markdown(let block, _): text(of: block)
        case .codeSegment(let segment): segment.code
        case .listSegment(let segment): segment.items.first?.text ?? ""
        case .injected(_, let text): text
        default: ""
        }
    }

    static func weight(of piece: ChatPiece) -> CGFloat {
        switch piece.content {
        case .markdown(let block, _):
            proseWeight(of: text(of: block), block: block)
        case .codeSegment:
            codeBlockWeight
        case .listSegment(let segment):
            proseWeight(of: segment.items.map(\.text).joined(separator: "\n"), block: nil)
        case .thinking(let text):
            proseWeight(of: text, block: nil)
        case .toolCall:
            toolCallWeight
        case .injected(_, let text):
            proseWeight(of: text, block: nil)
        case .slashCommandPrompt:
            toolCallWeight
        case .agentPeer:
            toolCallWeight
        case .agentMessageToggle, .userMessageToggle:
            0
        case .turnToggle, .turnGroup, .turnSummary:
            0
        case .notice(let notice):
            proseWeight(of: notice.title, block: nil)
        case .image:
            imageWeight
        case let .imageGroup(group):
            imageWeight * CGFloat(group.images.count)
        case .working, .waitingOnSubagents:
            0
        }
    }

    /// Lines of reading measure, scaled so a weight reads as points of height
    /// rather than as a character count.
    private static func proseWeight(of text: String, block: MarkdownBlock?) -> CGFloat {
        if case .codeBlock = block { return codeBlockWeight }
        let wrapped = CGFloat(text.count) / charactersPerLine
        let explicit = CGFloat(text.split(separator: "\n").count)
        return max(wrapped, explicit) * 24
    }

    private static func text(of block: MarkdownBlock) -> String {
        switch block {
        case .heading(_, let text): text
        case .paragraph(let text): text
        case .list(let items): items.map(\.text).joined(separator: "\n")
        case .codeBlock(_, let code): code
        case .quote(let text, _): text
        case .table(let header, _, let rows):
            (header + rows.flatMap { $0 }).joined(separator: " ")
        case .rule: ""
        case .media(let items): items.map(\.alt).filter { !$0.isEmpty }.joined(separator: " ")
        case .details(let summary, _, _): summary
        }
    }
}
