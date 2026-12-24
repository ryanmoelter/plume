import Foundation
import Observation

/// What `ChatMessageList` builds its pieces from, so the find corpus can be
/// built from the same transcript with every turn expanded.
struct ChatFindCorpusInputs {
    var messages: [ChatMessage]
    var status: TaskStatus
    var hiddenToolUseIDs: Set<String>
    var expandedAgentMessages: Set<String>
    var expandedUserMessages: Set<String> = []
    var dimensions: Dimensions
    var referenceRevision: Int
    var linkBase: URL?
    var teamKeys: Set<String>
    var referenceTitle: (ReferenceTarget) -> String?
    var linearIssueURL: (String) -> URL?

    /// Everything but the closures, which `referenceRevision` stands for.
    /// A rebuild that only expands a turn or moves the viewport changes
    /// nothing here, so the open bar's corpus survives it.
    func hasSameContent(as other: ChatFindCorpusInputs) -> Bool {
        status == other.status
            && referenceRevision == other.referenceRevision
            && dimensions == other.dimensions
            && linkBase == other.linkBase
            && teamKeys == other.teamKeys
            && hiddenToolUseIDs == other.hiddenToolUseIDs
            && expandedAgentMessages == other.expandedAgentMessages
            && expandedUserMessages == other.expandedUserMessages
            && messages == other.messages
    }
}

/// The searchable text of a transcript, as a value the matcher can take
/// off the main actor.
nonisolated struct ChatFindCorpus {
    var sources: [ChatFindSource] = []
    var pieceIndex: [String: Int] = [:]
    var messageIDs: [String: String] = [:]
}

/// Find in one chat tab: the bar's state, the matches, and which is current.
///
/// Kept per tab in memory and never persisted. The corpus is built with
/// every turn expanded, because a collapsed turn builds no pieces for its
/// hidden work; it has its own `ChatPieceCache`, since a second turn plan
/// through the tab's own cache would thrash it. The corpus and its cache
/// outlive a close, so a reopen re-reads only what changed, but only the
/// most recently searched tabs keep theirs. Matching runs off the main actor.
///
/// Only a new query, or a reopen whose current match has gone, picks the
/// current match afresh. Every other search keeps it.
@MainActor
@Observable
final class ChatFindModel {
    private(set) var isOpen = false
    private(set) var query = ""
    private(set) var matchCount = 0
    private(set) var currentIndex: Int?
    /// The query the published matches belong to. Nil before any search
    /// publishes, and after a close clears them.
    private(set) var searchedQuery: String?
    /// Bumped to put the keyboard in the field with the query selected.
    private(set) var focusRequest = 0

