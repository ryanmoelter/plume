import Foundation

/// Turns the transcript's messages into the list's items.
///
/// One item per message would put a 2,000 pt reply beside a 23 pt notice, so
/// the list places pieces instead: one markdown block, one tool call, one
/// notice. Nothing the reader sees changes — `docs/chat-list.md` records why
/// the split exists.
///
/// Pure, so the whole model can be tested without a view.
enum ChatPieceSplitter {
    static func pieces(
        for messages: [ChatMessage],
        status: TaskStatus,
        hiddenToolUseIDs: Set<String>,
        expandedAgentMessages: Set<String> = [],
        expandedUserMessages: Set<String> = [],
        turns: ChatTurnCollapse.Plan = .empty,
        dimensions: Dimensions,
        parse: (String) -> [MarkdownBlock.Parsed] = MarkdownBlock.parseWithSources,
        memo: (any ChatPieceSplitMemo)? = nil
    ) -> [ChatPiece] {
        var result: [ChatPiece] = []
        let lastMessageID = messages.last?.id
        let attachesToLastMessage = messages.last?.role == .assistant
        // Nil until something has actually been drawn, so a message the dock
        // has emptied neither takes space nor spaces what follows it.
        var previousMessageKind: ChatBlockSpacing.Kind?
        var previousMessage: ChatMessage?
        let activity = Self.activity(for: status)
        let indicator = turns.suppressesWorkingIndicator ? nil : activity

        for message in messages {
            defer { previousMessage = message }
            let isLast = ChatScrollAnchor.isEligibleForLiveStatus(
                messageID: message.id,
                lastMessageID: lastMessageID
            )
            let messageHiddenToolUseIDs = isLast ? hiddenToolUseIDs : []
            if let toggle = turns.toggle(before: message.id) {
                result.append(turnTogglePiece(toggle, previous: previousMessageKind, dimensions: dimensions))
                if let summary = ChatTurnSummaryPiece.piece(
                    after: toggle, key: toggle.turnKey, turnKey: toggle.turnKey, dimensions: dimensions
                ) {
                    result.append(summary)
                }
                previousMessageKind = .toolCall
            }
            let member = turns.member(message.id)
            // The working indicator attaches to the newest message, so that
            // message is built even with every block of its own hidden.
            if member?.isHidden == true, !(isLast && indicator != nil) { continue }
            let key = MessageSplitKey(
                message: message,
                needsInput: isLast && status.wantsAttention,
                activity: isLast ? activity : nil,
                drawsIndicator: isLast && indicator != nil,
                hiddenToolUseIDs: messageHiddenToolUseIDs,
                previousMessageKind: previousMessageKind,
                expandedAgentMessages: memo == nil
                    ? expandedAgentMessages
                    : Self.agentMessageKeys(of: message, in: expandedAgentMessages),
                isExpandedUserMessage: expandedUserMessages.contains(message.id),
                followsSlashCommand: previousMessage?.slashCommandText != nil,
                turnKey: member?.turnKey,
                hiddenBlocks: member?.hiddenBlocks ?? [],
                groups: member?.groups ?? [:],
                dimensions: dimensions
            )
            if let reused = memo?.split(for: key) {
                result += reused.pieces
                previousMessageKind = reused.previousMessageKind
                continue
            }
            let group = pieces(of: MessageContext(key), parse: parse)
            let finished = group.isEmpty ? [] : grouped(revealed(group, of: message), role: message.role)
            result += finished
            // The last *rendered* block, not the whole message: a message
            // ending in a call after prose still opens a run with whatever
            // follows it, and a message whose only call the dock has taken
            // over draws nothing here and must not count as either.
            if !group.isEmpty {
                previousMessageKind = key.endsInGroup ? .turnGroup : ChatBlockSpacing.lastRenderedKind(
                    key.shownBlocks,
                    role: message.role,
                    hiddenToolUseIDs: messageHiddenToolUseIDs
                ) ?? previousMessageKind
            }
            memo?.store(MessageSplit(pieces: finished, previousMessageKind: previousMessageKind), for: key)
        }

        if !attachesToLastMessage, let indicator {
            // The indicator stands in for the assistant message the turn
            // will become, so it takes that message's gap rather than
            // belonging to the user's bubble above.
            result.append(ChatPiece(
                id: Self.workingID,
                messageID: Self.workingID,
                role: .assistant,
                content: indicator,
                wash: .none,
                topInset: ChatBlockSpacing.indicatorTopInset(
                    previous: previousMessageKind,
                    isWaitingOnSubagents: indicator == .waitingOnSubagents,
                    dimensions: dimensions
                )
            ))
        }

        return result
    }

