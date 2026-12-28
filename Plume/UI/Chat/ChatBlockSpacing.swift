import Foundation

/// Chooses the gap above a chat item from what sits above it.
///
/// A run of tool calls should read as one list rather than as several
/// separated statements, so consecutive one-line rows sit tight. The agent's
/// text sits a block's gap from more text and a wider gap from a section of
/// one-line rows, above and below it. A change of speaker takes the full gap.
/// The gap follows what the two rows are, not where the transcript splits
/// messages: a tool result ends the assistant's message there, so one turn
/// arrives as many messages.
enum ChatBlockSpacing {
    /// What an item is, as far as spacing is concerned.
    enum Kind: Equatable {
        case toolCall
        /// A group row in a turn shown in two steps. It spaces as a call
        /// does, even against the next message.
        case turnGroup
        /// The end of a user's or notice message. What follows sits a
        /// message's gap below it, except a call continuing a run the
        /// message ended in, such as a system note between two calls.
        case userOrNotice(endsInRun: Bool)
        /// A message between agents or a move, in the agent's turn. It stands
        /// clear of text and one-line rows alike.
        case bubbleOrMove
        case other
    }

    /// Thinking, a skill body, a system note or a one-line note from another
    /// session draws as the same one-line disclosure as a call, so it joins
    /// the run rather than opening a wider gap in the middle of it. A message
    /// between agents draws as a bubble, sent through a call or not, and a move
    /// draws as a notice, so neither joins the run.
    static func kind(of block: ChatBlock) -> Kind {
        switch block {
        case .toolCall(let call): return call.deliveredSend != nil || call.directoryMove != nil ? .bubbleOrMove : .toolCall
        case .injected(.skill, _), .injected(.systemNote, _): return .toolCall
        case .injected(.sideSessionEvent(let event), _): return event.isFromSession ? .bubbleOrMove : .toolCall
        case .thinking: return .toolCall
        default: return .other
        }
    }

    /// Gap above each message in the list, in order.
    ///
    /// A run of calls continues across a message boundary wherever the last
    /// rendered block above it and the first rendered block below it are both
    /// calls — not only when a whole message is calls and nothing else, so a
    /// message that ends in a call after prose still tightens against a call
    /// that opens the next one.
    static func rowTopInsets(
        _ messages: [ChatMessage],
        hiddenToolUseIDs: Set<String> = [],
        dimensions: Dimensions
    ) -> [CGFloat] {
        var previous: Kind?
        return messages.map { message in
            guard let current = firstRenderedKind(message.blocks, hiddenToolUseIDs: hiddenToolUseIDs) else {
                return 0
            }
            defer { previous = lastRenderedKind(message.blocks, role: message.role, hiddenToolUseIDs: hiddenToolUseIDs) }
            return rowTopInset(previous: previous, current: current, role: message.role, dimensions: dimensions)
        }
    }

    /// Gap above one message row. `previous` is nil for the list's first row.
    static func rowTopInset(
        previous: Kind?, current: Kind, role: ChatMessage.Role = .assistant, dimensions: Dimensions
    ) -> CGFloat {
        guard let previous else { return dimensions.verticalPadding }
        if case .userOrNotice(let endsInRun) = previous {
            return endsInRun && isOneLine(current) ? dimensions.toolCallSpacing : dimensions.messageSpacing
        }
        if role != .assistant, !(isOneLine(previous) && isOneLine(current)) { return dimensions.messageSpacing }
        return blockTopInset(previous: previous, current: current, dimensions: dimensions)
    }

    /// Gap above the working or waiting indicator. The working one sits where
    /// the next call or group will, so what replaces it lands in place.
    static func indicatorTopInset(previous: Kind?, isWaitingOnSubagents: Bool, dimensions: Dimensions) -> CGFloat {
        if isWaitingOnSubagents, previous == .other || previous == .bubbleOrMove { return dimensions.workingIndicatorSpacing }
        return rowTopInset(previous: previous, current: .toolCall, dimensions: dimensions)
    }

