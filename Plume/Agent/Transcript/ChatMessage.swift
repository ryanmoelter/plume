import Foundation

/// One rendered chat message, folded from one or more consecutive transcript
/// lines of the same role.
nonisolated struct ChatMessage: Identifiable, Equatable {
    enum Role {
        case user
        case assistant
        /// A transcript aside — an error, a warning, a compaction boundary.
        /// Rendered full-width as the transcript's own voice, not anyone's
        /// message.
        case notice
    }

    let id: String
    let role: Role
    var blocks: [ChatBlock]
    let timestamp: Date?
    /// When the last row folded into an assistant message was written, or
    /// the stream finished writing a reply the transcript has yet to. A
    /// turn's duration ends here rather than at `timestamp`, the first row.
    var lastWrittenAt: Date?
    /// The API's `stop_reason` from the last row folded into an assistant
    /// message that carried one: `end_turn` once the agent paused, `tool_use`
    /// when it went on to call a tool.
    var stopReason: String?
    /// A final answer can stream before the server closes its turn.
    enum ReplyPhase: String {
        case commentary
        case finalAnswer = "final_answer"
    }
    var replyPhase: ReplyPhase?
    /// The last visible item of a turn the server closed, even if a tool never reported a result.
    var closesTurn = false
    /// Set while the stream is still writing this message.
    var isLive = false
    /// The uuid the host sent this line under, where the transcript wrote it
    /// under a uuid of its own: a message that joined a running turn.
    var sentID: String?
    /// Set only on an optimistic sent row: the reply streaming when it was
    /// sent, else the row it was sent after. `ChatStreamHandoff.merge` draws
    /// that reply above it while it streams.
    var followsMessageID: String?
    /// Set only on an optimistic sent row placed after a transcript row,
    /// rather than at the end. `ChatTurnCollapse.sentRowOpens` has why.
    var isAnchored = false

    init(
        id: String,
        role: Role,
        blocks: [ChatBlock],
        timestamp: Date?,
        lastWrittenAt: Date? = nil,
        stopReason: String? = nil,
        isLive: Bool = false,
        sentID: String? = nil,
        followsMessageID: String? = nil,
        isAnchored: Bool = false
    ) {
        self.id = id
        self.role = role
        self.blocks = blocks
        self.timestamp = timestamp
        self.lastWrittenAt = lastWrittenAt
        self.stopReason = stopReason
        self.isLive = isLive
        self.sentID = sentID
        self.followsMessageID = followsMessageID
        self.isAnchored = isAnchored
    }
}

nonisolated extension ChatMessage {
    /// Whether the user sent this row, by the rule `ChatOutline` bookmarks
    /// prompts with. The user's role alone is not the test: a transcript
    /// records skill bodies, task notifications and system notes under it
    /// too.
    var isSentByUser: Bool {
        role == .user && blocks.contains { block in
            switch block {
            case .markdown, .image: true
            case .injected(let kind, _): kind.isSentByUser
            case .thinking, .toolCall, .notice: false
            }
        }
    }

    /// Whether the agent paused here, so any input after it opens a new turn.
    var endsTurn: Bool {
        role == .assistant && stopReason == "end_turn"
    }

    var isInterruption: Bool {
        role == .user && blocks.contains { block in
            if case .injected(.interrupted, _) = block { return true }
            return false
        }
    }
}

nonisolated enum ChatBlock: Equatable {
    case markdown(String)
    case thinking(String)
    case toolCall(ToolCall)
    /// Something Claude Code injected as a user line — a skill body, a slash
    /// command, shell output. Rendered as a compact marker with the text kept
    /// behind a disclosure rather than shown as the user's prose.
    case injected(InjectedContent, text: String)
    case notice(ChatNotice)
    case image(ChatImage)
}

nonisolated struct ToolCall: Identifiable, Equatable {
    let id: String
    let name: String
    let summary: ToolCallSummary
    let input: ToolCallInput
    /// Set for the two tools that talk to the user, which render as
    /// themselves instead of as JSON.
    var interactive: InteractiveToolPayload?
    var result: String?
    /// Whether the tool reported failure, from the result's `is_error`. A
    /// rejected permission prompt counts, so this is not only a nonzero exit.
    var didFail = false
    /// Images the tool returned — a screenshot tool returns exactly this.
    var resultImages: [ChatImage] = []
    var artifact: ArtifactToolCall?
    var sentFiles: SentUserFiles?
    /// Set on a `Workflow` call once its result names the run it launched.
    var workflowLaunch: WorkflowLaunch?
    var agentMessageSend: AgentMessageSend?
    /// Set once an `EnterWorktree` or `ExitWorktree` call succeeds, which
    /// then draws as a "Moved to" row.
    var directoryMove: DirectoryMove?
    /// Set with the result, from `AutoModeDenial`.
    var isBlockedByAutoMode = false
    /// When the transcript wrote the call.
    var calledAt: Date?
    /// When the transcript wrote the result. For a question or plan, that is
    /// when the user answered.
    var answeredAt: Date?

    /// A send that went through. Until its result arrives, or when it
    /// failed, the call draws as a plain tool row.
    var deliveredSend: AgentMessageSend? {
        didFail || result == nil ? nil : agentMessageSend
    }

    /// The claude.ai page an Artifact call worked on, to link from its row.
    var artifactURL: URL? {
        artifact?.url(result: result)
    }
}

/// How a tool call's input should render. Bash's full command renders as
/// shell code instead of raw JSON; everything else keeps the pretty-printed
/// JSON.
nonisolated enum ToolCallInput: Equatable {
    case code(language: String, text: String)
    case json(String)
    /// An `Edit` or `Write`, shown as the change it makes rather than as the
    /// strings that describe it.
    case diff(FileDiff)

    var isEmpty: Bool {
        switch self {
        case .code(_, let text): return text.isEmpty
        case .json(let text):
            // Pretty-printed, so an empty object carries whitespace.
            let compact = text.filter { !$0.isWhitespace }
            return compact.isEmpty || compact == "{}"
        case .diff(let diff): return diff.lines.isEmpty
        }
    }
}
