import Foundation
import Observation

/// What `ChatMessageList` builds its pieces from, so the find corpus can be
/// built from the same transcript with every turn expanded.
struct ChatFindCorpusInputs {
    var messages: [ChatMessage]
    var status: TaskStatus
    var hiddenToolUseIDs: Set<String>
    var expandedAgentMessages: Set<String>
    var dimensions: Dimensions
    var referenceRevision: Int
    var linkBase: URL?
    var teamKeys: Set<String>
    var referenceTitle: (ReferenceTarget) -> String?
    var linearIssueURL: (String) -> URL?
}

/// Find in one chat tab: the bar's state, the matches, and which is current.
///
/// Kept per tab in memory, like `ChatTurnExpansion`, and never persisted.
/// The corpus is built with every turn expanded, because a collapsed turn
/// builds no pieces for its hidden work; it has its own `ChatPieceCache`,
/// since a second turn plan through the tab's own cache would thrash it.
/// The corpus and its cache exist only while the bar is open with a query.
@MainActor
@Observable
final class ChatFindModel {
    private(set) var isOpen = false
    private(set) var query = ""
    private(set) var matchCount = 0
    private(set) var currentIndex: Int?
    /// Bumped to put the keyboard in the field with the query selected.
    private(set) var focusRequest = 0

    @ObservationIgnored private(set) var matches: [ChatFindMatch] = []
    @ObservationIgnored weak var commands: ChatListCommands?
    /// How far down the list the bar covers, measured from the list's top.
    @ObservationIgnored var obstructedTop: CGFloat = 0
    @ObservationIgnored private var inputs: ChatFindCorpusInputs?
    @ObservationIgnored private var corpus: Corpus?
    /// Kept until the next search rebuilds it, so stepping in the meantime
    /// still finds each match's message.
    @ObservationIgnored private var corpusIsStale = false
    @ObservationIgnored private var corpusCache: ChatPieceCache?
    /// Each piece's sources with the content they came from, so a rebuild
    /// re-reads only the pieces that changed.
    @ObservationIgnored private var sourcesByPiece: [String: (content: ChatPiece.Content, sources: [ChatFindSource])] = [:]
    @ObservationIgnored private var pendingSearch: Task<Void, Never>?
    @ObservationIgnored private var pendingRefresh: Task<Void, Never>?
    @ObservationIgnored private var focusMessageID: String?

    static let searchDelay = Duration.milliseconds(100)
    /// A streamed reply rebuilds the list every 100 ms; the corpus follows
    /// at a slower pace.
    static let refreshDelay = Duration.milliseconds(300)

    private struct Corpus {
        var sources: [ChatFindSource] = []
        var pieceIndex: [String: Int] = [:]
        var messageIDs: [String: String] = [:]
        var pieceIDs: Set<String> { Set(pieceIndex.keys) }
    }

    var current: ChatFindMatch? {
        currentIndex.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
    }

    /// "3 of 17", "No results", or empty with no query.
    var countText: String {
        guard !query.isEmpty else { return "" }
        guard let currentIndex, matchCount > 0 else { return "No results" }
        return "\(currentIndex + 1) of \(matchCount)"
    }

    private var isSearching: Bool { isOpen && !query.isEmpty }

    // MARK: - Per tab

    private static var byTab: [UUID: ChatFindModel] = [:]

    static func forTab(_ tabID: UUID) -> ChatFindModel {
        if let existing = byTab[tabID] { return existing }
        let model = ChatFindModel()
        byTab[tabID] = model
        return model
    }

    static func forget(tabID: UUID) {
        byTab.removeValue(forKey: tabID)
    }

    // MARK: - Commands

    /// Opens the bar, or puts the keyboard back in it with the query
    /// selected. A `query` replaces the current one and searches at once;
    /// `focusingMessageID` makes the first match in that message current
    /// rather than the first one below the reader.
    func open(query newQuery: String? = nil, focusingMessageID: String? = nil) {
        let wasOpen = isOpen
        isOpen = true
        focusRequest += 1
        focusMessageID = focusingMessageID
        if let newQuery, newQuery != query {
            query = newQuery
            search(repositioning: true)
        } else if !wasOpen || focusingMessageID != nil {
            search(repositioning: true)
        }
    }

    /// Keeps the query for the next open, as a browser does.
    func close() {
        guard isOpen else { return }
        isOpen = false
        pendingSearch?.cancel()
        pendingSearch = nil
        pendingRefresh?.cancel()
        pendingRefresh = nil
        dropCorpus()
        setMatches([], current: nil)
        commands?.focusComposer()
    }