    @ObservationIgnored private(set) var matches: [ChatFindMatch] = []
    @ObservationIgnored private var tabID: UUID?
    @ObservationIgnored weak var commands: ChatListCommands?
    /// How far down the list the bar covers, measured from the list's top.
    @ObservationIgnored var obstructedTop: CGFloat = 0
    /// Called each time a search publishes its matches.
    @ObservationIgnored var didSearch: (() -> Void)?
    @ObservationIgnored private var handledFocusRequest = 0
    @ObservationIgnored private var inputs: ChatFindCorpusInputs?
    /// The list that pushed `inputs`.
    @ObservationIgnored private weak var inputsOwner: ChatListCommands?
    @ObservationIgnored private var corpus: ChatFindCorpus?
    /// Kept until the next search rebuilds it, so stepping in the meantime
    /// still finds each match's message.
    @ObservationIgnored private var corpusIsStale = false
    @ObservationIgnored private var corpusCache: ChatPieceCache?
    /// Each piece's sources with the content they came from, so a rebuild
    /// re-reads only the pieces that changed.
    @ObservationIgnored private var sourcesByPiece: [String: (content: ChatPiece.Content, sources: [ChatFindSource])] = [:]
    @ObservationIgnored private var pendingSearch: Task<Void, Never>?
    @ObservationIgnored private var pendingRefresh: Task<Void, Never>?
    @ObservationIgnored private var searchJob: Task<Void, Never>?
    /// Bumped for every search, so only the latest one publishes.
    @ObservationIgnored private var generation = 0
    /// How the next search to publish picks the current match. Nil keeps it.
    @ObservationIgnored private var pendingPlacement: Placement?
    /// The current match when the bar last closed, for a reopen.
    @ObservationIgnored private var closedCurrent: ChatFindMatch?
    /// Collapsed turns find expanded to show the current match. Each folds
    /// again once the current match leaves it, unless the reader has
    /// toggled it since.
    @ObservationIgnored private var openedTurns: Set<String> = []
    /// Turns find folded again. The list may show one open until it
    /// rebuilds, so a match there reopens it whatever the list shows.
    @ObservationIgnored private var foldedTurns: Set<String> = []
    /// The message an `open` asked to land on before this tab's list had
    /// shown its transcript, as when a search result selects a task. Placed
    /// once the list is attached and the transcript has loaded.
    @ObservationIgnored private var pendingLanding: String?
    /// Whether `pendingRefresh` is the landing's search rather than a refresh.
    @ObservationIgnored private var landingScheduled = false
    #if DEBUG
    @ObservationIgnored private(set) var searchesStarted = 0
    @ObservationIgnored private(set) var revealedPieceIDs: [String] = []
    #endif

    static let searchDelay = Duration.milliseconds(100)
    /// A streamed reply rebuilds the list every 100 ms; the corpus follows
    /// at a slower pace.
    static let refreshDelay = Duration.milliseconds(300)

    /// Worked out when the search starts, from the viewport the reader was
    /// looking at, so a scroll or rebuild while matching cannot move it.
    private enum Placement {
        /// The first match at or after this corpus index; nil is the top.
        case fromPiece(Int?)
        case inMessage(String, otherwise: Int?)
        case keeping(ChatFindMatch, otherwise: Int?)
    }

    var current: ChatFindMatch? {
        currentIndex.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
    }

    /// "3 of 17", "No results", or empty with no query or while the
    /// query's search is still to publish.
    var countText: String {
        guard !query.isEmpty, searchedQuery == query else { return "" }
        guard let currentIndex, matchCount > 0 else { return "No results" }
        return "\(currentIndex + 1) of \(matchCount)"
    }

    /// Whether the field still owes the last `focusRequest` the keyboard.
    var wantsFieldFocus: Bool { isOpen && handledFocusRequest < focusRequest }

    func fieldDidTakeFocus() {
        handledFocusRequest = focusRequest
    }

    private var isSearching: Bool { isOpen && !query.isEmpty }

    // MARK: - Per tab

    private static var byTab: [UUID: ChatFindModel] = [:]
    /// Tabs holding a corpus, most recently searched last.
    private static var corpusTabs: [UUID] = []
    static let retainedCorpusCount = 4

    static func forTab(_ tabID: UUID) -> ChatFindModel {
        if let existing = byTab[tabID] { return existing }
        let model = ChatFindModel()
        model.tabID = tabID
        byTab[tabID] = model
        return model
    }

    static func forget(tabID: UUID) {
        byTab.removeValue(forKey: tabID)
        corpusTabs.removeAll { $0 == tabID }
    }

    private static func didBuildCorpus(for tabID: UUID) {
        corpusTabs.removeAll { $0 == tabID }
        corpusTabs.append(tabID)
        var index = 0
        while corpusTabs.count > retainedCorpusCount, index < corpusTabs.count - 1 {
            let oldest = corpusTabs[index]
            // An open bar is searching it; the next tab over gives way instead.
            if byTab[oldest]?.isOpen == true {
                index += 1
                continue
            }
            corpusTabs.remove(at: index)
            byTab[oldest]?.dropCorpus()
            if byTab[oldest]?.commands == nil { byTab[oldest]?.inputs = nil }
        }
    }

    // MARK: - Commands