    /// Everything one message's finished pieces depend on, apart from what
    /// `parse` returns for its texts.
    struct MessageSplitKey: Equatable {
        let message: ChatMessage
        let needsInput: Bool
        /// The turn's activity, when the message is the newest one and the
        /// tab is active.
        let activity: ChatPiece.Content?
        /// Whether the working indicator closes the message. Not while the
        /// live turn's collapsed group stands in for it, though the message
        /// is still in flight.
        let drawsIndicator: Bool
        let hiddenToolUseIDs: Set<String>
        let previousMessageKind: ChatBlockSpacing.Kind?
        let expandedAgentMessages: Set<String>
        /// Whether the reader has unfolded this message, when it is the
        /// user's own and long enough to fold.
        let isExpandedUserMessage: Bool
        /// Whether the message above ran a slash command, whose expanded
        /// prompt this message may be.
        let followsSlashCommand: Bool
        /// The turn whose work this message is, if any.
        var turnKey: String?
        /// The blocks a collapsed turn leaves out of this message.
        var hiddenBlocks = IndexSet()
        /// The turn's group rows, by the block each opens before.
        var groups: [Int: ChatTurnCollapse.Group] = [:]
        let dimensions: Dimensions

        /// Whether a group row is the last thing the message draws.
        var endsInGroup: Bool {
            guard let last = groups.keys.max() else { return false }
            return !message.blocks.indices.contains {
                $0 >= last && !hiddenBlocks.contains($0) && ChatBlockSpacing.isRendered(message.blocks[$0])
            }
        }

        /// The message's blocks less those its collapsed turn hides.
        var shownBlocks: [ChatBlock] {
            hiddenBlocks.isEmpty
                ? message.blocks
                : message.blocks.enumerated().filter { !hiddenBlocks.contains($0.offset) }.map(\.element)
        }
    }

    /// One message's finished pieces, and the spacing kind it leaves for the
    /// message after it.
    struct MessageSplit {
        let pieces: [ChatPiece]
        let previousMessageKind: ChatBlockSpacing.Kind?
    }

    /// The expanded agent-message keys that belong to this message, so
    /// expanding one message's agent reply leaves every other key unchanged.
    private static func agentMessageKeys(of message: ChatMessage, in expanded: Set<String>) -> Set<String> {
        guard !expanded.isEmpty else { return [] }
        return Set(message.blocks.indices.lazy.map { "\(message.id)/\($0)" }.filter(expanded.contains))
    }

    private struct MessageContext {
        let message: ChatMessage
        let needsInput: Bool
        let activity: ChatPiece.Content?
        let drawsIndicator: Bool
        let hiddenToolUseIDs: Set<String>
        let previousMessageKind: ChatBlockSpacing.Kind?
        let expandedAgentMessages: Set<String>
        let isExpandedUserMessage: Bool
        let followsSlashCommand: Bool
        let turnKey: String?
        let hiddenBlocks: IndexSet
        let groups: [Int: ChatTurnCollapse.Group]
        let shownBlocks: [ChatBlock]
        let dimensions: Dimensions

        init(_ key: MessageSplitKey) {
            message = key.message
            needsInput = key.needsInput
            activity = key.activity
            drawsIndicator = key.drawsIndicator
            hiddenToolUseIDs = key.hiddenToolUseIDs
            previousMessageKind = key.previousMessageKind
            expandedAgentMessages = key.expandedAgentMessages
            isExpandedUserMessage = key.isExpandedUserMessage
            followsSlashCommand = key.followsSlashCommand
            turnKey = key.turnKey
            hiddenBlocks = key.hiddenBlocks
            groups = key.groups
            shownBlocks = key.shownBlocks
            dimensions = key.dimensions
        }

        /// An assistant message that needs input washes only its pending
        /// block (`ChatPieceSplitter.isPending`), so the text before it reads
        /// as the rest of the reply.
        var wash: ChatPiece.Wash {
            switch message.role {
            case .user: isInjectedOnly ? .none : .bubble
            case .assistant, .notice: .none
            }
        }

        /// A note from another session that rode in front of the user's
        /// message, which draws apart from the user's bubble.
        func isNote(_ block: ChatBlock) -> Bool {
            guard message.role == .user, case .injected(let kind, _) = block else { return false }
            return kind.isSideSessionEvent
        }

