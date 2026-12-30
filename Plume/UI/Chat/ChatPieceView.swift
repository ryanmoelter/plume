import SwiftUI

/// One lazy item of the chat list, in the roadmap's two treatments: a quiet,
/// indented wash for the user, full-width prose for Claude.
///
/// A message's wash is drawn per piece, with only the corners and edges that
/// piece owns, so several pieces read as one bubble — see `ChatPieceSplitter`
/// for why a message is more than one item.
struct ChatPieceView: View, ThemedView {
    @Environment(\.theme) var theme

    let piece: ChatPiece
    var animatesHeight: Bool = false
    /// Set for a piece that has just arrived, so it grows into place and
    /// pushes the pieces below it down.
    var growsFromZero: Bool = false
    /// Set by the custom list, which eases the height itself: the piece
    /// draws at the state's `containerHeight` and reports its natural height
    /// through `onNaturalHeight`. Nil leaves the piece to animate its own.
    var containerState: ChatListItemState?
    var onNaturalHeight: ((CGFloat) -> Void)?
    /// Opens the plan panel from a plan row. Nil where there is no panel to
    /// open, as inside a subagent's own transcript, or where there is no
    /// plan to show.
    var onOpenPlan: (() -> Void)? = nil
    /// Collapses or expands the agent message keyed by the argument. Nil
    /// leaves every agent message as the splitter laid it out.
    var onToggleAgentMessage: ((String) -> Void)? = nil
    /// Folds or unfolds the user message whose id is the argument.
    var onToggleUserMessage: ((String) -> Void)? = nil
    /// Folds or unfolds the turn keyed by the argument, or the group whose
    /// piece id it is. Nil leaves every turn as the splitter laid it out.
    var onToggleTurn: ((String) -> Void)? = nil
    /// Set on a piece folding away, which draws all of its text: the fold
    /// moves its message's reveal back to what still shows.
    var showsWhole = false
    /// What the row this piece took over from read, for a turn's row to
    /// wipe from.
    var wipesFrom: String? = nil

    @State private var isHovered = false
    @Environment(\.chatRevealModel) private var revealModel
    @Environment(\.chatRepliesSentToParent) private var repliesSentToParent