    /// Opens the bar, or puts the keyboard back in it with the query
    /// selected. A `query` replaces the current one and searches at once;
    /// `focusingMessageID` makes the first match in that message current
    /// rather than the first one below the reader. Reopening with the same
    /// query keeps the match that was current when the bar closed.
    func open(query newQuery: String? = nil, focusingMessageID: String? = nil, takesFocus: Bool = true) {
        let wasOpen = isOpen
        isOpen = true
        if takesFocus { focusRequest += 1 }
        let isNewQuery = newQuery.map { $0 != query } ?? false
        if let newQuery { query = newQuery }
        if let focusingMessageID {
            pendingLanding = focusingMessageID
            search(placing: { .inMessage(focusingMessageID, otherwise: $0) })
        } else if isNewQuery {
            search(placing: { .fromPiece($0) })
        } else if !wasOpen {
            let kept = closedCurrent
            search(placing: { start in kept.map { .keeping($0, otherwise: start) } ?? .fromPiece(start) })
        }
        closedCurrent = nil
    }

    /// Keeps the query for the next open, as a browser does.
    func close(focusingComposer: Bool = true) {
        guard isOpen else { return }
        pendingLanding = nil
        landingScheduled = false
        closedCurrent = current
        // The reader is looking at the current match, so its turn stays
        // open, and becomes theirs.
        foldOpenedTurns(except: current.flatMap(turnKey(of:)), holding: current?.pieceID)
        commands?.releaseFindTurns(openedTurns)
        openedTurns.removeAll()
        // By the next open the list has rebuilt, and shows each fold.
        foldedTurns.removeAll()
        isOpen = false
        handledFocusRequest = focusRequest
        pendingSearch?.cancel()
        pendingSearch = nil
        pendingRefresh?.cancel()
        pendingRefresh = nil
        cancelSearchJob()
        setMatches([], current: nil)
        commands?.cancelTextReveal()
        if focusingComposer { commands?.focusComposer() }
    }

    func setQuery(_ newQuery: String) {
        guard newQuery != query else { return }
        query = newQuery
        closedCurrent = nil
        pendingLanding = nil
        if landingScheduled {
            pendingRefresh?.cancel()
            pendingRefresh = nil
            landingScheduled = false
        }
        commands?.cancelTextReveal()
        pendingSearch?.cancel()
        pendingSearch = Task { [weak self] in
            try? await Task.sleep(for: Self.searchDelay)
            guard !Task.isCancelled else { return }
            self?.pendingSearch = nil
            self?.search(placing: { .fromPiece($0) })
        }
    }

    /// Opens the bar when it is closed, so ⌘G with nothing to step through
    /// still leads somewhere.
    func next() { step(by: 1) }
    func previous() { step(by: -1) }

    private func step(by delta: Int) {
        guard isOpen else {
            open()
            return
        }
        if pendingSearch != nil {
            pendingSearch?.cancel()
            pendingSearch = nil
            search(placing: { .fromPiece($0) })
            return
        }
        // The search in flight places and reveals the match itself.
        guard pendingPlacement == nil else { return }
        guard let index = ChatFindCursor.step(currentIndex, by: delta, count: matches.count) else { return }
        currentIndex = index
        commands?.setCurrentFindMatch(current)
        revealCurrent(direction: delta >= 0 ? .forward : .backward)
    }

    // MARK: - From the list

    /// The list's handle, from a freshly mounted list.
    func attach(_ commands: ChatListCommands) {
        self.commands = commands
        commands.setFindHighlights(ChatFindHighlights(matches: matches, current: current))
        if inputs != nil { landIfPending() }
    }

    /// The list went away. Its transcript is pushed again on the next mount,
    /// so only a tab holding a corpus keeps its inputs, to tell whether that
    /// corpus is still current. Inputs a newer list pushed stay: its mount
    /// can run before the old list's disappearance.
    func detach(_ commands: ChatListCommands) {
        if self.commands === commands { self.commands = nil }
        guard corpus == nil, inputsOwner == nil || inputsOwner === commands else { return }
        inputs = nil
    }