        /// An injected line is not the user speaking, so it skips the bubble
        /// and sits full-width like the transcript's own asides. Another
        /// agent's message is an exception: it is somebody speaking, and
        /// takes a bubble of its own. So is a slash command, which the user
        /// typed.
        var isInjectedOnly: Bool {
            !message.blocks.isEmpty && message.blocks.allSatisfy { block in
                if case .injected(let kind, _) = block {
                    return !kind.isAgentMessage && kind.slashCommandLine == nil
                }
                return false
            }
        }

        /// Every markdown block of the message, as one document. Nil when the
        /// message says nothing in markdown — a lone tool call has no prose
        /// to copy.
        var messageMarkdown: String? {
            let blocks = message.blocks.compactMap { block -> String? in
                guard let text = Self.prose(of: block) else { return nil }
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return blocks.isEmpty ? nil : blocks.joined(separator: "\n\n")
        }

        /// The markdown a block draws as prose: its own, or a slash command's
        /// line.
        static func prose(of block: ChatBlock) -> String? {
            switch block {
            case .markdown(let text): text
            case .injected(let kind, _): kind.slashCommandLine?.line
            default: nil
            }
        }

        /// An assistant message the turn can still add blocks to. A parked
        /// turn counts: answering the prompt resumes it.
        var isInFlight: Bool {
            message.role == .assistant && (activity == .working || needsInput || message.isLive)
        }

        /// The gap above the message's first piece, from what the previous
        /// message actually ended on and what this one actually opens with —
        /// not from whether either message is calls throughout.
        var leadingInset: CGFloat {
            let current = ChatBlockSpacing.firstRenderedKind(
                shownBlocks,
                hiddenToolUseIDs: hiddenToolUseIDs
            ) ?? .other
            return ChatBlockSpacing.rowTopInset(
                previous: previousMessageKind,
                current: current,
                role: message.role,
                dimensions: dimensions
            )
        }
    }

    private static func pieces(
        of context: MessageContext,
        parse: (String) -> [MarkdownBlock.Parsed]
    ) -> [ChatPiece] {
        let message = context.message
        var result: [ChatPiece] = []
        var previousBlockKind: ChatBlockSpacing.Kind?
        var previousWasNote = false
        var lastMarkdownPieceIndex: Int?

        for (blockIndex, block) in message.blocks.enumerated() {
            if let group = context.groups[blockIndex] {
                result.append(groupPiece(group, in: context, leading: result.isEmpty
                    ? ChatBlockSpacing.rowTopInset(previous: context.previousMessageKind, current: .toolCall, dimensions: context.dimensions)
                    : ChatBlockSpacing.blockTopInset(
                        previous: previousBlockKind, current: .toolCall, role: message.role, dimensions: context.dimensions
                    )))
                if let summary = ChatTurnSummaryPiece.piece(
                    after: group, key: group.id, turnKey: group.turnKey, messageID: message.id, dimensions: context.dimensions
                ) {
                    result.append(summary)
                }
                previousBlockKind = .turnGroup
                previousWasNote = false
            }
            // A block that draws nothing takes no item and does not space
            // what follows it — an empty lazy item is exactly the kind of
            // near-zero height the ceiling exists to keep away from.
            guard !context.hiddenBlocks.contains(blockIndex),
                  ChatBlockSpacing.isRendered(block, hiddenToolUseIDs: context.hiddenToolUseIDs)
            else { continue }
            let isNote = context.isNote(block)
            let leading = if result.isEmpty {
                context.leadingInset
            } else if previousWasNote != isNote {
                // The notes and the user's own words draw apart.
                ChatBlockSpacing.rowTopInset(
                    previous: previousBlockKind,
                    current: ChatBlockSpacing.kind(of: block),
                    role: message.role,
                    dimensions: context.dimensions
                )
            } else {
                ChatBlockSpacing.blockTopInset(
                    previous: previousBlockKind,
                    current: ChatBlockSpacing.kind(of: block),
                    role: message.role,
                    dimensions: context.dimensions
                )
            }
            previousWasNote = isNote
            var blockPieces = pieces(
                of: block,
                at: blockIndex,
                in: context,
                leading: leading,
                parse: parse
            )
            if message.role == .assistant, isPending(blockIndex, in: context) {
                for index in blockPieces.indices { blockPieces[index].wash = .attention }
            }
            result += blockPieces
            if MessageContext.prose(of: block) != nil, !blockPieces.isEmpty {
                lastMarkdownPieceIndex = result.count - 1
            }
            previousBlockKind = ChatBlockSpacing.kind(of: block)
        }

        if context.drawsIndicator, let activity = context.activity, message.role == .assistant {
            result.append(ChatPiece(
                id: Self.workingID,
                messageID: message.id,
                role: message.role,
                content: activity,
                wash: context.wash,
                topInset: ChatBlockSpacing.indicatorTopInset(
                    previous: result.isEmpty ? context.previousMessageKind : previousBlockKind,
                    isWaitingOnSubagents: activity == .waitingOnSubagents,
                    dimensions: context.dimensions
                )
            ))
        }

        // One footer for the whole reply, under the prose it copies rather than
        // under a tool call that followed it. Withheld while the turn is in
        // flight: each new markdown block would move it to another piece, and
        // both pieces would change height.
        if !context.isInFlight, let index = lastMarkdownPieceIndex, let whole = context.messageMarkdown {
            result[index].messageCopySource = whole
            result[index].timestamp = message.timestamp
        }

        if let turnKey = context.turnKey {
            for index in result.indices where !result[index].content.isActivityIndicator {
                result[index].turnKey = turnKey
            }
        }
        return folded(result, in: context)
    }

