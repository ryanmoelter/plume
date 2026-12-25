import SwiftUI

/// The scrolling list of chat messages.
///
/// Its own `View` struct rather than a method on `ChatTabView`, because
/// SwiftUI invalidates a body as a unit. `ChatTabView` also renders the
/// statusline, which reads the git and surface stores plus the live headless
/// session — all of which change while a scroll is in flight. Built inline, every one of those
/// rebuilt this list. Here, only `messages`, `status` and the theme reach it,
/// so nothing else can.
struct ChatMessageList<SidePane: View>: View, ThemedView {
    @Environment(\.theme) var theme

    let messages: [ChatMessage]
    let status: TaskStatus
    let bottomPadding: CGFloat
    /// How much of the list's bottom edge the floating bottom chrome covers —
    /// the composer panel plus any queued-message chips above it, including
    /// the gap below the panel. The last message must be scrollable clear of
    /// the glass, and the jump-to-bottom button must sit above all of it.
    var floatingPanelHeight: CGFloat = 0
    /// Set on the headless transport, so pending permissions can be docked
    /// after the last message. Nil leaves the list read-only.
    var tabID: UUID?
    /// What a user message's redo and fork buttons act on. Nil on a tab with
    /// no live session, which leaves the buttons off.
    var redoContext: MessageRedoContext?
    /// Nil where there is no plan to open, which leaves a plan row a
    /// non-interactive summary.
    var onOpenPlan: (() -> Void)? = nil
    /// Room above the first message for the collapsed side pane.
    var topInset: CGFloat = 0
    /// Room the pinned side pane takes off the list's trailing edge; the
    /// rows lay out in what is left.
    var trailingReserve: CGFloat = 0
    /// How far in from the trailing edge the collapsed side pane reaches,
    /// along the top. Zero while the pane is pinned.
    var topTrailingReserve: CGFloat = 0
    /// Drawn over the list and under the minimap, so the minimap's preview
    /// covers it.
    let sidePane: SidePane
    /// The side pane, and then the minimap, mount in later frames than the
    /// rows; each costs tens of milliseconds in a long chat.
    var stage: ChatSurfaceStage = .minimap
    /// The composer's and the side pane's glass, so the minimap's preview
    /// reads as the same chrome.
    var panelGlass: Glass = .regular

    /// Whether the user has scrolled away far enough to want a jump back.
    ///
    /// An observable box rather than `@State`, and read only by the button
    /// itself: read here, the flag would re-run this body on every flip, and
    /// nothing else here needs it.
    @State private var jumpButton = JumpButtonVisibility()

    @State private var settings = AppSettings.shared

    /// The list's items. Built in `onChange` rather than in `body`: markdown
    /// parsing must not run on the render path, and writing observable state
    /// during a body is what spins SwiftUI forever.
    @State private var pieces: [ChatPiece] = []
    /// `pieces` without those the reveal has yet to reach, which is what the
    /// list draws: a piece takes room only once its text starts appearing.
    @State private var shownPieces: [ChatPiece] = []
    /// Only for a list with no tab; a tab's cache outlives this view.
    @State private var untabbedCache = ChatPieceCache()
    /// The reference revision the pieces were last built at.
    @State private var builtReferenceRevision = 0
    @State private var builtTurnPolicy: ChatTurnCollapse.Policy?
    /// The blocks the last build's turns hid, per message, so the next can
    /// rebase the reveal of a message whose shown blocks changed.
    @State private var builtHiddenBlocks: [String: IndexSet] = [:]
    /// When the live turn started, which its clocks count from in place of
    /// the tab's working clock: answering a permission prompt restarts that.
    @State private var liveTurnStartedAt: Date?
    /// This view instance, to `ReferenceChipStore`.
    @State private var chipMount = UUID()
    /// The agent messages the reader has opened past their preview. View
    /// state only: every message starts collapsed again in a new view.
    @State private var expandedAgentMessages: Set<String> = []
    /// The user's long messages the reader has unfolded, by message id.
    @State private var expandedUserMessages: Set<String> = []
    /// Only for a list with no tab; a tab's turns are kept per tab.
    @State private var untabbedTurns = ChatTurnExpansion()

