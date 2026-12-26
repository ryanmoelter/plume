import Foundation

/// One item of the chat list.
///
/// A piece is the smallest unit the list can place on its own: one markdown
/// block, one thinking row, one tool call, one notice, the working indicator. Splitting messages this way is what keeps a single
/// item from towering over its neighbors — see `docs/chat-list.md` for why
/// that matters and `ChatPieceSplitter` for how it is done.
struct ChatPiece: Identifiable, Equatable {
    /// Deterministic from the message id and the block's original index, so a
    /// re-parse or a tool result landing keeps a row's view state alive.
    ///
    /// Unique across kinds by the depth of the path rather than by naming the
    /// kind: `<message>/<block>` for a whole block, one component deeper for a
    /// markdown block within it, one deeper again for a segment of a split
    /// one. Every component is an `Int`, so no shorter path can collide with a
    /// longer one — except a collapsible agent message's
    /// `<message>/<block>/toggle`, a sent message's
    /// `<message>/<block>/recipient`, a group
    /// `<message>/<block>/group` and a turn's `<message>/turn`, whose last
    /// components no index can equal. A duplicate here is a hang rather than
    /// a visible glitch, so `ChatPieceSplitterTests` asserts it.
    var id: String
    var messageID: String
    var role: ChatMessage.Role
    var content: Content
    var wash: Wash
    /// Where this piece sits in its message's wash group.
    var segment: Segment = .single
    /// Opens a new wash group even when the piece before it has the same
    /// wash, so back-to-back bubbles stay separate.
    var startsWashGroup = false
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    /// Whether the stream is still writing this piece's message.
    var isLive = false
    /// Where this piece starts along its message's reveal, in the UTF-16
    /// units `Text.Layout` counts. Zero outside an assistant message.
    var revealOffset = 0
    var revealLength = 0
    /// A group row and its bullets, which show without waiting for their
    /// message's reveal and hold no place along it.
    var isOutsideReveal = false
    /// How much of the piece the transcript's selection can cover, in every
    /// role, where `revealLength` counts only what the reveal animates.
    var selectableLength = 0
    /// The markdown this piece's own copy button yields — the lines it was
    /// parsed from where the splitter kept them, written back from the block
    /// otherwise. Nil for a piece that is not markdown at all.
    var copySource: String?
    /// The markdown of every block in this piece's message, set only on the
    /// message's last markdown piece, or a folded user message's toggle row,
    /// so one footer copies the whole message.
    var messageCopySource: String?
    /// When the message was sent, shown beside the copy button in the footer.
    /// Set on the same piece as `messageCopySource`, and nil where the
    /// transcript recorded no time.
    var timestamp: Date?
    /// Set on every piece of another agent's message: the key its collapsed
    /// or expanded state is kept under, shared by all of the message's pieces.
    var agentMessageKey: String?
    /// Set on the last piece a collapsed agent or user message shows.
    var collapsedTail: CollapsedTail?
    /// Set on every piece of a turn's work and on its toggle row: the key
    /// `ChatTurnCollapse` keeps the turn's state under.
    var turnKey: String?
    /// How many leading characters draw in the accent color: a slash
    /// command's name.
    var accentedPrefix = 0

    /// The end of a folded message: faded out toward the "Show more" row,
    /// and clipped where one piece alone runs past the budget.
    struct CollapsedTail: Equatable {
        var lineLimit: Int?
        var part: Part = .whole

        /// Where a piece sits in the fade, which spans about `fadeLines`.
        enum Part: Equatable {
            case whole
            /// The piece above a last piece too short to carry the fade,
            /// where the fade starts.
            case upper
            /// A last piece too short to carry the fade, where it ends.
            case lower
        }

        static let fadeLines = 2

        /// The tails of a folded message's last one or two pieces, top to
        /// bottom, for a last piece of `lastLines` under one of `upperLines`,
        /// nil when nothing is above it. The fade splits only across two
        /// pieces of text: an image has no lines, and fading one over its
        /// whole height would all but hide it.
        static func fade(upperLines: Int?, lastLines: Int, lineLimit: Int?) -> [CollapsedTail] {
            guard let upperLines, upperLines > 0, (1..<fadeLines).contains(lastLines) else {
                return [CollapsedTail(lineLimit: lineLimit)]
            }
            return [CollapsedTail(part: .upper), CollapsedTail(lineLimit: lineLimit, part: .lower)]
        }
    }