    /// The pieces a folded user message shows: its first lines, faded at the
    /// last of the text, and its images, so the reader can tell it has some.
    private static func foldedBody(_ pieces: [ChatPiece], lineCounts: [Int]) -> [ChatPiece] {
        let cut = UserMessageCollapse.cut(lineCounts: lineCounts)
        var tailLineLimit = cut.tailLineLimit
        var body = Array(pieces[..<cut.count])
        var trailingImages: [ChatPiece] = []
        func trimImages() {
            while let last = body.last, last.content.isImage { trailingImages.insert(body.removeLast(), at: 0) }
        }
        trimImages()
        if body.contains(where: { $0.id != body.last?.id && !$0.content.isImage }), body.last?.copySource?.hasPrefix("#") == true {
            body.removeLast()
            tailLineLimit = nil
            trimImages()
        }
        markCollapsedTail(&body, lineCounts: lineCounts, lineLimit: tailLineLimit)
        return body + trailingImages + pieces[cut.count...].filter(\.content.isImage)
    }

    /// Joins the images next to each other into one piece, under the first
    /// one's id.
    private static func groupingImages(in pieces: [ChatPiece], isFolded: Bool) -> [ChatPiece] {
        var result: [ChatPiece] = []
        for var piece in pieces {
            guard case .image(let image) = piece.content else {
                result.append(piece)
                continue
            }
            if let last = result.last, case .imageGroup(var group) = last.content {
                group.images.append(image)
                result[result.count - 1].content = .imageGroup(group)
            } else {
                piece.content = .imageGroup(ChatImageGroup(images: [image], isFolded: isFolded))
                result.append(piece)
            }
        }
        return result
    }

    /// The user's own message, cut to `UserMessageCollapse.lineLimit` lines
    /// behind a toggle row when it runs longer. The toggle row carries the
    /// footer in both states, so the copy button still copies every line and
    /// stays put as the message opens and closes.
    private static func folded(_ pieces: [ChatPiece], in context: MessageContext) -> [ChatPiece] {
        let message = context.message
        // A message carrying another agent's message folds that bubble on
        // its own terms.
        guard message.role == .user, context.wash == .bubble, !pieces.isEmpty,
              !pieces.contains(where: { $0.agentMessageKey != nil })
        else { return pieces }
        let width = context.dimensions.contentWidth
        let isExpanded = context.isExpandedUserMessage
        var body = groupingImages(in: pieces, isFolded: !isExpanded)
        let lineCounts = body.map { UserMessageCollapse.estimatedLines($0.copySource ?? "", width: width) }
        guard UserMessageCollapse.isCollapsible(lineCounts: lineCounts) else { return pieces }
        let footerIndex = body.lastIndex { $0.messageCopySource != nil }
        let copySource = footerIndex.flatMap { body[$0].messageCopySource }
        let timestamp = footerIndex.flatMap { body[$0].timestamp }
        if let footerIndex {
            body[footerIndex].messageCopySource = nil
            body[footerIndex].timestamp = nil
        }
        if !isExpanded {
            body = foldedBody(body, lineCounts: lineCounts)
        }
        var toggle = ChatPiece(
            id: userMessageToggleID(message.id),
            messageID: message.id,
            role: message.role,
            content: .userMessageToggle(isExpanded: isExpanded),
            wash: context.wash,
            topInset: ChatBlockSpacing.bubbleBlockSpacing
        )
        toggle.messageCopySource = copySource
        toggle.timestamp = timestamp
        toggle.turnKey = context.turnKey
        return body + [toggle]
    }