    /// The ids the last rebuild produced, so the next one can name what
    /// arrived. See `ChatListMotion`.
    @State private var previousPieceIDs: [String] = []
    /// The last rebuild's `ChatListMotion.handoffs`.
    @State private var handoffs: [String: String] = [:]
    /// The last rebuild's user rows, and the optimistic ones among the
    /// pieces last shown, for `ChatListMotion.handoffs` to pair.
    @State private var builtUserRows: [String: ChatMessage] = [:]
    @State private var shownOptimisticRows: [String: ChatMessage] = [:]

    /// A rebuild waiting out `streamRebuildInterval`. Deltas land dozens of
    /// times a second and each rebuild splits the whole transcript, while
    /// the reveal paces what is shown on its own, so batching them costs
    /// nothing visible.
    @State private var pendingStreamRebuild: Task<Void, Never>?
    private static var streamRebuildInterval: Duration { .milliseconds(100) }

    /// Bumped by deferred work to rebuild through `onChange`, which runs with
    /// the current `messages` and `status`. A closure calling `rebuildPieces`
    /// itself rebuilds from the copy of this view it captured, so a turn that
    /// ended in the meantime would come back as still working.
    @State private var rebuildRequest = 0

    /// The pieces that grow into place. Only replaced when a rebuild actually
    /// brings some, so a piece has time to mount and read it — an id left
    /// here after the row has measured itself does nothing.
    @State private var arrivals: Set<String> = []
    @State private var delayedArrivals: Set<String> = []

    #if DEBUG
    /// The finished turn drawn as if it were still live, for `ChatFoldReplay`.
    @State private var replayedTurn: String?
    #endif

    /// The replies still revealing after their turn ended, keyed to where
    /// each is headed. The working indicator stays until they get there.
    @State private var heldTurnTargets: [String: Double] = [:]

    private var session: (any AgentSession)? {
        guard let tabID else { return nil }
        return AgentSessionManager.shared.existingSession(for: tabID)
    }

    /// Exact, when the headless session knows which calls are stalled.
    /// Empty on the TUI transport, where rows fall back to position.
    private var pendingToolUseIDs: Set<String> {
        Set(session?.pendingPermissions.compactMap(\.toolUseID) ?? [])
    }

    /// The message the stream is writing, merged into the transcript's.
    private var live: ChatStreamHandoff.LiveMessage {
        ChatStreamHandoff.LiveMessage(session: session)
    }

    /// Nil without a tab, which leaves every message drawn whole.
    private var revealModel: ChatRevealModel? {
        tabID.map(ChatRevealModel.shared(for:))
    }

    /// The conversation reduced to its prompts, rebuilt beside the pieces it
    /// reads so the markdown is parsed once.
    @State private var outline = ChatOutline()

    /// The piece ids currently on screen, so the map can mark where the
    /// reader is. Reported by the scroll view in one callback rather than by
    /// a per-row visibility observer, which would be one observer per
    /// realized item.
    @State private var visiblePieceIDs: Set<String> = []

    /// The list's handle, and the message ids of the last rebuild so a
    /// prompt the user just sent can be told from a transcript loading.
    let commands: ChatListCommands
    @State private var previousMessageIDs: [String] = []
    /// The pane's width, which with `trailingReserve` decides how much room
    /// the rail gives itself.
    @State private var viewportWidth: CGFloat = 0
    @Environment(\.chatFontSize) private var chatFontSize
    @Environment(\.chatLinkDirectory) private var linkDirectory
    @Environment(\.paneFocus) private var paneFocus
    @Environment(\.contentReadinessOwner) private var readinessOwner