    /// Called on every rebuild of the list's pieces. Cheap while the bar is
    /// closed: the inputs are kept for the next open, which rebuilds the
    /// corpus from them.
    func transcriptChanged(_ inputs: ChatFindCorpusInputs, from owner: ChatListCommands? = nil) {
        let isUnchanged = isOpen && self.inputs?.hasSameContent(as: inputs) == true
        self.inputs = inputs
        inputsOwner = owner
        if !isUnchanged { corpusIsStale = true }
        if landIfPending() || isUnchanged { return }
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        guard isSearching, pendingRefresh == nil else { return }
        pendingRefresh = Task { [weak self] in
            try? await Task.sleep(for: Self.refreshDelay)
            guard !Task.isCancelled, let self else { return }
            pendingRefresh = nil
            search(placing: nil)
        }
    }

    // MARK: - Searching

    /// Builds the corpus if the transcript changed, then matches off the
    /// main actor. `placing` turns the reader's starting corpus index into
    /// how the result picks its current match; nil keeps the current one,
    /// and leaves the viewport alone.
    private func search(placing: ((Int?) -> Placement)?) {
        guard isSearching else {
            cancelSearchJob()
            setMatches([], current: nil)
            if isOpen, placing != nil { foldOpenedTurns(except: nil, holding: nil) }
            return
        }
        #if DEBUG
        searchesStarted += 1
        #endif
        let searchesAttachedList = commands != nil && inputsOwner === commands
        let corpus = currentCorpus()
        if let placing {
            pendingPlacement = placing(ChatFindCursor.startPieceIndex(
                topID: commands?.topPieceID,
                shownIDs: commands?.shownPieceIDs ?? [],
                pieceIndex: corpus.pieceIndex
            ))
        }
        generation += 1
        let searched = generation
        let query = query
        let sources = corpus.sources
        searchJob?.cancel()
        searchJob = Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) {
                ChatFindMatcher.matches(query: query, in: sources)
            }.value
            guard let self, searched == generation else { return }
            searchJob = nil
            // A newer query is waiting out its delay.
            guard query == self.query else { return }
            publish(found, for: query, in: corpus, fromAttachedList: searchesAttachedList)
        }
    }

    /// Searches for the pending landing after the list's current update, so
    /// the list holds the pieces the reveal scrolls to. A landing already on
    /// its way is left to finish, or a streaming reply would restart it on
    /// every rebuild; if it misses, `publish` lands again.
    @discardableResult
    private func landIfPending(after delay: Duration? = nil) -> Bool {
        guard pendingLanding != nil, isSearching, commands != nil else { return false }
        if landingScheduled { return true }
        if case .inMessage = pendingPlacement, searchJob != nil { return true }
        pendingRefresh?.cancel()
        landingScheduled = true
        pendingRefresh = Task { [weak self] in
            if let delay { try? await Task.sleep(for: delay) }
            guard let self, !Task.isCancelled else { return }
            pendingRefresh = nil
            landingScheduled = false
            guard let landing = pendingLanding else { return }
            search(placing: { .inMessage(landing, otherwise: $0) })
        }
        return true
    }

    /// The corpus matches the transcript the attached list last pushed, so
    /// a landing that missed it will miss for good.
    private var corpusShowsAttachedTranscript: Bool {
        commands != nil && inputsOwner === commands && !corpusIsStale && inputs?.messages.isEmpty == false
    }

    /// `fromAttachedList` is whether `corpus` came from the attached list's
    /// own transcript, so a landing that missed waits for a streamed reply
    /// to settle rather than search again at once.
    private func publish(_ found: [ChatFindMatch], for query: String, in corpus: ChatFindCorpus, fromAttachedList: Bool) {
        let placement = pendingPlacement
        pendingPlacement = nil
        if case let .inMessage(target, _) = placement, pendingLanding == target {
            let landed = found.contains { corpus.messageIDs[$0.pieceID] == target }
            if (landed && commands != nil) || corpusShowsAttachedTranscript { pendingLanding = nil }
        }
        let index: Int?
        switch placement {
        case nil:
            index = ChatFindCursor.carried(current, into: found, pieceIndex: corpus.pieceIndex)
        case let .fromPiece(start):
            index = ChatFindCursor.initialIndex(of: found, pieceIndex: corpus.pieceIndex, from: start)
        case let .inMessage(messageID, start):
            index = found.firstIndex { corpus.messageIDs[$0.pieceID] == messageID }
                ?? ChatFindCursor.initialIndex(of: found, pieceIndex: corpus.pieceIndex, from: start)
        case let .keeping(match, start):
            index = found.firstIndex(of: match)
                ?? ChatFindCursor.initialIndex(of: found, pieceIndex: corpus.pieceIndex, from: start)
        }
        setMatches(found, current: index)
        if searchedQuery != query { searchedQuery = query }
        if placement != nil { revealCurrent() } else { keepCurrentTurnOpen() }
        didSearch?()
        // A transcript change during a landing scheduled no refresh.
        guard corpusIsStale else { return }
        let delay = fromAttachedList ? Self.refreshDelay : nil
        if pendingLanding == nil || !landIfPending(after: delay) { scheduleRefresh() }
    }

    private func cancelSearchJob() {
        generation += 1
        searchJob?.cancel()
        searchJob = nil
        pendingPlacement = nil
    }

    private func setMatches(_ found: [ChatFindMatch], current index: Int?) {
        matches = found
        if found.isEmpty, index == nil, searchedQuery != nil { searchedQuery = nil }
        if matchCount != found.count { matchCount = found.count }
        if currentIndex != index { currentIndex = index }
        commands?.setFindHighlights(ChatFindHighlights(matches: found, current: current))
    }

    /// With no current match, folds every turn find opened.
    private func revealCurrent(direction: ChatTextRevealDirection? = nil) {
        guard let commands else { return }
        openedTurns = commands.turnsOpenedByFind(among: openedTurns)
        guard let match = current else {
            foldOpenedTurns(except: nil, holding: nil)
            return
        }
        #if DEBUG
        revealedPieceIDs.append(match.pieceID)
        #endif
        let turnKey = turnKey(of: match)
        let reopening = turnKey.map(foldedTurns.contains) ?? false
        foldOpenedTurns(except: turnKey, holding: match.pieceID)
        let isShown = commands.shownPieceIDs.contains(match.pieceID)
        let expanded = commands.revealMatch(
            match,
            turnKey: isShown && !reopening ? nil : turnKey,
            group: group(hiding: match, turn: turnKey),
            reopening: reopening,
            direction: direction,
            obstructedTop: obstructedTop
        )
        guard let turnKey else { return }
        foldedTurns.remove(turnKey)
        if expanded { openedTurns.insert(turnKey) }
    }

    /// A refresh can finish the turn holding the current match, which
    /// collapses it. Opens it again without moving the viewport.
    private func keepCurrentTurnOpen() {
        guard let commands, let match = current, let turnKey = turnKey(of: match),
              commands.expandTurnForFind(turnKey, group: group(hiding: match, turn: turnKey)) else { return }
        foldedTurns.remove(turnKey)
        openedTurns.insert(turnKey)
    }

    private func group(hiding match: ChatFindMatch, turn key: String?) -> String? {
        guard key != nil, let messageID = corpus?.messageIDs[match.pieceID], let inputs else { return nil }
        return ChatTurnCollapse.groupID(hiding: match.pieceID, messageID: messageID, in: inputs.messages)
    }

    private func turnKey(of match: ChatFindMatch) -> String? {
        guard let messageID = corpus?.messageIDs[match.pieceID], let inputs else { return nil }
        return ChatTurnCollapse.turnKey(containing: messageID, in: inputs.messages)
    }

    /// Folds every turn find opened but `kept`, holding `pieceID` in place
    /// on screen.
    private func foldOpenedTurns(except kept: String?, holding pieceID: String?) {
        var folding = openedTurns
        if let kept { folding.remove(kept) }
        guard !folding.isEmpty else { return }
        openedTurns.subtract(folding)
        foldedTurns.formUnion(commands?.foldFindTurns(folding, holding: pieceID) ?? [])
    }

    private func dropCorpus() {
        corpus = nil
        corpusCache = nil
        sourcesByPiece = [:]
    }

    private func currentCorpus() -> ChatFindCorpus {
        if let corpus, !corpusIsStale { return corpus }
        corpusIsStale = false
        guard let inputs else { return ChatFindCorpus() }
        let cache = corpusCache ?? ChatPieceCache()
        corpusCache = cache
        let pieces = cache.pieces(
            for: inputs.messages,
            status: inputs.status,
            hiddenToolUseIDs: inputs.hiddenToolUseIDs,
            expandedAgentMessages: inputs.expandedAgentMessages,
            expandedUserMessages: inputs.expandedUserMessages,
            turns: .empty,
            dimensions: inputs.dimensions,
            referenceRevision: inputs.referenceRevision,
            linkBase: inputs.linkBase,
            teamKeys: inputs.teamKeys,
            referenceTitle: inputs.referenceTitle,
            linearIssueURL: inputs.linearIssueURL
        )
        var built = ChatFindCorpus()
        var kept: [String: (content: ChatPiece.Content, sources: [ChatFindSource])] = [:]
        for (index, piece) in pieces.enumerated() where piece.selectableLength > 0 {
            let sources: [ChatFindSource]
            if let known = sourcesByPiece[piece.id], known.content == piece.content {
                sources = known.sources
            } else {
                sources = ChatFindMatcher.sources(of: piece.id, ChatSelectableText(piece: piece))
            }
            kept[piece.id] = (piece.content, sources)
            built.sources.append(contentsOf: sources)
            built.pieceIndex[piece.id] = index
            built.messageIDs[piece.id] = piece.messageID
        }
        sourcesByPiece = kept
        corpus = built
        if let tabID { Self.didBuildCorpus(for: tabID) }
        return built
    }
}

