import Foundation

nonisolated struct Transcript: Equatable {
    var messages: [ChatMessage] = []
    var latestUsage: TranscriptUsage?
    var model: String?
    var effort: String?
    var gitBranch: String?
    var cwd: String?
    var sessionID: String?
    /// The most recently referenced plan file, from a `plan_mode` or
    /// `plan_mode_exit` attachment line. Latest wins: a session typically
    /// iterates on one plan, and the newest reference is what's current.
    /// Whether the file still exists is a filesystem question, not something
    /// this records — a path here does not imply the file is on disk.
    var planFilePath: String?
    /// The session's current permission mode, from the latest
    /// `permission-mode` line.
    var permissionMode: String?
    /// When the first line of the file was written, and when the last was.
    /// Both come from the lines' own `timestamp`, so they survive a relaunch
    /// and describe the conversation rather than the file — a copied or
    /// re-read transcript reports the same span.
    var startedAt: Date?
    var lastActivityAt: Date?
    /// The `stop_reason` of the most recent assistant turn to carry one, or
    /// nil once a new prompt opens another turn. `end_turn` means the model
    /// finished speaking; `tool_use` means it stopped to call a tool and the
    /// turn continues.
    var lastStopReason: String?
    /// Whether the current turn's latest tool call is an accepted
    /// `SubagentHandback`, which is how a subagent delivers its final report.
    /// A nested subagent's completion is recorded only in its parent
    /// subagent's file, so this is the one signal its own transcript carries.
    var handedBack = false
    /// The uuids of transcript rows with more than one real child — a
    /// deliberate edit or retry rather than the single, linear continuation
    /// most rows have. Keyed by the parent row's own uuid.
    var forkPoints: Set<String> = []
    /// Every rendered message on every branch a fork point left behind, in
    /// file order. Keyed by the rendered message the fork hangs below — the
    /// fork's parent row, or its nearest rendered ancestor, since a reply
    /// renders under its API id and tool-result rows render nothing. The
    /// branch that reaches the file's last row is the live one: it alone
    /// makes up `messages`, and is not included here.
    var abandonedBranches: [String: [ChatMessage]] = [:]
    /// Each row's `parentUuid`, for every row the file names — including the
    /// ones no rendered message came from. A fork cuts at the target's parent
    /// rather than the target, so the redo action reads it from here.
    var parentByMessageID: [String: String] = [:]
    /// The newest rendered message holding an API message's text, for each
    /// API message whose text renders under another id: folded into an
    /// earlier reply, or split from its own first rows.
    var messageIDByReplyID: [String: String] = [:]

    /// Whether `messageID` is a row where the conversation forked.
    func isForkPoint(messageID: String) -> Bool {
        forkPoints.contains(messageID)
    }

    /// This transcript as it reads after a rewind that cut before
    /// `messageID`: everything from that message on is dropped.
    ///
    /// Unchanged once `messageID` is off the live branch, which is what the
    /// next turn does by appending under the rewind's tip — so a stale cut
    /// stops applying on its own.
    func rolledBack(before messageID: String) -> Transcript {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return self }
        var copy = self
        copy.messages = Array(messages[..<index])
        return copy
    }
}