    // One modifier chain for every wash, so a message gaining the
    // needs-input treatment changes values rather than structure. A `switch`
    // here would give the branches different identities, and every expanded
    // disclosure inside would collapse the moment the status changed.
    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.xxs) {
            if case .imageGroup = piece.content {
                // The fade's mask is as tall as the row ends up, which would
                // cut off images still shrinking to that height.
                content
            } else {
                content
                    .environment(\.chatReveal, piece.revealLength > 0 ? reveal : nil)
                    .revealGate(piece.revealLength == 0 ? reveal : nil)
                    .collapsedTail(piece.collapsedTail, isAgentVoice: piece.isAgentVoice)
            }
            footer
        }
            .environment(\.chatHugsContent, piece.wash.isBubble)
            .frame(maxWidth: fillsColumn ? .infinity : nil, alignment: .leading)
            .padding(.top, insideInset)
            .padding(.horizontal, washPadding)
            .padding(.top, piece.segment.isFirst ? washPadding : 0)
            .padding(.bottom, piece.segment.isLast ? washPadding : 0)
            // Inside the wash, and outside the vertical padding it pays.
            // The wash then sizes to the animated frame, so a joined segment
            // cannot open a seam against its neighbour, and neither the
            // padding nor the segment this piece turns out to be — both
            // change when a neighbour does — jumps on its own.
            .modifier(HeightSource(
                animation: heightAnimation,
                growsFromZero: growsFromZero,
                animatesHeight: animatesHeight,
                containerState: containerState,
                onNaturalHeight: onNaturalHeight
            ))
            .background(washFill, in: washShape)
            .overlay(alignment: .topTrailing) { copyButtons }
            .overlay {
                if piece.wash == .attention {
                    SegmentBorder(segment: piece.segment, radius: washRadius)
                        .stroke(attentionBorder, lineWidth: 1)
                }
            }
            // The wash sits directly on the blocks, and these frames only
            // position the result. Bounded text wraps and reports the width it
            // actually used, so the bubble hugs a short message and still
            // wraps a long one at reading measure. A message split across
            // several pieces takes the full column instead, so every segment
            // is the same width and the joined shape reads as one bubble.
            .frame(maxWidth: piece.wash.isBubble ? dimensions.contentWidth : nil, alignment: bubbleAlignment)
            .frame(maxWidth: .infinity, alignment: bubbleAlignment)
            // Outside both width frames, so the region tracked for the table
            // button encloses the button as well as the text. Hovering the
            // piece's own bounds loses the pointer on the way to a button
            // that hangs past a short line.
            .contentShape(.rect)
            .plumeHover { isHovered = $0 }
            .modifier(OptimisticRowRegistration(piece: piece))
    }

    /// The table's own source, on a table's piece. Hover-revealed, since a
    /// table has no end of its own to close the way a message does.
    @ViewBuilder
    private var copyButtons: some View {
        if let table = piece.tableCopySource {
            ChatCopyButton(markdown: table, isRevealed: isHovered, label: "Copy table as markdown")
                .padding(Spacing.xxs)
                // A hidden button still takes clicks, which would swallow a
                // tap on the text under it.
                .allowsHitTesting(isHovered)
        }
    }

    /// Closes a message with when it was sent and a button for its markdown.
    ///
    /// Laid out at the end of the message's last markdown piece rather than floating
    /// over it, so the button is always present and needs no hover to reach.
    ///
    /// It takes the same column as the blocks above it, so it starts at the
    /// prose's left edge — or, inside a bubble, at the message text's.
    @ViewBuilder
    private var footer: some View {
        if piece.offersMessageCopy, let message = piece.messageCopySource {
            HStack(spacing: Spacing.xxs) {
                ChatCopyButton(
                    markdown: message,
                    isRevealed: true,
                    label: "Copy message as markdown",
                    isFloating: false
                )
                MessageRedoButtons(messageID: piece.messageID, role: piece.role)
                if let timestamp = piece.timestamp {
                    Text(ChatTimestampFormat.string(for: timestamp, now: .now))
                        .font(typography.caption.font)
                        .emphasis(.subtle)
                        // A dated timestamp is long enough to wrap in a narrow
                        // column, and a two-line footer would change the
                        // piece's height (`docs/chat-list.md`).
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                if repliesSentToParent.contains(piece.messageID) {
                    SentToParentTag(messageID: piece.messageID)
                }
            }
            // The glyph sits centred in a circle wider than itself, so the
            // row starts that overhang early and the icon — not the circle —
            // lands on the column's edge.
            .padding(.leading, -CopyGlyph.inset)
            .listItemPadding(vertical: false)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch piece.content {
        case let .markdown(block, _):
            MarkdownBlockView(block: block, isAgentVoice: piece.isAgentVoice, accentedPrefix: piece.accentedPrefix)
        case let .codeSegment(segment):
            CodeSegmentView(segment: segment)
        case let .listSegment(segment):
            ListSegmentView(segment: segment, isAgentVoice: piece.isAgentVoice)
        case let .thinking(text):
            ThinkingRow(text: text, key: piece.id)
        case let .toolCall(call, isPending):
            ToolCallRow(call: call, isPending: isPending, onOpenPlan: onOpenPlan)
        case let .injected(kind, text):
            // A `!` command is shown in full rather than behind a marker's
            // disclosure — see `ShellCommandRow`.
            if kind.isShell, case let shell = ShellTranscript.parse(text), !shell.isEmpty {
                ShellCommandRow(shell: shell)
            } else if case let .sideSessionEvent(event) = kind {
                SideSessionEventRow(event: event)
            } else if kind == .limitContinue {
                LimitContinueRow(text: text, key: piece.id)
            } else {
                InjectedContentRow(kind: kind, text: text, key: piece.id)
            }
        case let .slashCommandPrompt(kind, text):
            SlashCommandPromptRow(kind: kind, text: text, key: piece.id)
        case let .agentPeer(link):
            AgentPeerRow(link: link)
        case let .agentMessageToggle(isExpanded):
            MessageToggleRow(
                isExpanded: isExpanded,
                key: piece.agentMessageKey ?? piece.id,
                showMoreID: AccessibilityID.agentMessageShowMore,
                hideID: AccessibilityID.agentMessageHide,
                toggle: agentMessageToggle
            )
        case let .userMessageToggle(isExpanded):
            MessageToggleRow(
                isExpanded: isExpanded,
                key: piece.messageID,
                showMoreID: AccessibilityID.userMessageShowMore,
                hideID: AccessibilityID.userMessageHide,
                toggle: userMessageToggle
            )
        case let .turnToggle(toggle):
            ChatTurnRow(
                label: toggle,
                key: piece.turnKey ?? piece.id,
                controlID: AccessibilityID.chatTurnToggle,
                help: ("Show this turn's work", "Hide this turn's work"),
                onToggle: turnToggle,
                wipesFrom: wipesFrom
            )
        case let .turnGroup(group):
            ChatTurnRow(
                label: group,
                key: group.id,
                controlID: AccessibilityID.chatTurnGroup,
                help: ("Show these steps", "Hide these steps"),
                onToggle: onToggleTurn.map { toggle in { toggle(group.id) } }
            )
        case let .turnSummary(bullets):
            ChatTurnSummaryRow(bullets: bullets, key: piece.turnKey ?? piece.id)
        case let .notice(notice):
            ChatNoticeRow(notice: notice)
        case let .image(image):
            ChatImageView(image: image)
        case let .imageGroup(group):
            ChatImageGroupView(
                group: group,
                pieceID: piece.id,
                containerState: containerState,
                verticalInset: verticalInset,
                onShowAll: userMessageToggle
            )
        case .working:
            ChatWorkingIndicator()
        case .waitingOnSubagents:
            ChatWorkingIndicator(isWaitingOnSubagents: true)
        }
    }

    /// Collapses or expands the agent message this piece belongs to. Nil
    /// for a piece of any other message, or where nothing can toggle it.
    private var agentMessageToggle: (() -> Void)? {
        guard let key = piece.agentMessageKey, let onToggleAgentMessage else { return nil }
        return { onToggleAgentMessage(key) }
    }

    private var userMessageToggle: (() -> Void)? {
        guard let onToggleUserMessage else { return nil }
        let messageID = piece.messageID
        return { onToggleUserMessage(messageID) }
    }

    private var turnToggle: (() -> Void)? {
        guard let key = piece.turnKey, let onToggleTurn else { return nil }
        return { onToggleTurn(key) }
    }

    /// Where this piece sits along its message's reveal. Nil for the
    /// working indicator, which is not part of the message.
    private var reveal: ChatRevealContext? {
        guard !showsWhole, piece.role == .assistant, !piece.content.isActivityIndicator,
              let messageReveal = revealModel?.reveal(for: piece.messageID) else { return nil }
        return ChatRevealContext(reveal: messageReveal, offset: piece.revealOffset)
    }

    /// Shorter for a piece the turn in flight is still changing: its height
    /// steps at every line wrap while the reveal draws, so a longer ease
    /// would trail the text.
    private var heightAnimation: Animation {
        .easeOut(duration: piece.isLive ? 0.12 : 0.2)
    }

    /// A bubble of several pieces takes the whole column so every segment is
    /// the same width; one that is a whole message on its own hugs its text.
    private var fillsColumn: Bool {
        piece.wash.isBubble && piece.segment != .single
    }

    /// The gap above a piece whose wash continues upwards, painted as wash so
    /// the joined shape has no break in it. The list pays the rest outside.
    private var insideInset: CGFloat {
        piece.paysInsetOutside ? 0 : piece.topInset
    }

    /// What the piece's height holds besides its content.
    private var verticalInset: CGFloat {
        insideInset + (piece.segment.isFirst ? washPadding : 0) + (piece.segment.isLast ? washPadding : 0)
    }

    private var washShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: piece.segment.isFirst ? washRadius : 0,
            bottomLeadingRadius: piece.segment.isLast ? washRadius : 0,
            bottomTrailingRadius: piece.segment.isLast ? washRadius : 0,
            topTrailingRadius: piece.segment.isFirst ? washRadius : 0
        )
    }

    private var washFill: Color {
        switch piece.wash {
        case .none: .clear
        case .bubble, .agentBubble: colors.surfaceTint
        case .attention: colors.attention.emphasized(.backgroundTint, in: colors)
        }
    }

    private var attentionBorder: Color {
        colors.attention.emphasized(.disabled, in: colors)
    }

    /// The user's own words sit against the trailing edge; everything else,
    /// another agent's message included, reads from the leading edge.
    private var bubbleAlignment: Alignment {
        piece.wash == .bubble ? .trailing : .leading
    }

    private var washPadding: CGFloat { piece.wash == .none ? 0 : Spacing.s }
    private var washRadius: CGFloat { CornerRadius.large }
}