    private static func pieces(
        of block: ChatBlock,
        at blockIndex: Int,
        in context: MessageContext,
        leading: CGFloat,
        parse: (String) -> [MarkdownBlock.Parsed]
    ) -> [ChatPiece] {
        let message = context.message
        let base = "\(message.id)/\(blockIndex)"

        func single(_ content: ChatPiece.Content) -> [ChatPiece] {
            [ChatPiece(
                id: base,
                messageID: message.id,
                role: message.role,
                content: content,
                wash: context.wash,
                topInset: leading
            )]
        }

        switch block {
        case .markdown(let text):
            return markdownPieces(
                parse(text),
                idPrefix: base,
                messageID: message.id,
                role: message.role,
                wash: context.wash,
                leading: leading,
                dimensions: context.dimensions
            )
        case .thinking(let text):
            return single(.thinking(text))
        case .toolCall(let call):
            if let send = bubbleSend(call, at: blockIndex, in: context) {
                return sentMessagePieces(send, at: blockIndex, in: context, leading: leading, parse: parse)
            }
            if let move = call.directoryMove {
                return single(.notice(move.notice))
            }
            return single(.toolCall(call, isPending: isPending(blockIndex, in: context)))
        case .injected(let kind, let text):
            if let command = kind.slashCommandLine {
                var line = markdownPieces(
                    parse(command.line),
                    idPrefix: base,
                    messageID: message.id,
                    role: message.role,
                    wash: context.wash,
                    leading: leading,
                    dimensions: context.dimensions
                )
                if !line.isEmpty { line[0].accentedPrefix = command.nameLength }
                return line
            }
            if context.followsSlashCommand, Self.isCommandExpansion(kind), blockIndex == 0 {
                var prompt = single(.slashCommandPrompt(kind, text: text))
                prompt[0].topInset = context.dimensions.toolCallSpacing
                return prompt
            }
            guard let link = AgentPeerLink(receiving: kind) else {
                var row = single(.injected(kind, text: text))
                if context.isNote(block) { row[0].wash = .none }
                return row
            }
            return receivedMessagePieces(link, text: ChatBlockProse.receivedText(of: kind, text), at: blockIndex, in: context, leading: leading, parse: parse)
        case .notice(let notice):
            return single(.notice(notice))
        case .image(let image):
            return single(.image(image))
        }
    }

    /// Another agent's message: its bubble with the sender's row above or
    /// below it (`AgentPeerLink.sitsAbove`).
    private static func receivedMessagePieces(
        _ link: AgentPeerLink,
        text: String,
        at blockIndex: Int,
        in context: MessageContext,
        leading: CGFloat,
        parse: (String) -> [MarkdownBlock.Parsed]
    ) -> [ChatPiece] {
        let key = "\(context.message.id)/\(blockIndex)"
        let bubble = link.joinsMessage
            ? messageBubble(text, key: key, in: context, leading: link.sitsAbove ? 0 : leading, parse: parse)
            : []
        let rowFirst = link.sitsAbove || bubble.isEmpty
        var link = link
        link.joinsMessage = !bubble.isEmpty
        let row = ChatPiece(
            id: key,
            messageID: context.message.id,
            role: context.message.role,
            content: .agentPeer(link),
            wash: .none,
            topInset: rowFirst ? leading : 0
        )
        return rowFirst ? [row] + bubble : bubble + [row]
    }

    /// A message this agent sent: its bubble with the recipient's row above
    /// or below it (`AgentPeerLink.sitsAbove`). A run of messages to one
    /// recipient shares one row, before the first of them or after the last.
    private static func sentMessagePieces(
        _ send: AgentMessageSend,
        at blockIndex: Int,
        in context: MessageContext,
        leading: CGFloat,
        parse: (String) -> [MarkdownBlock.Parsed]
    ) -> [ChatPiece] {
        let message = context.message
        let link = AgentPeerLink(sending: send)
        var runStart = blockIndex
        while let previous = adjacentSend(to: runStart, step: -1, in: context), previous.send.sharesRecipient(with: send) {
            runStart = previous.index
        }
        let endsRun = adjacentSend(to: blockIndex, step: 1, in: context).map { !$0.send.sharesRecipient(with: send) } ?? true
        let rowFirst = link.sitsAbove && runStart == blockIndex
        let bubble = messageBubble(
            send.message,
            key: "\(message.id)/\(blockIndex)",
            in: context,
            leading: rowFirst ? 0 : leading,
            parse: parse
        )
        guard rowFirst || (!link.sitsAbove && endsRun) else { return bubble }
        // Named by the run's first send, so a send joining the run moves
        // the row rather than replacing it.
        let row = ChatPiece(
            id: recipientID("\(message.id)/\(runStart)"),
            messageID: message.id,
            role: message.role,
            content: .agentPeer(link),
            wash: .none,
            topInset: rowFirst ? leading : 0
        )
        return rowFirst ? [row] + bubble : bubble + [row]
    }