    enum Content: Equatable {
        case markdown(MarkdownBlock, index: Int)
        case codeSegment(CodeSegment)
        case listSegment(ListSegment)
        case thinking(String)
        case toolCall(ToolCall, isPending: Bool)
        case injected(InjectedContent, text: String)
        /// The prompt a slash command expanded into, behind a disclosure
        /// under the command.
        case slashCommandPrompt(InjectedContent, text: String)
        /// The other agent in a message between agents: the sender above
        /// the bubble, or the recipient below it.
        case agentPeer(AgentPeerLink)
        /// "Show more" or "Hide message", closing a collapsible agent message.
        case agentMessageToggle(isExpanded: Bool)
        /// "Show more" or "Hide message", closing the user's own long message.
        case userMessageToggle(isExpanded: Bool)
        /// The row opening a stopped turn whose work it folds, "Worked for
        /// 1m 34s".
        case turnToggle(ChatTurnCollapse.Toggle)
        /// A run of a turn's work between the text it shows in two steps,
        /// folded behind one row.
        case turnGroup(ChatTurnCollapse.Group)
        /// The turn summary's bullets under a collapsed turn's toggle row.
        case turnSummary([String])
        case notice(ChatNotice)
        case image(ChatImage)
        case imageGroup(ChatImageGroup)
        case working
        case waitingOnSubagents

        /// The row standing in for a turn's activity rather than for anything
        /// the transcript holds.
        var isActivityIndicator: Bool {
            self == .working || self == .waitingOnSubagents
        }

        /// A turn's row or a group's, which the work it covers folds into.
        var isFoldSummary: Bool {
            switch self {
            case .turnToggle, .turnGroup: true
            default: false
            }
        }

        /// Whether the message this row toggles is open, nil for any other row.
        var isExpandedMessage: Bool? {
            switch self {
            case .agentMessageToggle(let isExpanded), .userMessageToggle(let isExpanded): isExpanded
            default: nil
            }
        }

        var isImage: Bool {
            switch self {
            case .image, .imageGroup: true
            default: false
            }
        }

        var isExpandedFoldSummary: Bool {
            switch self {
            case .turnToggle(let toggle): toggle.isExpanded
            case .turnGroup(let group): group.isExpanded
            default: false
            }
        }
    }

    /// The background a message's pieces share, drawn per piece with only the
    /// corners and edges that piece owns.
    enum Wash: Equatable {
        case none
        /// The user's bubble.
        case bubble
        /// Another agent's message, in the user's bubble but on the opposite
        /// side, since it arrived rather than being sent.
        case agentBubble
        /// The needs-input treatment on the newest assistant message.
        case attention

        /// Whether the wash is a message bubble, which hugs its text and sits
        /// against one edge of the column.
        var isBubble: Bool { self == .bubble || self == .agentBubble }
    }

    nonisolated enum Segment: Equatable {
        case single
        case first
        case middle
        case last

        var isFirst: Bool { self == .single || self == .first }
        var isLast: Bool { self == .single || self == .last }
    }

    /// An agent's voice earns the serif — this session's or another agent's;
    /// the user's own words and a tool's output stay in the system face.
    var isAgentVoice: Bool { role == .assistant || wash == .agentBubble }

    /// A short name for the kind of content, for the stats probe's log.
    var kindName: String {
        switch content {
        case .markdown(let block, _): "markdown.\(block.kindName)"
        case .codeSegment: "code"
        case .listSegment: "list"
        case .thinking: "thinking"
        case .toolCall: "toolCall"
        case .injected: "injected"
        case .slashCommandPrompt: "slashCommandPrompt"
        case .agentPeer: "agentPeer"
        case .agentMessageToggle: "agentMessageToggle"
        case .userMessageToggle: "userMessageToggle"
        case .turnToggle: "turnToggle"
        case .turnGroup: "turnGroup"
        case .turnSummary: "turnSummary"
        case .notice: "notice"
        case .image: "image"
        case .imageGroup: "imageGroup"
        case .working: "working"
        case .waitingOnSubagents: "waitingOnSubagents"
        }
    }

    /// A piece whose wash continues into its neighbours. The gap above it is
    /// painted inside that wash, so the joined shape has no break in it.
    var isJoined: Bool { wash != .none && segment != .single }

    /// Whether the list applies this piece's top inset outside its wash.
    var paysInsetOutside: Bool { !isJoined || segment == .first }

    /// The markdown this piece offers to copy on its own.
    ///
    /// A table only. Every other block is either prose the reader can select,
    /// or a code block that carries `CodeBlockCopyButton` already — a button
    /// on each of them would put one on every paragraph of every reply.
    var tableCopySource: String? {
        guard case .markdown(.table, _) = content else { return nil }
        return copySource
    }

    /// Whether this piece offers the whole message's markdown. Never while
    /// the turn is still writing it, when the source is still growing.
    var offersMessageCopy: Bool { messageCopySource != nil && !isLive }
}

/// One fenced code block, always whole: a long one is bounded and scrolls
/// inside itself rather than being split across pieces.
struct CodeSegment: Equatable {
    var language: String?
    var code: String
    var isMermaid: Bool = false
}

/// A slice of one list.
///
/// Each item carries its own depth and number, so a segment needs nothing
/// from the items above it to indent and number itself correctly.
struct ListSegment: Equatable {
    var items: [MarkdownBlock.ListItem]
    var position: ChatPiece.Segment = .single
}