extension ChatFindModel {
    /// Follows `ChatTurnExpansion.handOver` when a transcript copy replaces
    /// the sent row a turn was keyed by.
    func moveTurns(_ moved: [String: String]) {
        for (old, new) in moved {
            if openedTurns.remove(old) != nil { openedTurns.insert(new) }
            if foldedTurns.remove(old) != nil { foldedTurns.insert(new) }
        }
    }
}

#if DEBUG
extension ChatFindModel {
    /// Searches for the current query now, as a new query does.
    func searchNow() {
        pendingSearch?.cancel()
        pendingSearch = nil
        search(placing: { .fromPiece($0) })
    }

    /// Runs the refresh a transcript change scheduled, now.
    func refreshNow() {
        guard let pendingRefresh else { return }
        pendingRefresh.cancel()
        self.pendingRefresh = nil
        landingScheduled = false
        search(placing: nil)
    }

    var holdsCorpus: Bool { corpus != nil }
    var holdsPendingLanding: Bool { pendingLanding != nil }

    /// Returns once no landing or refresh is scheduled or searching.
    func settleLanding() async {
        while true {
            if let pendingRefresh {
                await pendingRefresh.value
            } else if searchJob != nil {
                await settle()
            } else {
                return
            }
        }
    }
    /// Returns once a scheduled refresh or landing has started its search.
    func runScheduledRefresh() async {
        if let pendingRefresh { await pendingRefresh.value }
    }
    var holdsInputs: Bool { inputs != nil }
    var holdsStaleCorpus: Bool { corpus != nil && corpusIsStale }
    var findOpenedTurns: Set<String> { openedTurns }

    /// Returns once no search is in flight.
    func settle() async {
        while let job = searchJob {
            await job.value
            if searchJob == job { return }
        }
    }
}
#endif