    /// The positional guess, for the TUI transport. Headless, a stalled call
    /// is named exactly and the dock draws it instead.
    private static func isPending(_ blockIndex: Int, in context: MessageContext) -> Bool {
        context.needsInput && blockIndex == context.message.blocks.count - 1
    }

    /// The send a call draws as a bubble: one delivered and not pending.
    private static func bubbleSend(_ call: ToolCall, at blockIndex: Int, in context: MessageContext) -> AgentMessageSend? {
        isPending(blockIndex, in: context) ? nil : call.deliveredSend
    }

    /// The nearest rendered block before or after `blockIndex`, when it is a
    /// send that draws as a bubble.
    private static func adjacentSend(
        to blockIndex: Int,
        step: Int,
        in context: MessageContext
    ) -> (index: Int, send: AgentMessageSend)? {
        let blocks = context.message.blocks
        var index = blockIndex + step
        while blocks.indices.contains(index) {
            let block = blocks[index]
            if ChatBlockSpacing.isRendered(block, hiddenToolUseIDs: context.hiddenToolUseIDs) {
                guard case .toolCall(let call) = block, let send = bubbleSend(call, at: index, in: context) else { return nil }
                return (index, send)
            }
            index += step
        }
        return nil
    }

    /// A message between agents as a bubble of markdown pieces. One longer
    /// than `AgentMessageCollapse` allows collapses behind a toggle row, and
    /// every piece then carries `key`.
    private static func messageBubble(
        _ markdown: String,
        key: String,
        in context: MessageContext,
        leading: CGFloat,
        parse: (String) -> [MarkdownBlock.Parsed]
    ) -> [ChatPiece] {
        let message = context.message
        var body = markdownPieces(
            parse(markdown),
            idPrefix: key,
            messageID: message.id,
            role: message.role,
            wash: .agentBubble,
            leading: leading,
            dimensions: context.dimensions
        )
        if !body.isEmpty { body[0].startsWashGroup = true }
        let width = context.dimensions.contentWidth
        let lineCounts = body.map { AgentMessageCollapse.estimatedLines($0.copySource ?? "", width: width) }
        guard !body.isEmpty, AgentMessageCollapse.isCollapsible(lineCounts: lineCounts) else { return body }
        let isExpanded = context.expandedAgentMessages.contains(key)
        if !isExpanded {
            let cut = AgentMessageCollapse.cut(lineCounts: lineCounts)
            body.removeSubrange(cut.count...)
            var tailLineLimit = cut.tailLineLimit
            if body.count > 1, body[body.count - 1].copySource?.hasPrefix("#") == true {
                body.removeLast()
                tailLineLimit = nil
            }
            markCollapsedTail(&body, lineCounts: lineCounts, lineLimit: tailLineLimit)
        }
        let toggle = ChatPiece(
            id: agentMessageToggleID(key),
            messageID: message.id,
            role: message.role,
            content: .agentMessageToggle(isExpanded: isExpanded),
            wash: .agentBubble,
            topInset: ChatBlockSpacing.bubbleBlockSpacing
        )
        return (body + [toggle]).map { piece in
            var piece = piece
            piece.agentMessageKey = key
            return piece
        }
    }