    /// The minimap overlays the list rather than taking a column beside it, so
    /// the list gets the whole viewport and centers its columns in the same
    /// span the composer centers in. Anything the minimap covers is the
    /// padding outside a bleed item's column, which it is narrow enough to sit
    /// within.
    var body: some View {
        list
            .overlay {
                // Under the side pane, which opens over it.
                if let tabID {
                    ChatFindOverlay(
                        model: ChatFindModel.forTab(tabID),
                        commands: commands,
                        trailingReserve: trailingReserve,
                        topTrailingReserve: topTrailingReserve,
                        glass: panelGlass
                    )
                }
            }
            .overlay(alignment: .topTrailing) {
                if stage.mountsInfoPane {
                    sidePane.transition(.opacity)
                }
            }
            .overlay(alignment: .leading) {
                if stage.mountsMinimap, !outline.isEmpty {
                    ChatMinimap(
                        outline: outline,
                        visiblePieceIDs: visiblePieceIDs,
                        onSelect: { jump(to: $0) },
                        onSelectEnd: { jumpToBottom(animated: true) },
                        bottomInset: floatingPanelHeight,
                        // The rail cannot measure this itself — its own
                        // geometry is the rail's, not the pane's.
                        viewportWidth: viewportWidth,
                        columnReserve: trailingReserve,
                        previewGlass: panelGlass
                    )
                    .animation(.easeOut(duration: 0.22), value: trailingReserve)
                    .transition(.opacity)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewportWidth = $0 }
    }

    private var list: some View {
        ChatListView(
            inputs: ChatListInputs(
                pieces: shownPieces,
                tabID: tabID,
                readinessOwner: readinessOwner,
                leadingInset: topInset,
                sideReserve: trailingReserve,
                animate: settings.animateChatMotion,
                trailingInset: bottomPadding + floatingPanelHeight,
                chatFontSize: chatFontSize,
                workStartedAt: liveTurnStartedAt ?? tabID.flatMap { StatusEngine.shared.workStarted(forTab: $0) },
                linkDirectory: linkDirectory,
                arrivals: arrivals,
                delayedArrivals: delayedArrivals,
                handoffs: handoffs
            ),
            revealModel: revealModel,
            paneFocus: paneFocus,
            commands: commands,
            redoContext: redoContext,
            onOpenPlan: onOpenPlan,
            onToggleAgentMessage: toggleAgentMessage,
            onToggleUserMessage: toggleUserMessage,
            onToggleTurn: toggleTurn,
            onVisiblePieceIDs: visiblePiecesChanged,
            onDetachedChange: { jumpButton.isDetached = $0 }
        )
        .onChange(of: messages, initial: true) { previous, current in
            // Codex deltas change the transcript directly. Coalesce growth of
            // a live row while showing new rows and turn endings immediately.
            if status == .working, !shownPieces.isEmpty, session is CodexSession,
               previous.count == current.count, previous.last?.id == current.last?.id,
               current.last?.isLive == true {
                scheduleStreamRebuild()
            } else {
                rebuildPieces()
            }
        }
        .onChange(of: status) { rebuildPieces() }
        .onChange(of: pendingToolUseIDs) { rebuildPieces() }
        .onChange(of: rebuildRequest) { rebuildPieces() }
        .onChange(of: turnExpansion.overrides) { rebuildPieces() }
        .onChange(of: turnExpansion.groupOverrides) { rebuildPieces() }
        .onChange(of: settings.collapsesFinishedTurns) { rebuildPieces() }
        .onChange(of: turnSummaryInputs) { rebuildPieces() }
        .background { LiveMessageObserver(tabID: tabID, onChange: scheduleStreamRebuild) }
        .onChange(of: dimensions.contentWidth) { rebuildPieces() }
        .onChange(of: referenceRevision) { rebuildPieces() }
        .onChange(of: linkDirectory) { rebuildPieces() }
        .onChange(of: linearTeamKeys) { rebuildPieces() }
        .onDisappear {
            pendingStreamRebuild?.cancel()
            pendingStreamRebuild = nil
            if let tabID { ReferenceChipStore.shared.release(owner: tabID, mount: chipMount) }
        }
        #if DEBUG
        .task(id: pieces.count) {
            await ScrollExercise.run(pieceIDs: pieces.map(\.id)) { id in
                jump(to: id)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: ChatFoldReplay.requested)) { _ in replayLastFold() }
        #endif
        .overlay(alignment: .bottom) {
            ChatJumpToBottomButton(visibility: jumpButton, bottomInset: floatingPanelHeight) {
                jumpButton.isDetached = false
                jumpToBottom(animated: true)
            }
            .padding(.trailing, trailingReserve)
            .animation(.easeOut(duration: 0.22), value: trailingReserve)
        }
    }

    private func jumpToBottom(animated: Bool) {
        commands.scrollToBottom(animated: animated)
    }

    /// Puts the piece at the top of the viewport. The custom list resolves
    /// the target itself.
    private func jump(to id: String) {
        commands.jump(to: id)
    }

    /// Holds the reader on the row that changes least: the last row showing
    /// as the message opens, and the toggle row as it closes, so closing a
    /// long message from its foot leaves its title in view.
    private func toggleAgentMessage(_ key: String) {
        if expandedAgentMessages.contains(key) {
            commands.toggle(rowID: ChatPieceSplitter.agentMessageToggleID(key), turnKey: nil, isExpanding: false)
        } else if let tail = pieces.last(where: { $0.agentMessageKey == key && $0.collapsedTail != nil }) {
            commands.hold(pieceID: tail.id, overridingFollow: true)
        }
        expandedAgentMessages.formSymmetricDifference([key])
        rebuildPieces()
    }

    private func toggleUserMessage(_ messageID: String) {
        if expandedUserMessages.contains(messageID) {
            commands.toggle(rowID: ChatPieceSplitter.userMessageToggleID(messageID), turnKey: nil, isExpanding: false)
        } else if let tail = pieces.last(where: { $0.messageID == messageID && $0.collapsedTail != nil }) {
            commands.hold(pieceID: tail.id, overridingFollow: false)
        }
        expandedUserMessages.formSymmetricDifference([messageID])
        rebuildPieces()
    }

    /// The turn's work opens and closes below the row, and the list keeps
    /// what it opened in view (`ChatListController.toggle`). `key` is a
    /// turn's key, or a group's piece id.
    private func toggleTurn(_ key: String) {
        if let row = pieces.first(where: { $0.id == key }), case .turnGroup(let group) = row.content {
            commands.toggle(rowID: key, turnKey: nil, isExpanding: !group.isExpanded)
            turnExpansion.setExpanded(!group.isExpanded, group: group.id, turn: group.turnKey)
            return
        }
        let id = ChatTurnCollapse.toggleID(key)
        guard let row = pieces.first(where: { $0.id == id }), case .turnToggle(let toggle) = row.content
        else { return }
        commands.toggle(rowID: id, turnKey: key, isExpanding: !toggle.isExpanded)
        // The overrides changing rebuilds the pieces.
        turnExpansion.setExpanded(!toggle.isExpanded, turn: key)
    }

    #if DEBUG
    /// Opens the last finished turn without its row, the way it looked live,
    /// then lets go of it, so the list folds it as it does at a turn's end.
    private func replayLastFold() {
        guard replayedTurn == nil, !ChatTurnCollapse.holdsTurnOpen(status), heldTurnTargets.isEmpty else { return }
        let key = shownPieces.lazy.reversed().compactMap { piece -> String? in
            if case .turnToggle(let toggle) = piece.content { toggle.turnKey } else { nil }
        }.first
        guard let key else { return }
        replayedTurn = key
        turnExpansion.setExpanded(false, turn: key)
        jumpToBottom(animated: false)
        rebuildRequest += 1
        Task { @MainActor in
            try? await Task.sleep(for: ChatFoldReplay.openTime)
            replayedTurn = nil
            rebuildRequest += 1
        }
    }
    #endif

    private var turnExpansion: ChatTurnExpansion {
        tabID.map(ChatTurnExpansion.forTab) ?? untabbedTurns
    }

    private func visiblePiecesChanged(_ ids: Set<String>) {
        visiblePieceIDs = ids
        turnSummaries?.setVisiblePieceIDs(ids)
    }

    private var summaryMode: TurnSummaryMode {
        settings.turnSummaryMode.effective(collapsesTurns: settings.collapsesFinishedTurns)
    }

    private var turnSummaryInputs: TurnSummaryInputs {
        TurnSummaryInputs(mode: summaryMode, revision: turnSummaries?.revision ?? 0)
    }

    private struct TurnSummaryInputs: Equatable {
        var mode: TurnSummaryMode
        var revision: Int
    }

    /// The turn summary, which a list without a tab goes without.
    private var turnSummaries: ChatTurnSummaries? {
        tabID.map(ChatTurnSummaries.forTab)
    }

    private var turnPolicy: ChatTurnCollapse.Policy {
        var overrides = turnExpansion.overrides
        #if DEBUG
        if let replayedTurn { overrides[replayedTurn] = true }
        #endif
        return ChatTurnCollapse.Policy(
            collapsesFinishedTurns: settings.collapsesFinishedTurns,
            overrides: overrides,
            sentAt: turnExpansion.sentAt,
            groupOverrides: turnExpansion.groupOverrides
        )
    }

    private func scheduleStreamRebuild() {
        guard pendingStreamRebuild == nil else { return }
        pendingStreamRebuild = Task { @MainActor in
            try? await Task.sleep(for: Self.streamRebuildInterval)
            pendingStreamRebuild = nil
            guard !Task.isCancelled else { return }
            rebuildRequest += 1
        }
    }

    private var referenceRevision: Int {
        tabID.map { ReferenceChipStore.shared.revision(for: $0) } ?? 0
    }

    /// A chat opened before Linear finishes loading its catalogs builds with
    /// no team keys, so a bare mention stays plain text until something else
    /// rebuilds. Read here so SwiftUI tracks it and rebuilds once it changes.
    private var linearTeamKeys: Set<String> {
        AppSettings.shared.bareIssueTeamKeys(LinearStore.shared.teamKeys)
    }

    private func rebuildPieces() {
        #if DEBUG
        SwitchLatencyProbe.time("rebuildPieces") { rebuildPiecesNow() }
        #else
        rebuildPiecesNow()
        #endif
    }

    private func rebuildPiecesNow() {
        let merged = ChatStreamHandoff.merge(messages, live: live)
        let movedTurns = turnExpansion.handOver(departing: Array(shownOptimisticRows.values), shown: shownPieces, to: merged)
        if !movedTurns.isEmpty {
            builtTurnPolicy?.moveOverrides(movedTurns)
            tabID.map(ChatActivityPacing.forTab)?.moveTurn(movedTurns)
            self.turnSummaries?.moveTurns(movedTurns)
            tabID.map(ChatFindModel.forTab)?.moveTurns(movedTurns)
            for (old, new) in movedTurns where expandedUserMessages.remove(old) != nil {
                expandedUserMessages.insert(new)
            }
        }
        let cache = tabID.map(ChatPieceCache.forTab) ?? untabbedCache
        let store = ReferenceChipStore.shared
        let revision = referenceRevision
        let policy = turnPolicy
        var turns = ChatTurnCollapse.Plan.empty
        let replyIsFinal = !ChatTurnCollapse.holdsTurnOpen(status)
        let workStartedAt = tabID.flatMap { StatusEngine.shared.workStarted(forTab: $0) }
        let pacing = tabID.map(ChatActivityPacing.forTab)
        let turnSummaries = turnSummaries
        let linearIssueURL = { (identifier: String) -> URL? in
            guard case .linear(let issue) = store.detail(for: .linear(identifier: identifier)) else { return nil }
            return URL(string: issue.url)
        }
        let split = { (status: TaskStatus) in
            turns = cache.turnPlans.plan(
                for: merged, status: status, policy: policy, replyIsFinal: replyIsFinal, workStartedAt: workStartedAt
            )
            turns.anchorLiveClock(workStartedAt: workStartedAt)
            pacing?.pace(&turns)
            turnSummaries?.annotate(&turns, messages: merged, mode: summaryMode)
            return cache.pieces(
                for: merged,
                status: status,
                hiddenToolUseIDs: pendingToolUseIDs,
                expandedAgentMessages: expandedAgentMessages,
                expandedUserMessages: expandedUserMessages,
                turns: turns,
                dimensions: dimensions,
                referenceRevision: revision,
                linkBase: linkDirectory,
                teamKeys: linearTeamKeys,
                referenceTitle: { store.title(for: $0) },
                linearIssueURL: linearIssueURL
            )
        }
        var rebuilt = split(status)
        if let tabID {
            ChatFindModel.forTab(tabID).transcriptChanged(ChatFindCorpusInputs(
                messages: merged,
                status: status,
                hiddenToolUseIDs: pendingToolUseIDs,
                expandedAgentMessages: expandedAgentMessages,
                expandedUserMessages: expandedUserMessages,
                dimensions: dimensions,
                referenceRevision: revision,
                linkBase: linkDirectory,
                teamKeys: linearTeamKeys,
                referenceTitle: { store.title(for: $0) },
                linearIssueURL: linearIssueURL
            ), from: commands)
        }
        builtUserRows = userRows(of: merged)
        if let tabID { store.want(cache.referenceTargets, owner: tabID, mount: chipMount) }
        // A title arriving grows a finished message without anything new
        // being written, so it shows at once rather than revealing again.
        var settling = revision == builtReferenceRevision ? [] : Set(merged.lazy.filter { !$0.isLive }.map(\.id))
        // Folding a turn changes its messages' lengths without anything new
        // being written.
        settling.formUnion(turns.finishedMessageIDs)
        builtReferenceRevision = revision
        let jumping = builtTurnPolicy.map { turns.messageIDs(toggledSince: $0, by: policy) } ?? []
        builtTurnPolicy = policy
        let hiddenBlocks = turns.hiddenBlocks
        let refolded = Set(hiddenBlocks.keys).union(builtHiddenBlocks.keys)
            .filter { hiddenBlocks[$0] != builtHiddenBlocks[$0] && !jumping.contains($0) }
        let model = revealModel
        let rebasing = ChatReveal.rebasedPositions(previous: pieces, current: rebuilt, changed: refolded) {
            model?.reveal(for: $0)?.position
        }
        // Before the pieces reach the list, so a new message's rows mount
        // with its reveal already in place.
        revealModel?.update(
            targets: ChatReveal.targets(of: merged, pieces: rebuilt),
            settling: settling,
            jumping: jumping,
            rebasing: rebasing
        )
        let turnEnded = status == .awaitingReply || status == .waitingOnSubagents || status == .monitoring
        heldTurnTargets = turnEnded ? revealModel?.unsettledTargets ?? [:] : [:]
        if !heldTurnTargets.isEmpty { rebuilt = split(.working) }
        // Only now is `turns` the plan whose pieces the list draws.
        pacing?.commit()
        turnSummaries?.commit()
        liveTurnStartedAt = turns.liveTurnStartedAt ?? turns.subagentWaitStartedAt
        builtHiddenBlocks = turns.hiddenBlocks
        #if DEBUG
        if let replayedTurn { rebuilt.removeAll { $0.id == ChatTurnCollapse.toggleID(replayedTurn) } }
        #endif
        pieces = rebuilt
        showRevealedPieces()
        outline = cache.outline
        pinSentPrompt()
    }

    /// The user rows `ChatListMotion.handoffs` may pair. Every one only
    /// while an optimistic row is showing, since only its departure pairs
    /// anything; otherwise just the optimistic rows, to know when one is.
    private func userRows(of merged: [ChatMessage]) -> [String: ChatMessage] {
        let canHandOff = !shownOptimisticRows.isEmpty
        let rows = merged.lazy.filter { $0.role == .user && (canHandOff || OptimisticRow.isOptimistic(messageID: $0.id)) }
        return Dictionary(rows.map { ($0.id, $0) }) { first, _ in first }
    }

    /// Hands the list every piece the reveal has reached, and asks the reveal
    /// to call back when it reaches the next one held back.
    private func showRevealedPieces() {
        var shown: [ChatPiece] = []
        var thresholds: [String: Double] = [:]
        for piece in pieces {
            if let revealModel, !revealModel.hasReached(piece) {
                let offset = Double(piece.revealOffset)
                thresholds[piece.messageID] = min(thresholds[piece.messageID] ?? offset, offset)
            } else {
                shown.append(piece)
            }
        }
        let ids = shown.map(\.id)
        let rows = builtUserRows
        let departing = shownOptimisticRows
        let handoffs = ChatListMotion.handoffs(previous: shownPieces, current: shown) { rows[$0] ?? departing[$0] }
        shownOptimisticRows = rows.filter { OptimisticRow.isOptimistic(messageID: $0.key) }
        let arrived = ChatListMotion.arrivals(previous: previousPieceIDs, current: ids).subtracting(handoffs.keys)
        if !arrived.isEmpty {
            arrivals = arrived
            delayedArrivals = ChatListMotion.delayedArrivals(previous: shownPieces, current: shown, arrivals: arrived)
        }
        previousPieceIDs = ids
        self.handoffs = ChatListMotion.handoffs(handoffs, carrying: self.handoffs, current: ids)
        shownPieces = shown
        thresholds.merge(heldTurnTargets) { min($0, $1) }
        revealModel?.watch(thresholds) {
            if heldTurnTargets.isEmpty { showRevealedPieces() } else { rebuildRequest += 1 }
        }
    }

    /// A prompt the user just sent goes to the top of the viewport, with
    /// room below it for the reply. Detected from the transcript rather than
    /// the composer, so both transports and a queued message all count.
    ///
    /// Only a message appended to a conversation already showing: the first
    /// build is a transcript loading, and a resume replaces the whole list.
    ///
    /// Only pins to something the user themselves sent —
    /// `entry.kind.isSentByUser`. A minimap bookmark alone
    /// (`entry.kind.isUserInput`) is not enough: it also covers a question
    /// or a plan, which the agent produced and only the user's *next* turn
    /// answers. Pinning to either of those would re-anchor a reader who
    /// scrolled away, on a turn nobody just sent. A system note or another
    /// agent's message can also land under the user's role without being
    /// anything the user said, and isn't worth scrolling to either.
    private func pinSentPrompt() {
        let ids = messages.map(\.id)
        defer { previousMessageIDs = ids }
        let appendedIDs = ChatSendPin.candidateIDs(previous: previousMessageIDs, current: ids)
        guard !appendedIDs.isEmpty,
              let entry = outline.entries.last(where: { $0.kind.isSentByUser && appendedIDs.contains($0.messageID) })
        else { return }
        commands.pin(pieceID: entry.id)
    }
}

/// Which messages a rebuild added that the send-to-top pin may go to.
///
/// By identity rather than position, since a sent row sits where it was
/// sent, so transcript rows can land above it in the same rebuild. Empty
/// on a first build and on a transcript that did not just grow, such as
/// a resume. A transcript row taking over from an optimistic row is that
/// row arriving, not a new send, so while one departs only new optimistic
/// rows count.
nonisolated enum ChatSendPin {
    static func candidateIDs(previous: [String], current: [String]) -> Set<String> {
        guard !previous.isEmpty else { return [] }
        let isTranscriptRow = { (id: String) in !OptimisticRow.isOptimistic(messageID: id) }
        guard current.filter(isTranscriptRow).starts(with: previous.filter(isTranscriptRow)) else { return [] }
        let previousIDs = Set(previous)
        let added = Set(current).subtracting(previousIDs)
        let currentIDs = Set(current)
        let departed = previous.contains { OptimisticRow.isOptimistic(messageID: $0) && !currentIDs.contains($0) }
        return departed ? added.filter { OptimisticRow.isOptimistic(messageID: $0) } : added
    }
}

/// Watches the stream on the list's behalf, so a delta re-runs this empty
/// body rather than the list's.
private struct LiveMessageObserver: View {
    let tabID: UUID?
    let onChange: () -> Void