/// Where a piece's height comes from: its own ease, or the container's.
///
/// Both branches keep the same modifier count, so switching lists never
/// restructures the chain and remounts the content underneath it.
private struct HeightSource: ViewModifier {
    let animation: Animation
    let growsFromZero: Bool
    let animatesHeight: Bool
    let containerState: ChatListItemState?
    let onNaturalHeight: ((CGFloat) -> Void)?

    func body(content: Content) -> some View {
        if let containerState, let onNaturalHeight {
            content.containerHeight(containerState, onMeasure: onNaturalHeight)
        } else {
            content.animatedHeight(
                animation,
                initialHeight: growsFromZero ? 0 : nil,
                enabled: animatesHeight
            )
        }
    }
}

/// The edges of a wash that one piece owns: both sides always, the top and
/// its corners only where the wash starts, the bottom only where it ends.
///
/// An open path rather than a rectangle, so a middle piece strokes its two
/// sides and draws nothing across the joins.
private nonisolated struct SegmentBorder: Shape {
    let segment: ChatPiece.Segment
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        // Inset by half the line width, matching `strokeBorder`, so the
        // stroke sits inside the wash rather than straddling its edge — but
        // only on the edges this segment owns, or the sides would stop half a
        // point short either side of every join and leave a break.
        let box = CGRect(
            x: rect.minX + 0.5,
            y: rect.minY + (segment.isFirst ? 0.5 : 0),
            width: rect.width - 1,
            height: rect.height
                - (segment.isFirst ? 0.5 : 0)
                - (segment.isLast ? 0.5 : 0)
        )
        let top = segment.isFirst ? radius : 0
        let bottom = segment.isLast ? radius : 0
        var path = Path()

        path.move(to: CGPoint(x: box.minX, y: box.maxY - bottom))
        path.addLine(to: CGPoint(x: box.minX, y: box.minY + top))
        if segment.isFirst {
            path.addArc(
                center: CGPoint(x: box.minX + radius, y: box.minY + radius),
                radius: radius,
                startAngle: .degrees(180),
                endAngle: .degrees(270),
                clockwise: false
            )
            path.addLine(to: CGPoint(x: box.maxX - radius, y: box.minY))
            path.addArc(
                center: CGPoint(x: box.maxX - radius, y: box.minY + radius),
                radius: radius,
                startAngle: .degrees(270),
                endAngle: .degrees(360),
                clockwise: false
            )
        } else {
            path.move(to: CGPoint(x: box.maxX, y: box.minY))
        }
        path.addLine(to: CGPoint(x: box.maxX, y: box.maxY - bottom))
        guard segment.isLast else { return path }

        path.addArc(
            center: CGPoint(x: box.maxX - radius, y: box.maxY - radius),
            radius: radius,
            startAngle: .degrees(0),
            endAngle: .degrees(90),
            clockwise: false
        )
        path.addLine(to: CGPoint(x: box.minX + radius, y: box.maxY))
        path.addArc(
            center: CGPoint(x: box.minX + radius, y: box.maxY - radius),
            radius: radius,
            startAngle: .degrees(90),
            endAngle: .degrees(180),
            clockwise: false
        )
        return path
    }
}