    /// One `.markdown` block's parsed blocks, each its own piece, oversized
    /// ones split further.
    private static func markdownPieces(
        _ parsed: [MarkdownBlock.Parsed],
        idPrefix: String,
        messageID: String,
        role: ChatMessage.Role,
        wash: ChatPiece.Wash,
        leading: CGFloat,
        dimensions: Dimensions
    ) -> [ChatPiece] {
        var result: [ChatPiece] = []
        for (index, entry) in parsed.enumerated() {
            let block = entry.block
            let blockLeading = index == 0
                ? leading
                : ChatBlockSpacing.markdownBlockTopInset(block, at: index, dimensions: dimensions)
            let segments = segments(of: block, at: index, dimensions: dimensions)
            for (segmentIndex, segment) in segments.enumerated() {
                result.append(ChatPiece(
                    id: segments.count == 1
                        ? "\(idPrefix)/\(index)"
                        : "\(idPrefix)/\(index)/\(segmentIndex)",
                    messageID: messageID,
                    role: role,
                    content: segment.content,
                    wash: wash,
                    topInset: segmentIndex == 0 ? blockLeading : segment.joinInset,
                    // A whole block copies the lines it was parsed from; a
                    // segment has no lines of its own, so it is written back.
                    copySource: segments.count == 1
                        ? entry.source
                        : MarkdownSource.markdown(of: segment.content).map(ReferenceChipText.restoringCanonical(in:))
                ))
            }
        }
        return result
    }

    private struct Segmented {
        let content: ChatPiece.Content
        /// The gap above this segment when it follows another segment of the
        /// same block.
        let joinInset: CGFloat
    }

    private static func segments(
        of block: MarkdownBlock,
        at index: Int,
        dimensions: Dimensions
    ) -> [Segmented] {
        switch block {
        // A code block is never split, so the reader keeps one continuous
        // block to scroll.
        case .codeBlock(let language, let code):
            return [Segmented(
                content: .codeSegment(CodeSegment(
                    language: language,
                    code: code,
                    isMermaid: MermaidDocument.isMermaidFence(language: language)
                )),
                joinInset: 0
            )]

        case .list(let items):
            // One piece per item, however short. A list item is already a
            // unit with a gap above it, so the seam is free, and one item per
            // piece is the most even height spread the list can offer. Each
            // item carries its own depth and number, so a piece of one needs
            // nothing from the items it was cut away from.
            guard items.count > 1 else {
                return [Segmented(content: .listSegment(ListSegment(items: items)), joinInset: 0)]
            }
            return items.enumerated().map { position, item in
                Segmented(
                    content: .listSegment(ListSegment(
                        items: [item],
                        position: place(position, of: items.count)
                    )),
                    joinInset: dimensions.listItemSpacing
                )
            }

        // Prose takes one piece per paragraph, however short: the seam is a
        // gap the source already has, so it costs the reader nothing, and an
        // even spread of heights is the whole point — the estimator's error
        // comes from the variance within the realized set, not from how many
        // items there are.
        case .quote(let text, _):
            let parts = ChatPieceMetrics.proseParagraphs(text)
            guard parts.count > 1 else { break }
            return parts.enumerated().map { position, part in
                // The gap is drawn inside the bar, so a split quote reads as
                // one. The list must not also pay it above the piece.
                Segmented(
                    content: .markdown(.quote(part, continues: position > 0), index: index),
                    joinInset: 0
                )
            }

        case .paragraph(let text):
            let parts = ChatPieceMetrics.proseParagraphs(text)
            guard parts.count > 1 else { break }
            return parts.map { part in
                Segmented(
                    content: .markdown(.paragraph(part), index: index),
                    joinInset: dimensions.blockSpacing
                )
            }

        default:
            break
        }
        // A table's columns would size independently either side of a join,
        // and a heading is never long enough to be worth one.
        return [Segmented(content: .markdown(block, index: index), joinInset: 0)]
    }

    /// What Claude Code writes as the line after a slash command: the
    /// command's prompt, or the body of the skill it ran.
    private static func isCommandExpansion(_ kind: InjectedContent) -> Bool {
        switch kind {
        case .skill, .systemNote: true
        default: false
        }
    }

    /// The row closing a collapsible agent message, under either label, so
    /// the list keeps one row and moves it rather than swapping two.
    static func agentMessageToggleID(_ key: String) -> String { "\(key)/toggle" }

    /// A run of a turn's work, spaced like the tool rows it folds.
    private static func groupPiece(_ group: ChatTurnCollapse.Group, in context: MessageContext, leading: CGFloat) -> ChatPiece {
        ChatPiece(
            id: group.id,
            messageID: context.message.id,
            role: context.message.role,
            content: .turnGroup(group),
            wash: .none,
            topInset: leading
        )
    }

    /// Fades out the last of `body`, which a fold cut short of `lineCounts`.
    private static func markCollapsedTail(_ body: inout [ChatPiece], lineCounts: [Int], lineLimit: Int?) {
        let last = body.count - 1
        let tails = ChatPiece.CollapsedTail.fade(
            upperLines: last > 0 ? lineCounts[last - 1] : nil,
            lastLines: lineLimit ?? lineCounts[last],
            lineLimit: lineLimit
        )
        for (index, tail) in zip(body.indices.suffix(tails.count), tails) {
            body[index].collapsedTail = tail
        }
    }