    func setQuery(_ newQuery: String) {
        guard newQuery != query else { return }
        query = newQuery
        pendingSearch?.cancel()
        pendingSearch = Task { [weak self] in
            try? await Task.sleep(for: Self.searchDelay)
            guard !Task.isCancelled else { return }
            self?.pendingSearch = nil
            self?.search(repositioning: true)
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
            search(repositioning: true)
            return
        }
        guard let index = ChatFindCursor.step(currentIndex, by: delta, count: matches.count) else { return }
        setMatches(matches, current: index)
        revealCurrent()
    }

    // MARK: - From the list

    /// The list's handle, from a freshly mounted list.
    func attach(_ commands: ChatListCommands) {
        self.commands = commands
        commands.setFindHighlights(ChatFindHighlights(matches: matches, current: current))
    }

    /// Called on every rebuild of the list's pieces. Cheap while the bar is
    /// closed: the inputs are only kept for the next open.
    func transcriptChanged(_ inputs: ChatFindCorpusInputs) {
        self.inputs = inputs
        corpusIsStale = true
        guard isSearching, pendingRefresh == nil else { return }
        pendingRefresh = Task { [weak self] in
            try? await Task.sleep(for: Self.refreshDelay)
            guard !Task.isCancelled, let self else { return }
            pendingRefresh = nil
            search(repositioning: false)
        }
    }

    // MARK: - Searching

    /// `repositioning` picks the current match afresh, for a new query;
    /// otherwise the current match stays where it is as the transcript
    /// changes, and the viewport is left alone.
    private func search(repositioning: Bool) {
        guard isSearching else {
            dropCorpus()
            setMatches([], current: nil)
            return
        }
        let corpus = currentCorpus()
        let found = ChatFindMatcher.matches(query: query, in: corpus.sources)
        let index: Int?
        if repositioning {
            if let focusMessageID, let inMessage = found.firstIndex(where: { corpus.messageIDs[$0.pieceID] == focusMessageID }) {
                index = inMessage
            } else {
                let start = ChatFindCursor.startPieceIndex(
                    topID: commands?.topPieceID,
                    shownIDs: commands?.shownPieceIDs ?? [],
                    pieceIndex: corpus.pieceIndex
                )
                index = ChatFindCursor.initialIndex(of: found, pieceIndex: corpus.pieceIndex, from: start)
            }
            focusMessageID = nil
        } else {
            index = ChatFindCursor.carried(current, into: found, pieceIndex: corpus.pieceIndex)
        }
        setMatches(found, current: index)
        if repositioning { revealCurrent() }
    }

    private func setMatches(_ found: [ChatFindMatch], current index: Int?) {
        matches = found
        if matchCount != found.count { matchCount = found.count }
        if currentIndex != index { currentIndex = index }
        commands?.setFindHighlights(ChatFindHighlights(matches: found, current: current))
    }

    private func revealCurrent() {
        guard let match = current, let commands else { return }
        let isShown = commands.shownPieceIDs.contains(match.pieceID)
        let turnKey = isShown ? nil : (corpus?.messageIDs[match.pieceID]).flatMap { messageID in
            inputs.flatMap { ChatTurnCollapse.turnKey(containing: messageID, in: $0.messages) }
        }
        commands.revealMatch(match, turnKey: turnKey, obstructedTop: obstructedTop)
    }

    private func dropCorpus() {
        corpus = nil
        corpusCache = nil
        sourcesByPiece = [:]
    }

    private func currentCorpus() -> Corpus {
        if let corpus, !corpusIsStale { return corpus }
        corpusIsStale = false
        guard let inputs else { return Corpus() }
        let cache = corpusCache ?? ChatPieceCache()
        corpusCache = cache
        let pieces = cache.pieces(
            for: inputs.messages,
            status: inputs.status,
            hiddenToolUseIDs: inputs.hiddenToolUseIDs,
            expandedAgentMessages: inputs.expandedAgentMessages,
            turns: .empty,
            dimensions: inputs.dimensions,
            referenceRevision: inputs.referenceRevision,
            linkBase: inputs.linkBase,
            teamKeys: inputs.teamKeys,
            referenceTitle: inputs.referenceTitle,
            linearIssueURL: inputs.linearIssueURL
        )
        var built = Corpus()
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
        return built
    }
}

#if DEBUG
extension ChatFindModel {
    /// Seeds the corpus without a list, for tests.
    func searchNow() {
        pendingSearch?.cancel()
        pendingSearch = nil
        search(repositioning: true)
    }
}
#endif