#Preview {
    let dimensions = Dimensions(bodySize: 13)
    let messages = [
        ChatMessage(id: "1", role: .user, blocks: [.markdown("Fix the build")], timestamp: nil),
        ChatMessage(
            id: "2",
            role: .user,
            blocks: [.markdown("A longer note that runs to several blocks.\n\nSo its bubble is drawn once per piece and has to join back up without a seam.")],
            timestamp: nil
        ),
        ChatMessage(id: "3", role: .assistant, blocks: [.markdown("Working on it.")], timestamp: nil),
        ChatMessage(
            id: "4",
            role: .assistant,
            blocks: [.markdown("Should I proceed?\n\nThe change touches three files.")],
            timestamp: nil
        )
    ]
    let pieces = ChatPieceSplitter.pieces(
        for: messages,
        status: .questionAsked,
        hiddenToolUseIDs: [],
        dimensions: dimensions
    )
    return VStack(alignment: .leading, spacing: 0) {
        ForEach(pieces) { piece in
            ChatPieceView(piece: piece)
                .listItemPadding(bleed: true, vertical: false)
                .padding(.top, piece.paysInsetOutside ? piece.topInset : 0)
                .padding(.bottom, piece.bottomInset)
        }
    }
    .padding()
    .frame(width: 560)
}

/// Names an optimistic row to the control server, once, on its first piece,
/// so a driver can watch a sent message appear and then give way to the
/// transcript's copy, which registers nothing.
private struct OptimisticRowRegistration: ViewModifier {
    let piece: ChatPiece

    func body(content: Content) -> some View {
        if OptimisticRow.isFirstPiece(piece) {
            content.plumeID(AccessibilityID.optimisticMessage, label: piece.messageID, value: piece.copySource)
        } else {
            content
        }
    }
}