    /// The row closing a foldable user message. A block's pieces are named
    /// by its index, so `toggle` never meets one of them.
    static func userMessageToggleID(_ messageID: String) -> String { "\(messageID)/toggle" }

    /// The row opening a turn. It stands apart from the user's
    /// message above and spaces what follows it like a tool row, so the
    /// turn's calls pack under it when it opens.
    private static func turnTogglePiece(
        _ toggle: ChatTurnCollapse.Toggle,
        previous: ChatBlockSpacing.Kind?,
        dimensions: Dimensions
    ) -> ChatPiece {
        let id = ChatTurnCollapse.toggleID(toggle.turnKey)
        var piece = ChatPiece(
            id: id,
            messageID: id,
            role: .assistant,
            content: .turnToggle(toggle),
            wash: .none,
            topInset: ChatBlockSpacing.rowTopInset(previous: previous, current: .toolCall, dimensions: dimensions)
        )
        piece.turnKey = toggle.turnKey
        return piece
    }

    /// The recipient row closing a run of messages sent to one agent, named
    /// by the run's first message.
    static func recipientID(_ key: String) -> String { "\(key)/recipient" }

    /// One id for the working indicator wherever it sits, so the row that
    /// draws it survives the reply arriving below the prompt and its
    /// ellipsis keeps pulsing instead of restarting.
    static let workingID = "working"

    private static func activity(for status: TaskStatus) -> ChatPiece.Content? {
        switch status {
        case .working: .working
        case .waitingOnSubagents: .waitingOnSubagents
        default: nil
        }
    }

    /// Lays an assistant message's pieces end to end along its reveal, marks
    /// them live while the stream is writing the message, and measures every
    /// message's pieces for selection.
    private static func revealed(_ pieces: [ChatPiece], of message: ChatMessage) -> [ChatPiece] {
        var offset = 0
        return pieces.map { piece in
            var piece = piece
            piece.isLive = message.isLive
            guard !piece.content.isActivityIndicator else { return piece }
            piece.selectableLength = ChatReveal.length(of: piece.content)
            guard message.role == .assistant else { return piece }
            // A live group stands in for the working indicator, which shows
            // without waiting for the reveal. A settled one does the same, so
            // settling while the text above still reveals doesn't hide it.
            piece.isOutsideReveal = switch piece.content {
            case .turnGroup, .turnSummary: true
            default: false
            }
            guard !piece.isOutsideReveal else { return piece }
            piece.revealOffset = offset
            piece.revealLength = piece.selectableLength
            offset += piece.revealLength
            return piece
        }
    }

    /// Assigns each piece its place in its wash group — a run of pieces in
    /// one wash, so a bubble inside a reply joins up on its own — and the
    /// padding a notice message pays around its pieces.
    private static func grouped(_ pieces: [ChatPiece], role: ChatMessage.Role) -> [ChatPiece] {
        var result = pieces
        var start = result.startIndex
        while start < result.endIndex {
            var end = start + 1
            while end < result.endIndex, result[end].wash == result[start].wash, !result[end].startsWashGroup { end += 1 }
            for index in start..<end {
                result[index].segment = place(index - start, of: end - start)
            }
            start = end
        }
        if role == .notice, !result.isEmpty {
            result[0].topInset += ChatBlockSpacing.noticeVerticalPadding
            result[result.count - 1].bottomInset = ChatBlockSpacing.noticeVerticalPadding
        }
        return result
    }

    private static func place(_ index: Int, of count: Int) -> ChatPiece.Segment {
        if count <= 1 { return .single }
        if index == 0 { return .first }
        return index == count - 1 ? .last : .middle
    }
}

/// Reuses a message's finished pieces across builds. A conformer answers
/// `split(for:)` only when what `parse` would return for the message's texts
/// is unchanged too, since the key does not cover it.
protocol ChatPieceSplitMemo: AnyObject {
    func split(for key: ChatPieceSplitter.MessageSplitKey) -> ChatPieceSplitter.MessageSplit?
    /// Called for every message `split(for:)` declined, after its pieces are
    /// built, including one that drew nothing.
    func store(_ split: ChatPieceSplitter.MessageSplit, for key: ChatPieceSplitter.MessageSplitKey)
}