    var body: some View {
        let session = tabID.flatMap { AgentSessionManager.shared.existingSession(for: $0) }
        // Antigravity streams directly into AntigravityItemStore rather than
        // exposing a trailing `streamingText` value. Reading its revision here
        // keeps this tiny observer invalidated without making ChatMessageList
        // depend on the store or duplicating rows.
        let antigravityRevision = if let tabID, session is AntigravitySession {
            AntigravityItemStore.shared.revision(forTab: tabID)
        } else { -1 }
        Color.clear
            .onChange(of: ChatStreamHandoff.LiveMessage(session: session)) { onChange() }
            .onChange(of: antigravityRevision) { onChange() }
    }
}

/// The jump-to-bottom button, and the only thing that renders from how far the
/// reader has scrolled.
///
/// Its own view so that reading the flag subscribes this body and not
/// `ChatMessageList`'s. Always mounted and shown by opacity: inserting it on
/// demand resized the scroll view, which reported new geometry, which
/// toggled it again.
private struct ChatJumpToBottomButton: View {
    let visibility: JumpButtonVisibility
    let bottomInset: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.system(size: 12, weight: .semibold))
                .padding(9)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular, in: .circle)
        .padding(.bottom, bottomInset + 12)
        .help("Jump to the newest message")
        .plumeID(AccessibilityID.chatJumpToBottomButton, value: visibility.isDetached ? "shown" : "hidden", invoke: action)
        .opacity(visibility.isDetached ? 1 : 0)
        .allowsHitTesting(visibility.isDetached)
    }
}

/// Whether the jump-to-bottom button is showing.
///
/// Observable and passed by reference, so only the button's own body reads the
/// flag. `ChatMessageList` writes it without ever reading it, which is what
/// keeps the list's body off the scroll position.
@MainActor
@Observable
private final class JumpButtonVisibility {
    var isDetached = false
}