    /// Gap above each block of a message, in order.
    ///
    /// A block the pending dock draws instead renders nothing here, so it
    /// takes no inset and does not count as the block above the next one.
    static func blockTopInsets(
        _ blocks: [ChatBlock],
        hiddenToolUseIDs: Set<String> = [],
        dimensions: Dimensions
    ) -> [CGFloat] {
        var previous: Kind?
        return blocks.map { block in
            guard isRendered(block, hiddenToolUseIDs: hiddenToolUseIDs) else { return 0 }
            let current = kind(of: block)
            defer { previous = current }
            return blockTopInset(previous: previous, current: current, dimensions: dimensions)
        }
    }

    /// Gap above one block. `previous` is nil for a message's first block.
    static func blockTopInset(previous: Kind?, current: Kind, dimensions: Dimensions) -> CGFloat {
        guard let previous else { return 0 }
        if isOneLine(previous), isOneLine(current) { return dimensions.toolCallSpacing }
        return previous == current ? dimensions.blockSpacing : dimensions.toolSectionSpacing
    }

    /// The last block a message actually draws, or nil when it draws none.
    static func lastRenderedKind(
        _ blocks: [ChatBlock],
        role: ChatMessage.Role = .assistant,
        hiddenToolUseIDs: Set<String> = []
    ) -> Kind? {
        guard let last = blocks.last(where: { isRendered($0, hiddenToolUseIDs: hiddenToolUseIDs) }).map(kind(of:)) else {
            return nil
        }
        return role == .assistant ? last : .userOrNotice(endsInRun: last == .toolCall)
    }

    /// The first block a message actually draws, or nil when it draws none.
    static func firstRenderedKind(
        _ blocks: [ChatBlock],
        hiddenToolUseIDs: Set<String> = []
    ) -> Kind? {
        blocks.first { isRendered($0, hiddenToolUseIDs: hiddenToolUseIDs) }.map(kind(of:))
    }

    /// Gap between two blocks inside one bubble, its "Show more" row included.
    static let bubbleBlockSpacing: CGFloat = Spacing.xs

    /// Gap between two blocks of a notice message, from `noticeBody`'s stack.
    static let noticeBlockSpacing: CGFloat = Spacing.xs

    /// Space a notice message pays above its first block and below its last.
    static let noticeVerticalPadding: CGFloat = Spacing.xxs

    /// Gap above one block, by the role of the message holding it. Only the
    /// assistant's blocks vary with what sits above them; the other two roles
    /// stack at a fixed spacing.
    static func blockTopInset(
        previous: Kind?,
        current: Kind,
        role: ChatMessage.Role,
        dimensions: Dimensions
    ) -> CGFloat {
        guard previous != nil else { return 0 }
        switch role {
        case .assistant:
            return blockTopInset(previous: previous, current: current, dimensions: dimensions)
        case .user:
            return bubbleBlockSpacing
        case .notice:
            return noticeBlockSpacing
        }
    }

    /// Gap above one block of parsed markdown, within the block list one
    /// `.markdown` block produces. Reproduces what `MarkdownView` puts
    /// between its own blocks, including the extra a non-initial heading
    /// takes.
    static func markdownBlockTopInset(
        _ block: MarkdownBlock,
        at index: Int,
        dimensions: Dimensions
    ) -> CGFloat {
        guard index > 0 else { return 0 }
        guard case .heading(let level, _) = block else { return dimensions.blockSpacing }
        return dimensions.blockSpacing + dimensions.headingTopSpacing(level: level)
    }

    private static func isOneLine(_ kind: Kind) -> Bool {
        kind == .toolCall || kind == .turnGroup
    }

    /// Whether a block draws anything.
    ///
    /// A call the pending dock has taken over draws nothing here, and real
    /// transcripts carry thinking blocks with no text — `ThinkingRow` renders
    /// nothing for those rather than an empty expander. Neither takes a gap
    /// nor counts as the block above the next one.
    nonisolated static func isRendered(_ block: ChatBlock, hiddenToolUseIDs: Set<String> = []) -> Bool {
        switch block {
        case .toolCall(let call): !hiddenToolUseIDs.contains(call.id)
        case .thinking(let text): !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default: true
        }
    }
}