/// Parses a Claude Code transcript JSONL into a `Transcript` of render-ready
/// `ChatMessage`s. Pure — no file I/O, no SwiftData.
nonisolated enum TranscriptParser {
    /// Where a pending tool call's block currently lives, so a later
    /// `tool_result` line can patch it in place.
    private enum ToolCallLocation {
        case pendingAssistant(blockIndex: Int)
        case flushedMessage(messageIndex: Int, blockIndex: Int)
    }

    /// One line's contribution to the branch tree: the entries needed to
    /// tell a genuine fork (a deliberate edit or retry) from the ordinary
    /// case of a row having exactly one child.
    private struct BranchChild {
        let uuid: String
        let type: String
        let isApiErrorMessage: Bool
        let apiMessageID: String?
        /// Nil unless the row is a user row made up only of tool results.
        let toolResultIDs: [String]?
    }

    /// A subagent's own transcript file marks every line `isSidechain`, so
    /// parsing one needs `includeSidechain` or it yields nothing at all.
    static func parse(_ data: Data, includeSidechain: Bool = false) -> Transcript {
        parse(entries: decodedEntries(in: data), includeSidechain: includeSidechain)
    }

    /// Every line of `data` that decodes, in file order. Lazy, so `parse`
    /// never holds a whole file decoded at once.
    static func decodedEntries(in data: Data) -> some Sequence<TranscriptEntry> {
        let decoder = JSONDecoder()
        return data.split(separator: UInt8(ascii: "\n")).lazy.compactMap { line in
            try? decoder.decode(TranscriptEntry.self, from: Data(line))
        }
    }

    static func parse(entries: some Sequence<TranscriptEntry>, includeSidechain: Bool = false) -> Transcript {
        var state = State(includeSidechain: includeSidechain)
        for entry in entries { state.consume(entry) }
        return state.finished()
    }

    /// A parse fed one line at a time, so a transcript that only grew needs
    /// only its new lines decoded. `finished()` reads the transcript so far
    /// without ending the parse.
    nonisolated struct State: Sendable {
        let includeSidechain: Bool
        private var transcript = Transcript()

        // A pending, still-open run of assistant lines, folded into one
        // message once a non-assistant line breaks the run.
        private var pendingAssistantBlocks: [ChatBlock] = []
        private var pendingAssistantID: String?
        private var pendingAssistantTimestamp: Date?
        private var pendingAssistantLastWrittenAt: Date?
        private var pendingAssistantStopReason: String?
        private var pendingTextReplyIDs: [String] = []

        private var pendingToolCalls: [String: ToolCallLocation] = [:]
        private var assistantIDs: Set<String> = []

        // The tree: every row keyed by uuid, deduped (first occurrence
        // wins), plus which rows became which rendered message. Built
        // alongside the render pass rather than in a second pass over the
        // file — resolving forks afterward only walks this in-memory data.
        private var seenUUIDs = Set<String>()
        private var childrenByParent: [String: [BranchChild]] = [:]
        // Every child, attachments included. Fork detection has to skip
        // attachments, but collecting a branch cannot: attachments chain, so
        // a branch that runs through one loses every row below it otherwise.
        private var allChildrenByParent: [String: [String]] = [:]
        private var messageIndexByUUID: [String: Int] = [:]
        private var parentByUUID: [String: String] = [:]
        // Where a compaction restarted the chain with a null `parentUuid`.
        // Only the live walk follows these: without them nothing before the
        // latest compaction reads as live.
        private var logicalParentByUUID: [String: String] = [:]
        private var apiMessageIDByUUID: [String: String] = [:]
        private var toolUseIDsByAPIMessageID: [String: Set<String>] = [:]
        // The file's last message row — Claude Code only ever appends to the
        // branch it is currently on, so this row is the tip of the surviving
        // path. Bookkeeping rows such as `progress` can hang off the chain as
        // side leaves, and one of those as the tip would read the real
        // continuation as abandoned.
        private var tipUUID: String?
        // Every row merged into the pending reply. The reply is keyed by its
        // API id, so without these no row uuid on a branch leads to it.
        private var pendingAssistantRowUUIDs: [String] = []
        // Every row read since the pending reply opened. An assistant row
        // whose parent is not among them is a sibling on another branch, so
        // it starts a reply of its own.
        private var rowUUIDsInPendingRun = Set<String>()

        // A `<local-command-stdout>` line names no command, so the row takes
        // its title from the `<command-name>` line that preceded it.
        private var lastSlashCommand: String?
        private var handbackID: String?

        // Where the session is, as far as moves go: the first `cwd`, then
        // wherever each move went. Not every row's `cwd`, which follows a
        // shell `cd` that a later `relocated` repeat would then read as a move.
        private var movedDirectory: String?
        // Worktree calls still waiting on their result. A `relocated` row
        // written meanwhile is theirs, and the call draws the move itself.
        private var pendingWorktreeTools: [String: DirectoryMove.WorktreeTool] = [:]
        private var relocationCount = 0
        // The CLI writes a worktree call's `relocated` row before the call's
        // own row, so the move is first drawn as a plain one. The call's
        // result then claims this notice and redraws it as a worktree move.
        private var unclaimedRelocation: (messageIndex: Int, path: String)?
        // Folders a `/cd` row announced, awaiting the CLI's note about the
        // change, which the "Moved to" row already says.
        private var announcedMoves: [String] = []

        init(includeSidechain: Bool = false) {
            self.includeSidechain = includeSidechain
        }

        mutating func consume(_ entry: TranscriptEntry) {
            if entry.isSidechain, !includeSidechain { return }

            // One real transcript carries 1,339 byte-identical duplicate
            // lines; without this a duplicated parent reads as forking.
            if let uuid = entry.uuid {
                guard seenUUIDs.insert(uuid).inserted else { return }
                if entry.type == "user" || entry.type == "assistant" { tipUUID = uuid }
                if let parentUuid = entry.parentUuid {
                    parentByUUID[uuid] = parentUuid
                } else if let logicalParentUuid = entry.logicalParentUuid {
                    logicalParentByUUID[uuid] = logicalParentUuid
                }
                if !pendingAssistantRowUUIDs.isEmpty, entry.type != "assistant" {
                    rowUUIDsInPendingRun.insert(uuid)
                }
            }
            let apiMessageID = entry.type == "assistant" ? entry.message?.id : nil
            if let uuid = entry.uuid, let apiMessageID {
                apiMessageIDByUUID[uuid] = apiMessageID
                for case .toolUse(let id, _, _) in entry.message?.content?.blocks ?? [] {
                    toolUseIDsByAPIMessageID[apiMessageID, default: []].insert(id)
                }
            }
            if let parentUuid = entry.parentUuid, let uuid = entry.uuid {
                allChildrenByParent[parentUuid, default: []].append(uuid)
                if entry.type != "attachment", entry.type != "progress" {
                    childrenByParent[parentUuid, default: []].append(BranchChild(
                        uuid: uuid,
                        type: entry.type,
                        isApiErrorMessage: entry.isApiErrorMessage,
                        apiMessageID: apiMessageID,
                        toolResultIDs: entry.type == "user" ? Self.toolResultIDs(in: entry) : nil
                    ))
                }
            }

            if let timestamp = entry.timestamp {
                if transcript.startedAt == nil { transcript.startedAt = timestamp }
                transcript.lastActivityAt = timestamp
            }
            if let usage = entry.message?.usage { transcript.latestUsage = usage }
            if let stopReason = entry.message?.stopReason { transcript.lastStopReason = stopReason }
            // A resumed subagent's previous `end_turn` would otherwise read as
            // done until its new run's first response closes.
            if entry.isPrompt {
                transcript.lastStopReason = nil
                handbackID = nil
                pendingWorktreeTools = [:]
                unclaimedRelocation = nil
            }
            // Only the turn's latest tool call counts: an agent can keep working
            // after handing back, and a rejected hand-back delivered nothing.
            for block in entry.message?.content?.blocks ?? [] {
                switch block {
                case .toolUse(let id, let name, _) where entry.type == "assistant":
                    handbackID = name == "SubagentHandback" ? id : nil
                case .toolResult(let toolUseId, _, _, true) where toolUseId == handbackID:
                    handbackID = nil
                default:
                    break
                }
            }
            transcript.handedBack = handbackID != nil
            if let model = entry.message?.model { transcript.model = model }
            if let effort = entry.effort { transcript.effort = effort }
            if let gitBranch = entry.gitBranch { transcript.gitBranch = gitBranch }
            if let cwd = entry.cwd { transcript.cwd = cwd }
            if movedDirectory == nil, entry.type != "relocated", let cwd = entry.cwd?.trimmedNonEmpty {
                movedDirectory = cwd
            }
            if let sessionID = entry.sessionId { transcript.sessionID = sessionID }
            if let planFilePath = entry.attachment?.planFilePath { transcript.planFilePath = planFilePath }
            if let permissionMode = entry.permissionMode { transcript.permissionMode = permissionMode }

            if entry.type == "relocated" {
                applyRelocation(entry)
                return
            }

            if let notice = ChatNotice.decoding(entry) {
                appendNotice(notice, id: entry.uuid, timestamp: entry.timestamp)
                return
            }

            if let prompt = entry.attachment?.userPrompt {
                // Plume delivers a parent's mid-turn message here, wrapped like
                // any other injected note. It doesn't separate a command from
                // its output, so it leaves `lastSlashCommand` alone.
                let text = prompt.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: "\n")
                let command = lastSlashCommand
                var blocks = userTextBlocks(text, isMeta: false, isCompactSummary: false)
                lastSlashCommand = command
                blocks += prompt.compactMap { if case .image(let image) = $0 { .image(image) } else { nil } }
                guard !blocks.isEmpty else { return }
                flushPendingAssistant()
                if let uuid = entry.uuid { messageIndexByUUID[uuid] = transcript.messages.count }
                transcript.messages.append(ChatMessage(
                    id: entry.uuid ?? UUID().uuidString,
                    role: .user,
                    blocks: blocks,
                    timestamp: entry.timestamp,
                    sentID: entry.attachment?.sourceUUID
                ))
                return
            }

            guard let message = entry.message, let role = message.role else { return }
            let contentBlocks = message.content?.blocks ?? []

            if entry.type == "assistant", entry.isApiErrorMessage {
                let text = contentBlocks.compactMap { block -> String? in
                    if case .text(let value) = block { return value }
                    return nil
                }.joined(separator: "\n")
                appendNotice(
                    ChatNotice(kind: .error, title: text.isEmpty ? "API error" : text, detail: nil),
                    id: entry.uuid,
                    timestamp: entry.timestamp
                )
                return
            }

            switch (entry.type, role) {
            case ("assistant", "assistant"):
                if let parentUuid = entry.parentUuid, !pendingAssistantRowUUIDs.isEmpty,
                   !rowUUIDsInPendingRun.contains(parentUuid) {
                    flushPendingAssistant()
                }
                if let uuid = entry.uuid {
                    pendingAssistantRowUUIDs.append(uuid)
                    rowUUIDsInPendingRun.insert(uuid)
                }
                for block in contentBlocks {
                    switch block {
                    case .text(let text):
                        pendingAssistantBlocks.append(.markdown(text))
                        if let apiID = message.id, !pendingTextReplyIDs.contains(apiID) {
                            pendingTextReplyIDs.append(apiID)
                        }
                    case .thinking(let text):
                        // A redacted block, signature only. The stream merges
                        // no block for it, and an extra one here would shift
                        // the positions that piece ids are built from.
                        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                        pendingAssistantBlocks.append(.thinking(text))
                    case .toolUse(let id, let name, let input):
                        let call = ToolCall(
                            id: id,
                            name: name,
                            summary: ToolCallSummary(name: name, input: input),
                            input: ToolCallInputRendering.render(
                                name: name,
                                input: input,
                                prettyJSON: prettyPrint(input)
                            ),
                            interactive: InteractiveToolPayload.decoding(name: name, input: input),
                            result: nil,
                            artifact: ArtifactToolCall(name: name, input: input),
                            sentFiles: SentUserFiles(name: name, input: input),
                            agentMessageSend: AgentMessageSend(name: name, input: input),
                            calledAt: entry.timestamp
                        )
                        pendingAssistantBlocks.append(.toolCall(call))
                        pendingToolCalls[id] = .pendingAssistant(blockIndex: pendingAssistantBlocks.count - 1)
                        if let tool = DirectoryMove.WorktreeTool(name: name, input: input) {
                            pendingWorktreeTools[id] = tool
                        }
                    case .image(let image):
                        pendingAssistantBlocks.append(.image(image))
                    case .toolResult, .toolReference, .ignored:
                        continue
                    }
                }
                // Keyed by the API message id, which the live stream also
                // knows, so the reply keeps its identity when the transcript
                // takes it over. The line's own uuid covers a repeat.
                if pendingAssistantID == nil {
                    if let apiID = message.id, assistantIDs.insert(apiID).inserted {
                        pendingAssistantID = apiID
                    } else {
                        pendingAssistantID = entry.uuid
                    }
                }
                if pendingAssistantTimestamp == nil { pendingAssistantTimestamp = entry.timestamp }
                if let timestamp = entry.timestamp { pendingAssistantLastWrittenAt = timestamp }
                if let stopReason = message.stopReason { pendingAssistantStopReason = stopReason }

            case ("user", "user"):
                flushPendingAssistant()

                var results: [(toolUseId: String, content: String?, images: [ChatImage], isError: Bool)] = []
                var texts: [String] = []
                var otherBlocks: [ChatBlock] = []
                for block in contentBlocks {
                    switch block {
                    case .toolResult(let toolUseId, let content, let images, let isError):
                        results.append((toolUseId, content, images, isError))
                    case .text(let text):
                        texts.append(text)
                    case .thinking(let text):
                        otherBlocks.append(.thinking(text))
                    case .image(let image):
                        otherBlocks.append(.image(image))
                    case .toolUse, .toolReference, .ignored:
                        continue
                    }
                }

                for result in results {
                    var directoryMove = pendingWorktreeTools.removeValue(forKey: result.toolUseId).flatMap { tool in
                        result.isError ? nil : DirectoryMove(tool, result: entry.toolUseResult)
                    }
                    if let move = directoryMove {
                        movedDirectory = move.path
                        if claimRelocation(for: move) { directoryMove = nil }
                    }
                    applyResult(
                        toolUseId: result.toolUseId,
                        content: result.content,
                        images: result.images,
                        isError: result.isError,
                        workflowLaunch: entry.toolUseResult?.workflowLaunch,
                        directoryMove: directoryMove,
                        answeredAt: entry.timestamp
                    )
                }

                // One line's text blocks are one unit of injected content, so
                // they classify together rather than block by block.
                let text = texts.joined(separator: "\n")
                if !(entry.isMeta && consumeAnnouncedDirectoryNote(text)) {
                    otherBlocks.insert(
                        contentsOf: userTextBlocks(text, isMeta: entry.isMeta, isCompactSummary: entry.isCompactSummary),
                        at: 0
                    )
                }

                // A user message made up only of tool_results carries no
                // message of its own — the results attach to the tool calls.
                guard !otherBlocks.isEmpty else { return }
                let messageIndex = transcript.messages.count
                transcript.messages.append(ChatMessage(
                    id: entry.uuid ?? UUID().uuidString,
                    role: .user,
                    blocks: otherBlocks,
                    timestamp: entry.timestamp
                ))
                if let uuid = entry.uuid { messageIndexByUUID[uuid] = messageIndex }

            default:
                return
            }
        }

        /// Costs a pass over every row read so far: the fork walk and the
        /// subagent naming both cover the whole conversation.
        func finished() -> Transcript {
            var state = self
            state.flushPendingAssistant()
            var transcript = state.transcript
            transcript.parentByMessageID = state.parentByUUID
            TranscriptParser.resolveForks(
                in: &transcript,
                childrenByParent: state.childrenByParent,
                allChildrenByParent: state.allChildrenByParent,
                messageIndexByUUID: state.messageIndexByUUID,
                parentByUUID: state.parentByUUID,
                logicalParentByUUID: state.logicalParentByUUID,
                apiMessageIDByUUID: state.apiMessageIDByUUID,
                toolUseIDsByAPIMessageID: state.toolUseIDsByAPIMessageID,
                tipUUID: state.tipUUID
            )
            TranscriptParser.nameSubagentMessages(in: &transcript.messages)
            return transcript
        }

        private static func toolResultIDs(in entry: TranscriptEntry) -> [String]? {
            let blocks = entry.message?.content?.blocks ?? []
            var ids: [String] = []
            for block in blocks {
                guard case .toolResult(let toolUseId, _, _, _) = block else { return nil }
                ids.append(toolUseId)
            }
            return ids.isEmpty ? nil : ids
        }

        /// One user line's text, classified: prose, an injected marker, or
        /// leading reminders and events split from the prose after them.
        private mutating func userTextBlocks(_ text: String, isMeta: Bool, isCompactSummary: Bool) -> [ChatBlock] {
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
            let kind = InjectedContent.classify(
                text: text,
                isMeta: isMeta,
                isCompactSummary: isCompactSummary,
                precedingCommand: lastSlashCommand
            )
            switch kind {
            case .slashCommand: lastSlashCommand = kind.markerLabel
            // The caveat sits between a command and its output.
            case .commandCaveat: break
            default: lastSlashCommand = nil
            }
            if !isMeta, kind == .userMessage || kind == .systemNote || kind.isSideSessionEvent,
               let blocks = InjectedContent.blocksSplittingSessionNotes(text, textBlocks: {
                   Self.userTextBlocks($0, kind: InjectedContent.classify(text: $0, isMeta: false), isMeta: false)
               }) {
                return blocks
            }
            return Self.userTextBlocks(text, kind: kind, isMeta: isMeta)
        }

        /// Text that holds no session's note.
        private static func userTextBlocks(_ text: String, kind: InjectedContent, isMeta: Bool) -> [ChatBlock] {
            let split = kind == .systemNote && !isMeta
                ? InjectedContent.splittingLeadingSystemReminders(text)
                : (reminders: [], rest: "")
            if split.rest.isEmpty {
                return [kind.isUserProse ? .markdown(kind.bodyText(text)) : .injected(kind, text: text)]
            }
            let restKind = InjectedContent.classify(text: split.rest, isMeta: false)
            let restBlock: ChatBlock = restKind.isUserProse
                ? .markdown(restKind.bodyText(split.rest))
                : .injected(restKind, text: split.rest)
            return split.reminders.map { .injected(.systemNote, text: $0) } + [restBlock]
        }

        private mutating func flushPendingAssistant() {
            guard !pendingAssistantBlocks.isEmpty else { return }
            let messageIndex = transcript.messages.count
            transcript.messages.append(ChatMessage(
                id: pendingAssistantID ?? UUID().uuidString,
                role: .assistant,
                blocks: pendingAssistantBlocks,
                timestamp: pendingAssistantTimestamp,
                lastWrittenAt: pendingAssistantLastWrittenAt,
                stopReason: pendingAssistantStopReason
            ))
            if let id = pendingAssistantID {
                messageIndexByUUID[id] = messageIndex
                for replyID in pendingTextReplyIDs {
                    transcript.messageIDByReplyID[replyID] = replyID == id ? nil : id
                }
            }
            for uuid in pendingAssistantRowUUIDs { messageIndexByUUID[uuid] = messageIndex }
            for (id, location) in pendingToolCalls {
                if case .pendingAssistant(let blockIndex) = location {
                    pendingToolCalls[id] = .flushedMessage(messageIndex: messageIndex, blockIndex: blockIndex)
                }
            }
            pendingAssistantBlocks = []
            pendingAssistantRowUUIDs = []
            pendingTextReplyIDs = []
            rowUUIDsInPendingRun = []
            pendingAssistantID = nil
            pendingAssistantTimestamp = nil
            pendingAssistantLastWrittenAt = nil
            pendingAssistantStopReason = nil
        }

        private mutating func applyResult(
            toolUseId: String,
            content: String?,
            images: [ChatImage],
            isError: Bool,
            workflowLaunch: WorkflowLaunch?,
            directoryMove: DirectoryMove?,
            answeredAt: Date?
        ) {
            guard let location = pendingToolCalls.removeValue(forKey: toolUseId) else { return }
            switch location {
            case .pendingAssistant(let blockIndex):
                guard pendingAssistantBlocks.indices.contains(blockIndex),
                      case .toolCall(var call) = pendingAssistantBlocks[blockIndex]
                else { return }
                call.result = content
                call.resultImages = images
                call.didFail = isError
                call.isBlockedByAutoMode = AutoModeDenial.blocks(result: content, isError: isError)
                if call.name == WorkflowLaunch.toolName { call.workflowLaunch = workflowLaunch?.named(fallback: call.summary.detail) }
                call.directoryMove = directoryMove
                call.answeredAt = answeredAt
                pendingAssistantBlocks[blockIndex] = .toolCall(call)
            case .flushedMessage(let messageIndex, let blockIndex):
                guard transcript.messages.indices.contains(messageIndex),
                      transcript.messages[messageIndex].blocks.indices.contains(blockIndex),
                      case .toolCall(var call) = transcript.messages[messageIndex].blocks[blockIndex]
                else { return }
                call.result = content
                call.resultImages = images
                call.didFail = isError
                call.isBlockedByAutoMode = AutoModeDenial.blocks(result: content, isError: isError)
                if call.name == WorkflowLaunch.toolName { call.workflowLaunch = workflowLaunch?.named(fallback: call.summary.detail) }
                call.directoryMove = directoryMove
                call.answeredAt = answeredAt
                transcript.messages[messageIndex].blocks[blockIndex] = .toolCall(call)
            }
        }

        /// A `/cd` leaves only `relocated` rows, repeated on later turns with
        /// the same path, and a worktree call writes them too. Only one that
        /// names a folder the session isn't already in, outside a worktree
        /// call, is a move of its own. The row has no uuid, so its notice
        /// takes an id from its place among relocations, which a re-parse
        /// reproduces.
        private mutating func applyRelocation(_ entry: TranscriptEntry) {
            guard let cwd = entry.relocatedCwd?.trimmedNonEmpty else { return }
            transcript.cwd = cwd
            relocationCount += 1
            defer { movedDirectory = cwd }
            guard pendingWorktreeTools.isEmpty, !Self.isSameFolder(cwd, movedDirectory) else { return }
            announcedMoves.append(cwd)
            unclaimedRelocation = (transcript.messages.count, cwd)
            appendNotice(
                DirectoryMove(path: cwd).notice,
                id: "relocated/\(relocationCount)",
                timestamp: entry.timestamp
            )
        }

        /// False when no plain "Moved to" row already stands for this move,
        /// which leaves the call to draw it.
        private mutating func claimRelocation(for move: DirectoryMove) -> Bool {
            guard let relocation = unclaimedRelocation,
                  Self.isSameFolder(relocation.path, move.path),
                  transcript.messages.indices.contains(relocation.messageIndex)
            else { return false }
            unclaimedRelocation = nil
            transcript.messages[relocation.messageIndex].blocks = [.notice(move.notice)]
            return true
        }

        /// True for the CLI's reminder that the working directory changed,
        /// when it names a folder a "Moved to" row already announced.
        private mutating func consumeAnnouncedDirectoryNote(_ text: String) -> Bool {
            let opening = "The session's working directory has changed to "
            guard let start = text.range(of: opening),
                  text[..<start.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines) == "<system-reminder>",
                  let end = text.range(of: " (by ", range: start.upperBound..<text.endIndex)
            else { return false }
            let folder = String(text[start.upperBound..<end.lowerBound])
            guard let index = announcedMoves.firstIndex(where: { Self.isSameFolder($0, folder) }) else { return false }
            announcedMoves.remove(at: index)
            return true
        }

        /// `relocatedCwd` is a realpath, while earlier spellings may keep a symlink.
        private static func isSameFolder(_ path: String, _ other: String?) -> Bool {
            guard let other else { return false }
            // Symlinks resolve only on disk, and a removed worktree is gone,
            // so resolve the deepest folder that still exists.
            func canonical(_ path: String) -> String {
                var existing = URL(fileURLWithPath: path).standardizedFileURL
                var rest: [String] = []
                while existing.path != "/", !FileManager.default.fileExists(atPath: existing.path) {
                    rest.insert(existing.lastPathComponent, at: 0)
                    existing.deleteLastPathComponent()
                }
                return rest.reduce(existing.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }.path
            }
            return path == other || canonical(path) == canonical(other)
        }

        private mutating func appendNotice(_ notice: ChatNotice, id: String?, timestamp: Date?) {
            flushPendingAssistant()
            let messageIndex = transcript.messages.count
            transcript.messages.append(ChatMessage(
                id: id ?? UUID().uuidString,
                role: .notice,
                blocks: [.notice(notice)],
                timestamp: timestamp
            ))
            if let id { messageIndexByUUID[id] = messageIndex }
        }
    }

    /// Names each subagent's message by the call that spawned it, which is
    /// the only place the transcript describes the agent its id stands for.
    static func nameSubagentMessages(in messages: inout [ChatMessage]) {
        let hasUnnamed = messages.contains { message in
            message.blocks.contains { block in
                if case .injected(.agentMessage(nil, _?), _) = block { return true }
                return false
            }
        }
        guard hasUnnamed else { return }

        var labelByAgentID: [String: String] = [:]
        for message in messages {
            for case .toolCall(let call) in message.blocks where call.name == "Agent" || call.name == "Task" {
                guard let result = call.result,
                      let agentID = SubagentSpawnScanner.agentID(in: result),
                      let label = call.summary.detail
                else { continue }
                labelByAgentID[agentID] = label
            }
        }
        guard !labelByAgentID.isEmpty else { return }

        for messageIndex in messages.indices {
            for blockIndex in messages[messageIndex].blocks.indices {
                guard case .injected(.agentMessage(nil, let id?), let text) = messages[messageIndex].blocks[blockIndex],
                      let label = labelByAgentID[id]
                else { continue }
                messages[messageIndex].blocks[blockIndex] = .injected(.agentMessage(name: label, subagentID: id), text: text)
            }
        }
    }

    /// The uuids on the path from the root down to `tip` — the branch
    /// Claude Code kept appending to, since it only ever continues from
    /// wherever the file last left off. Iterative: a transcript can be many
    /// thousands of rows deep, deep enough to blow the stack if this walked
    /// `parentUuid` by recursion.
    private static func liveUUIDs(
        upTo tip: String?,
        parentByUUID: [String: String],
        logicalParentByUUID: [String: String]
    ) -> Set<String> {
        var live = Set<String>()
        var current = tip
        while let uuid = current, live.insert(uuid).inserted {
            current = parentByUUID[uuid] ?? logicalParentByUUID[uuid]
        }
        return live
    }

    /// A parent with >=2 real children (attachments never count, nor do a
    /// matched `api_error` retry pair or one response's parallel tool calls)
    /// forked. Exactly one
    /// child sits on the live path traced from the file's last row back to
    /// the root; every other child, and everything descending from it, is
    /// an abandoned branch.
    private static func resolveForks(
        in transcript: inout Transcript,
        childrenByParent: [String: [BranchChild]],
        allChildrenByParent: [String: [String]],
        messageIndexByUUID: [String: Int],
        parentByUUID: [String: String],
        logicalParentByUUID: [String: String],
        apiMessageIDByUUID: [String: String],
        toolUseIDsByAPIMessageID: [String: Set<String>],
        tipUUID: String?
    ) {
        let live = liveUUIDs(upTo: tipUUID, parentByUUID: parentByUUID, logicalParentByUUID: logicalParentByUUID)
        var abandonedIndices = Set<Int>()
        let messageIDs = transcript.messages.map(\.id)

        for (parentUuid, children) in childrenByParent {
            guard children.count >= 2, !isApiErrorRetryPair(children) else { continue }
            if let apiMessageID = apiMessageIDByUUID[parentUuid],
               continuesOneResponse(
                   children,
                   apiMessageID: apiMessageID,
                   toolUseIDs: toolUseIDsByAPIMessageID[apiMessageID] ?? []
               ) {
                continue
            }
            transcript.forkPoints.insert(parentUuid)
            // A fork inside an abandoned branch, or one the live walk never
            // reached. Abandoning every child would hide the conversation.
            guard children.contains(where: { live.contains($0.uuid) }) else { continue }

            let abandonedRoots = children.filter { !live.contains($0.uuid) }
            let indices = abandonedRoots.flatMap {
                subtreeMessageIndices(
                    rootUUID: $0.uuid,
                    allChildrenByParent: allChildrenByParent,
                    messageIndexByUUID: messageIndexByUUID
                )
            }.sorted()
            let abandoned = indices.map { transcript.messages[$0] }
            if !abandoned.isEmpty,
               let anchor = renderedAncestorIndex(
                   of: parentUuid,
                   parentByUUID: parentByUUID,
                   messageIndexByUUID: messageIndexByUUID
               ) {
                transcript.abandonedBranches[messageIDs[anchor], default: []].append(contentsOf: abandoned)
            }
            abandonedIndices.formUnion(indices)
        }
        // Only the live branch is the conversation; the rest survives in
        // `abandonedBranches` for the fork marker.
        transcript.messages = transcript.messages.indices
            .filter { !abandonedIndices.contains($0) }
            .map { transcript.messages[$0] }
    }

    /// The rendered message `uuid` belongs to, or failing that its nearest
    /// ancestor's.
    private static func renderedAncestorIndex(
        of uuid: String,
        parentByUUID: [String: String],
        messageIndexByUUID: [String: Int]
    ) -> Int? {
        var visited = Set<String>()
        var current: String? = uuid
        while let row = current, visited.insert(row).inserted {
            if let index = messageIndexByUUID[row] { return index }
            current = parentByUUID[row]
        }
        return nil
    }

    /// The rendered-message indices descending from `rootUUID`, sorted back
    /// into file order. Iterative for the same reason `liveUUIDs` is — an
    /// abandoned branch can itself be many rows deep.
    private static func subtreeMessageIndices(
        rootUUID: String,
        allChildrenByParent: [String: [String]],
        messageIndexByUUID: [String: Int]
    ) -> [Int] {
        var indices: [Int] = []
        var stack = [rootUUID]
        var visited = Set<String>()
        while let uuid = stack.popLast() {
            guard visited.insert(uuid).inserted else { continue }
            if let index = messageIndexByUUID[uuid] { indices.append(index) }
            stack.append(contentsOf: allChildrenByParent[uuid] ?? [])
        }
        return indices
    }

    /// The mechanical retry Claude Code performs on an API error: the
    /// assistant line it flags itself, paired with the `system`/`api_error`
    /// line reporting it. Not a user-facing branch.
    private static func isApiErrorRetryPair(_ children: [BranchChild]) -> Bool {
        guard children.count == 2 else { return false }
        let types = Set(children.map(\.type))
        guard types == ["assistant", "system"] else { return false }
        return children.contains { $0.type == "assistant" && $0.isApiErrorMessage }
    }

    /// Parallel tool calls in one response: the CLI writes each call as its
    /// own assistant row chained to the previous one, hangs each call's
    /// result off its own row, and continues from any one of the results.
    /// So a row of the response has the next row and a result as children.
    private static func continuesOneResponse(
        _ children: [BranchChild],
        apiMessageID: String,
        toolUseIDs: Set<String>
    ) -> Bool {
        // Two rows answering one call are two branches, not two results.
        var answered = Set<String>()
        return children.allSatisfy { child in
            switch child.type {
            case "assistant":
                return child.apiMessageID == apiMessageID
            case "user":
                guard let results = child.toolResultIDs else { return false }
                return results.allSatisfy { toolUseIDs.contains($0) && answered.insert($0).inserted }
            default:
                return false
            }
        }
    }

    private static func prettyPrint(_ input: [String: JSONValue]) -> String {
        guard let data = try? JSONEncoder.sortedKeys.encode(input.mapValues(EncodableJSONValue.init)),
              let string = String(data: data, encoding: .utf8)
        else { return "{}" }
        return string
    }
}

private nonisolated extension JSONEncoder {
    static var sortedKeys: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return encoder
    }
}

private nonisolated struct EncodableJSONValue: Encodable {
    let value: JSONValue

    nonisolated init(_ value: JSONValue) {
        self.value = value
    }

    nonisolated func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch value {
        case .string(let string): try container.encode(string)
        case .number(let number): try container.encode(number)
        case .bool(let bool): try container.encode(bool)
        case .null: try container.encodeNil()
        case .array(let array): try container.encode(array.map(EncodableJSONValue.init))
        case .object(let object): try container.encode(object.mapValues(EncodableJSONValue.init))
        }
    }
}
