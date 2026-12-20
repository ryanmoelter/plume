import Foundation
import Observation
import Testing
@testable import Plume

struct ChatFindMatcherTests {
    private func source(_ text: String, piece: String = "p", offset: Int = 0) -> ChatFindSource {
        ChatFindSource(pieceID: piece, text: text, offset: offset)
    }

    private func ranges(_ query: String, _ sources: [ChatFindSource]) -> [Range<Int>] {
        ChatFindMatcher.matches(query: query, in: sources).map(\.range)
    }

    @Test func emptyQueryMatchesNothing() {
        #expect(ChatFindMatcher.matches(query: "", in: [source("anything")]).isEmpty)
    }

    @Test func ignoresCase() {
        #expect(ranges("hello", [source("Hello HELLO")]) == [0..<5, 6..<11])
    }

    @Test func ignoresDiacriticsBothWays() {
        #expect(ranges("cafe", [source("un café")]) == [3..<7])
        #expect(ranges("café", [source("a cafe")]) == [2..<6])
    }

    @Test func overlappingOccurrencesResumeAfterEachMatch() {
        #expect(ranges("aa", [source("aaaaa")]) == [0..<2, 2..<4])
    }

    /// 👋 is two UTF-16 units and each CJK character one, so "text" starts at
    /// 2 + 1 + 3 + 1.
    @Test func offsetsCountUTF16() {
        #expect(ranges("text", [source("👋 日本語 text")]) == [7..<11])
        #expect(ranges("本", [source("👋 日本語 text")]) == [4..<5])
    }

    @Test func offsetsStartAtTheSourcesOffset() {
        let found = ChatFindMatcher.matches(
            query: "two",
            in: [source("one two", piece: "a"), source("two", piece: "b", offset: 12)]
        )
        #expect(found == [
            ChatFindMatch(pieceID: "a", range: 4..<7),
            ChatFindMatch(pieceID: "b", range: 12..<15),
        ])
    }

    /// A table's cells are fragments of one piece, each its own source.
    @MainActor
    @Test func fragmentSourcesUseTheSelectionOffsets() throws {
        MarkdownCache.reset()
        let pieces = ChatSelectionFixtures.pieces("| a | b |\n|---|---|\n| one item | two item |")
        let piece = try #require(pieces.first { ChatSelectableText(piece: $0).fragments.count > 1 })
        let text = ChatSelectableText(piece: piece)
        let found = ChatFindMatcher.matches(query: "item", in: ChatFindMatcher.sources(of: piece.id, text))
        #expect(found.count == 2)
        let plain = text.plainText as NSString
        for match in found {
            #expect(plain.substring(with: NSRange(location: match.range.lowerBound, length: match.range.count)) == "item")
        }
    }
}

struct ChatFindCursorTests {
    private let matches = [
        ChatFindMatch(pieceID: "a", range: 0..<1),
        ChatFindMatch(pieceID: "c", range: 0..<1),
        ChatFindMatch(pieceID: "c", range: 5..<6),
        ChatFindMatch(pieceID: "e", range: 0..<1),
    ]
    private let pieceIndex = ["a": 0, "b": 1, "c": 2, "d": 3, "e": 4]

    @Test func initialIndexIsTheFirstMatchAtOrBelowTheStart() {
        #expect(ChatFindCursor.initialIndex(of: matches, pieceIndex: pieceIndex, from: nil) == 0)
        #expect(ChatFindCursor.initialIndex(of: matches, pieceIndex: pieceIndex, from: 1) == 1)
        #expect(ChatFindCursor.initialIndex(of: matches, pieceIndex: pieceIndex, from: 3) == 3)
    }

    @Test func initialIndexWrapsPastTheLastMatch() {
        #expect(ChatFindCursor.initialIndex(of: Array(matches.prefix(3)), pieceIndex: pieceIndex, from: 4) == 0)
        #expect(ChatFindCursor.initialIndex(of: [], pieceIndex: pieceIndex, from: 0) == nil)
    }

    @Test func stepWrapsBothWays() {
        #expect(ChatFindCursor.step(3, by: 1, count: 4) == 0)
        #expect(ChatFindCursor.step(0, by: -1, count: 4) == 3)
        #expect(ChatFindCursor.step(nil, by: -1, count: 4) == 3)
        #expect(ChatFindCursor.step(1, by: 1, count: 0) == nil)
    }

    @Test func carriedKeepsTheSameMatchOrTheNextOne() {
        let current = ChatFindMatch(pieceID: "c", range: 5..<6)
        #expect(ChatFindCursor.carried(current, into: matches, pieceIndex: pieceIndex) == 2)
        let gone = ChatFindMatch(pieceID: "d", range: 0..<1)
        #expect(ChatFindCursor.carried(gone, into: matches, pieceIndex: pieceIndex) == 3)
        let pastTheEnd = ChatFindMatch(pieceID: "e", range: 9..<10)
        #expect(ChatFindCursor.carried(pastTheEnd, into: matches, pieceIndex: pieceIndex) == 0)
    }

    @Test func startIsTheTopPieceWhenTheCorpusHoldsIt() {
        let shown = ["a", "c", "e"]
        #expect(ChatFindCursor.startPieceIndex(topID: "c", shownIDs: shown, pieceIndex: pieceIndex) == 2)
        #expect(ChatFindCursor.startPieceIndex(topID: nil, shownIDs: shown, pieceIndex: pieceIndex) == nil)
    }

    /// "b" through "d" are a collapsed turn's work, hidden behind its toggle
    /// row, so the search must start at "b" rather than at "e".
    @Test func startAtACollapsedTurnsToggleIncludesItsHiddenWork() {
        let shown = ["a", "turn-toggle", "e"]
        #expect(ChatFindCursor.startPieceIndex(topID: "turn-toggle", shownIDs: shown, pieceIndex: pieceIndex) == 1)
        let matches = [ChatFindMatch(pieceID: "c", range: 0..<1), ChatFindMatch(pieceID: "e", range: 0..<1)]
        #expect(ChatFindCursor.initialIndex(of: matches, pieceIndex: pieceIndex, from: 1) == 0)
    }

    @Test func startAtAToggleAboveEveryCorpusPieceIsTheTop() {
        #expect(ChatFindCursor.startPieceIndex(topID: "turn-toggle", shownIDs: ["turn-toggle", "e"], pieceIndex: pieceIndex) == nil)
    }
}

/// Searching finds every match in transcript order, and the current match
/// is picked once per query: a transcript refresh, a rebuild that changes
/// nothing, or a reopen with the same query keeps it.
@MainActor
struct ChatFindModelTests {
    init() { MarkdownCache.reset() }

    private func message(_ id: String, _ role: ChatMessage.Role, _ markdown: String) -> ChatMessage {
        ChatMessage(id: id, role: role, blocks: [.markdown(markdown)], timestamp: nil, isLive: false)
    }

    private func inputs(_ messages: [ChatMessage]) -> ChatFindCorpusInputs {
        ChatFindCorpusInputs(
            messages: messages,
            status: .awaitingReply,
            hiddenToolUseIDs: [],
            expandedAgentMessages: [],
            dimensions: Dimensions(bodySize: 13),
            referenceRevision: 0,
            linkBase: nil,
            teamKeys: [],
            referenceTitle: { _ in nil },
            linearIssueURL: { _ in nil }
        )
    }

    private func model(_ messages: [ChatMessage]) -> ChatFindModel {
        let model = ChatFindModel()
        model.transcriptChanged(inputs(messages))
        return model
    }

    private let transcript = [
        ChatMessage(id: "u1", role: .user, blocks: [.markdown("Find the needle")], timestamp: nil, isLive: false),
        ChatMessage(id: "a1", role: .assistant, blocks: [.markdown("A needle here.\n\nAnother Needle there.")], timestamp: nil, isLive: false),
        ChatMessage(id: "u2", role: .user, blocks: [.markdown("And one more needle")], timestamp: nil, isLive: false),
    ]

    @Test func openingWithAQueryFindsEveryMatchInTranscriptOrder() async {
        let model = model(transcript)
        model.open(query: "needle")
        await model.settle()
        #expect(model.matchCount == 4)
        #expect(model.currentIndex == 0)
        #expect(model.countText == "1 of 4")
        let messageOrder = model.matches.map { $0.pieceID.split(separator: "/").first.map(String.init) }
        #expect(messageOrder == ["u1", "a1", "a1", "u2"])
    }

    @Test func nextAndPreviousWrap() async {
        let model = model(transcript)
        model.open(query: "needle")
        await model.settle()
        model.previous()
        #expect(model.currentIndex == 3)
        model.next()
        #expect(model.currentIndex == 0)
        model.next()
        model.next()
        #expect(model.countText == "3 of 4")
    }

    @Test func focusingAMessageStartsAtItsFirstMatch() async {
        let model = model(transcript)
        model.open(query: "needle", focusingMessageID: "u2")
        await model.settle()
        #expect(model.current?.pieceID.hasPrefix("u2") == true)
    }

    @Test func noMatchesReadsNoResults() async {
        let model = model(transcript)
        model.open(query: "haystack")
        await model.settle()
        #expect(model.matchCount == 0)
        #expect(model.currentIndex == nil)
        #expect(model.countText == "No results")
    }

    @Test func theCountStaysBlankUntilTheQuerysSearchPublishes() async {
        let model = model(transcript)
        model.open(query: "needle")
        #expect(model.countText == "")
        await model.settle()
        #expect(model.countText == "1 of 4")

        model.setQuery("haystack")
        #expect(model.countText == "")
        model.searchNow()
        await model.settle()
        #expect(model.countText == "No results")

        model.close()
        model.open()
        #expect(model.countText == "")
        await model.settle()
        #expect(model.countText == "No results")
    }

    @Test func closingClearsTheMatchesAndKeepsTheQuery() async {
        let model = model(transcript)
        model.open(query: "needle")
        await model.settle()
        model.close()
        #expect(!model.isOpen)
        #expect(model.matchCount == 0)
        #expect(model.query == "needle")
        model.open()
        await model.settle()
        #expect(model.matchCount == 4)
    }

    @Test func reopeningWithTheSameQueryKeepsTheCurrentMatch() async throws {
        let model = model(transcript)
        model.open(query: "needle")
        await model.settle()
        model.next()
        model.next()
        let current = try #require(model.current)
        model.close()
        model.open()
        await model.settle()
        #expect(model.current == current)
        #expect(model.countText == "3 of 4")
    }

    @Test func aTranscriptChangeKeepsTheCurrentMatch() async throws {
        let model = model(transcript)
        model.open(query: "needle")
        await model.settle()
        model.next()
        let current = try #require(model.current)
        model.transcriptChanged(inputs([message("u0", .user, "a needle first")] + transcript))
        model.refreshNow()
        await model.settle()
        #expect(model.matchCount == 5)
        #expect(model.current == current)
    }

    /// The refresh supersedes the search still matching, and must place
    /// the current match the way that search would have.
    @Test func aRefreshDuringASearchKeepsThatSearchsPlacement() async throws {
        let model = model(transcript)
        model.open(query: "needle", focusingMessageID: "u2")
        model.transcriptChanged(inputs(transcript + [message("a2", .assistant, "needle again")]))
        model.refreshNow()
        await model.settle()
        #expect(model.matchCount == 5)
        #expect(model.current?.pieceID.hasPrefix("u2") == true)
    }

    @Test func aRebuildWithTheSameContentSchedulesNoRefresh() async {
        let model = model(transcript)
        model.open(query: "needle")
        await model.settle()
        var searches = 0
        model.didSearch = { searches += 1 }
        model.transcriptChanged(inputs(transcript))
        model.refreshNow()
        await model.settle()
        #expect(searches == 0)
    }

    @Test func aRebuildWhileClosedMarksTheCorpusStaleWithoutComparing() async {
        let model = model(transcript)
        model.open(query: "needle")
        await model.settle()
        model.close()
        model.transcriptChanged(inputs(transcript))
        #expect(model.holdsStaleCorpus)
        model.open()
        await model.settle()
        #expect(!model.holdsStaleCorpus)
        #expect(model.matchCount == 4)
    }

    @Test func steppingMovesOnlyTheCurrentHighlight() async {
        let commands = ChatListCommands()
        let model = model(transcript)
        model.attach(commands)
        model.open(query: "needle")
        await model.settle()
        let byPiece = commands.findHighlights.byPiece
        model.next()
        #expect(commands.findHighlights.current == model.current)
        #expect(commands.findHighlights.current == model.matches[1])
        #expect(commands.findHighlights.byPiece == byPiece)
    }

    @Test func detachingDropsInputsUnlessACorpusIsHeld() {
        let commands = ChatListCommands()
        let model = ChatFindModel()
        model.transcriptChanged(inputs(transcript), from: commands)
        model.detach(commands)
        #expect(!model.holdsInputs)
    }

    /// A remounted list can push its transcript before the old list's
    /// disappearance reaches the model.
    @Test func anOldListDetachingKeepsTheInputsANewerListPushed() async {
        let old = ChatListCommands()
        let new = ChatListCommands()
        let model = ChatFindModel()
        model.attach(old)
        model.transcriptChanged(inputs(transcript), from: old)
        model.transcriptChanged(inputs(transcript), from: new)
        model.detach(old)
        model.attach(new)
        #expect(model.holdsInputs)
        model.open(query: "needle")
        await model.settle()
        #expect(model.matchCount == 4)
    }

    @Test func onlyTheMostRecentlySearchedTabsKeepACorpus() async {
        let tabs = (0...ChatFindModel.retainedCorpusCount).map { _ in UUID() }
        defer { tabs.forEach { ChatFindModel.forget(tabID: $0) } }
        for tab in tabs {
            let model = ChatFindModel.forTab(tab)
            model.transcriptChanged(inputs(transcript))
            model.open(query: "needle")
            await model.settle()
            model.close()
        }
        #expect(!ChatFindModel.forTab(tabs[0]).holdsCorpus)
        #expect(tabs.dropFirst().allSatisfy { ChatFindModel.forTab($0).holdsCorpus })
        #expect(!ChatFindModel.forTab(tabs[0]).holdsInputs)
        #expect(tabs.dropFirst().allSatisfy { ChatFindModel.forTab($0).holdsInputs })
    }

    @Test func fieldFocusIsOwedOncePerRequest() {
        let model = model(transcript)
        model.open()
        #expect(model.wantsFieldFocus)
        model.fieldDidTakeFocus()
        #expect(!model.wantsFieldFocus)
        model.open()
        #expect(model.wantsFieldFocus)
        model.close()
        #expect(!model.wantsFieldFocus)
    }
}

/// Find folds a turn it expanded once the current match leaves it, keeps a
/// turn open while the next match is still in it, never folds a turn the
/// reader opened, and on close leaves the current match's turn to the reader.
@MainActor
struct ChatFindTurnFoldingTests {
    private let tabID = UUID()

    init() { MarkdownCache.reset() }

    private func message(_ id: String, _ role: ChatMessage.Role, _ markdown: String) -> ChatMessage {
        ChatMessage(id: id, role: role, blocks: [.markdown(markdown)], timestamp: nil, isLive: false)
    }

    private var transcript: [ChatMessage] {
        [
            message("u1", .user, "first"),
            message("a1", .assistant, "A needle.\n\nAnother needle."),
            message("u2", .user, "second"),
            message("a2", .assistant, "One more needle."),
            message("u3", .user, "third"),
        ]
    }

    private func toggle(_ key: String, expanded: Bool) -> ChatPiece {
        ChatPiece(
            id: ChatTurnCollapse.toggleID(key), messageID: key, role: .assistant,
            content: .turnToggle(.init(turnKey: key, isExpanded: expanded)), wash: .none
        )
    }

    private func prompt(_ id: String) -> ChatPiece {
        ChatPiece(id: "\(id)/0", messageID: id, role: .user, content: .markdown(.paragraph(id), index: 0), wash: .none)
    }

    /// A list showing both finished turns with their work hidden, unless
    /// `u1Expanded`.
    private func makeModel(u1Expanded: Bool = false) -> (ChatFindModel, ChatListController, ChatListCommands) {
        let controller = ChatListController()
        let pieces = [
            prompt("u1"), toggle("u1", expanded: u1Expanded),
            prompt("u2"), toggle("u2", expanded: false),
            prompt("u3"),
        ]
        controller.update(ChatListInputs(pieces: pieces, tabID: tabID))
        let commands = ChatListCommands()
        commands.controller = controller
        let model = ChatFindModel()
        model.transcriptChanged(corpusInputs)
        model.attach(commands)
        return (model, controller, commands)
    }

    private var overrides: [String: Bool] { ChatTurnExpansion.forTab(tabID).overrides }

    private var corpusInputs: ChatFindCorpusInputs {
        ChatFindCorpusInputs(
            messages: transcript, status: .awaitingReply, hiddenToolUseIDs: [], expandedAgentMessages: [],
            dimensions: Dimensions(bodySize: 13), referenceRevision: 0, linkBase: nil, teamKeys: [],
            referenceTitle: { _ in nil }, linearIssueURL: { _ in nil }
        )
    }

    /// The pieces of a1 that hold a "needle".
    private func a1MatchPieces() async -> [ChatPiece] {
        let probe = ChatFindModel()
        probe.transcriptChanged(corpusInputs)
        probe.open(query: "needle")
        await probe.settle()
        let ids = Set(probe.matches.map(\.pieceID).filter { $0.hasPrefix("a1") })
        return ids.sorted().map { id in
            ChatPiece(id: id, messageID: "a1", role: .assistant, content: .markdown(.paragraph(id), index: 0), wash: .none)
        }
    }

    @Test func steppingOutOfATurnFindOpenedFoldsIt() async {
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        let (model, controller, commands) = makeModel()
        defer { controller.tearDown() }
        _ = commands

        model.open(query: "needle")
        await model.settle()
        #expect(overrides == ["u1": true])

        model.next()
        #expect(overrides == ["u1": true])
        #expect(model.findOpenedTurns == ["u1"])

        model.next()
        #expect(overrides == ["u2": true])
        #expect(model.findOpenedTurns == ["u2"])

        // Back into the turn just folded, which the list has not rebuilt.
        model.previous()
        #expect(overrides == ["u1": true])
        #expect(model.findOpenedTurns == ["u1"])
    }

    @Test func aTurnTheReaderOpenedIsNeverFolded() async {
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        ChatTurnExpansion.forTab(tabID).setExpanded(true, turn: "u1")
        let (model, controller, commands) = makeModel(u1Expanded: true)
        defer { controller.tearDown() }
        _ = commands

        model.open(query: "needle")
        await model.settle()
        model.next()
        model.next()
        #expect(overrides == ["u1": true, "u2": true])
        #expect(model.findOpenedTurns == ["u2"])
    }

    /// The newest turn is open by default; the reader collapsed it by hand.
    @Test func foldingPutsBackATurnTheReaderCollapsed() async {
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        ChatTurnExpansion.forTab(tabID).setExpanded(false, turn: "u1")
        let (model, controller, commands) = makeModel()
        defer { controller.tearDown() }
        _ = commands

        model.open(query: "needle")
        await model.settle()
        #expect(overrides == ["u1": true])

        model.next()
        model.next()
        #expect(overrides == ["u1": false, "u2": true])
        #expect(model.findOpenedTurns == ["u2"])
    }

    @Test func aTurnTheReaderTogglesAfterFindOpenedItIsTheirs() async {
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        let (model, controller, commands) = makeModel()
        defer { controller.tearDown() }
        _ = commands

        model.open(query: "needle")
        await model.settle()
        let expansion = ChatTurnExpansion.forTab(tabID)
        expansion.setExpanded(false, turn: "u1")
        expansion.setExpanded(true, turn: "u1")

        model.next()
        model.next()
        #expect(overrides == ["u1": true, "u2": true])
        #expect(model.findOpenedTurns == ["u2"])

        // Back in u1, find has nothing of its own to fold or reopen.
        model.previous()
        #expect(overrides == ["u1": true])
        #expect(model.findOpenedTurns.isEmpty)
    }

    /// "Another" is only in u1, "more" only in u2.
    @Test func aNewQueryFoldsTheTurnsItsCurrentMatchIsNotIn() async {
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        ChatTurnExpansion.forTab(tabID).setExpanded(false, turn: "u1")
        let (model, controller, commands) = makeModel()
        defer { controller.tearDown() }
        _ = commands

        model.open(query: "another")
        await model.settle()
        #expect(overrides == ["u1": true])

        model.setQuery("more")
        model.searchNow()
        await model.settle()
        #expect(overrides == ["u1": false, "u2": true])
        #expect(model.findOpenedTurns == ["u2"])
    }

    @Test(arguments: ["zebra", ""])
    func aQueryWithNoMatchFoldsEveryTurnFindOpened(query: String) async {
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        ChatTurnExpansion.forTab(tabID).setExpanded(false, turn: "u1")
        let (model, controller, commands) = makeModel()
        defer { controller.tearDown() }
        _ = commands

        model.open(query: "needle")
        await model.settle()
        model.next()
        model.next()
        #expect(overrides == ["u1": false, "u2": true])

        model.setQuery(query)
        model.searchNow()
        await model.settle()
        #expect(model.matchCount == 0)
        #expect(overrides == ["u1": false])
        #expect(model.findOpenedTurns.isEmpty)
    }

    @Test func closingLeavesTheCurrentMatchsTurnToTheReader() async {
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        let (model, controller, commands) = makeModel()
        defer { controller.tearDown() }
        _ = commands

        model.open(query: "needle")
        await model.settle()
        model.close()
        #expect(overrides == ["u1": true])
        #expect(model.findOpenedTurns.isEmpty)

        model.open()
        await model.settle()
        model.next()
        model.next()
        #expect(overrides == ["u1": true, "u2": true])
    }

    /// u1 was folded by find before the close; on reopen the list shows its
    /// work open by default, so landing there expands nothing.
    @Test func aReopenLeavesATurnFindFoldedBeforeTheCloseToTheList() async {
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        let (model, controller, commands) = makeModel()
        defer { controller.tearDown() }
        _ = commands
        let a1Pieces = await a1MatchPieces()

        model.open(query: "needle")
        await model.settle()
        model.next()
        model.next()
        #expect(overrides == ["u2": true])
        model.close()

        controller.update(ChatListInputs(
            pieces: [prompt("u1"), toggle("u1", expanded: true)] + a1Pieces
                + [prompt("u2"), toggle("u2", expanded: true), prompt("u3")],
            tabID: tabID
        ))
        model.open()
        await model.settle()
        model.previous()
        #expect(overrides == ["u2": true])
        #expect(model.findOpenedTurns.isEmpty)
    }

    @Test func steppingWithNoListKeepsTheTurnsFindOpened() async {
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        let (model, controller, commands) = makeModel()
        defer { controller.tearDown() }

        model.open(query: "needle")
        await model.settle()
        #expect(model.findOpenedTurns == ["u1"])

        commands.controller = nil
        model.next()
        #expect(model.findOpenedTurns == ["u1"])
    }

    /// The current match's turn finishes while the bar is open, and the
    /// list collapses it.
    @Test func aRefreshReopensTheCurrentMatchsCollapsedTurn() async {
        defer { ChatTurnExpansion.forget(tabID: tabID) }
        let (model, controller, commands) = makeModel(u1Expanded: true)
        defer { controller.tearDown() }
        _ = commands
        let a1Pieces = await a1MatchPieces()
        controller.update(ChatListInputs(
            pieces: [prompt("u1"), toggle("u1", expanded: true)] + a1Pieces
                + [prompt("u2"), toggle("u2", expanded: false), prompt("u3")],
            tabID: tabID
        ))

        model.open(query: "needle")
        await model.settle()
        #expect(overrides.isEmpty)

        controller.update(ChatListInputs(
            pieces: [prompt("u1"), toggle("u1", expanded: false), prompt("u2"), toggle("u2", expanded: false), prompt("u3")],
            tabID: tabID
        ))
        var changed = corpusInputs
        changed.messages.append(message("a3", .assistant, "done"))
        model.transcriptChanged(changed)
        model.refreshNow()
        await model.settle()
        #expect(overrides == ["u1": true])
        #expect(model.findOpenedTurns == ["u1"])
    }

    /// A live turn shows its work in two steps whatever its override, and
    /// folding drops find's override rather than writing a collapse, so the
    /// finished turn goes back to the default.
    @Test func foldingALiveTurnLeavesItToItsDefault() {
        let expansion = ChatTurnExpansion()
        let messages = [
            message("u1", .user, "go"),
            ChatMessage(id: "a1", role: .assistant, blocks: [.thinking("hm")], timestamp: nil, isLive: true),
        ]
        func showsGroups() -> Bool {
            ChatTurnCollapse.plan(for: messages, status: .working, policy: .init(overrides: expansion.overrides))
                .newest.liveGroup != nil
        }
        #expect(showsGroups())

        #expect(expansion.expandForFind(turn: "u1"))
        #expect(showsGroups())

        #expect(expansion.foldForFind(turn: "u1"))
        #expect(expansion.overrides.isEmpty)
        #expect(showsGroups())
    }

    @Test func aTurnFindOpenedMovesWithItsSentRow() {
        let optimistic = OptimisticSentMessage(
            blocks: [.text("next")], transcriptID: "s1", turnID: nil, earlierRowIDs: [], anchorID: nil, liveAnchorID: nil
        )
        let expansion = ChatTurnExpansion()
        #expect(expansion.expandForFind(turn: optimistic.id))
        let shown = [ChatPiece(
            id: "\(optimistic.id)/0", messageID: optimistic.id, role: .user,
            content: .markdown(.paragraph("next"), index: 0), wash: .none
        )]
        let copy = ChatMessage(id: "u1", role: .user, blocks: [.markdown("next")], timestamp: nil, sentID: "s1")

        #expect(expansion.handOver(departing: [optimistic.message], shown: shown, to: [copy]) == [optimistic.id: "u1"])
        #expect(!expansion.isOpenedByFind(turn: optimistic.id))
        #expect(expansion.isOpenedByFind(turn: "u1"))
        #expect(expansion.foldForFind(turn: "u1"))
        #expect(expansion.overrides.isEmpty)
    }
}

@MainActor
struct ChatFindHighlightStoreTests {
    @Test func distributesRangesIntoExistingAndNewBoxes() {
        let store = ChatSelectionStore()
        let a = store.box(for: "a")
        let b = store.box(for: "b")
        store.setFindMatches(["a": [0..<2, 4..<6], "c": [1..<3]], current: ChatFindMatch(pieceID: "a", range: 4..<6))
        #expect(a.findMatches == [0..<2, 4..<6])
        #expect(a.currentFindMatch == 4..<6)
        #expect(b.findMatches.isEmpty)
        #expect(b.currentFindMatch == nil)
        let c = store.box(for: "c")
        #expect(c.findMatches == [1..<3])
        #expect(c.currentFindMatch == nil)
    }

    @Test func leavesUnchangedBoxesUnwritten() {
        let store = ChatSelectionStore()
        _ = store.box(for: "a")
        let b = store.box(for: "b")
        store.setFindMatches(["a": [0..<2], "b": [0..<2]], current: ChatFindMatch(pieceID: "a", range: 0..<2))
        let bChanged = Flag()
        withObservationTracking {
            _ = b.findMatches
            _ = b.currentFindMatch
        } onChange: {
            bChanged.isSet = true
        }
        store.setFindMatches(["a": [0..<2], "b": [0..<2]], current: ChatFindMatch(pieceID: "a", range: 0..<2))
        #expect(!bChanged.isSet)
    }

    @Test func clearingEmptiesEveryBox() {
        let store = ChatSelectionStore()
        let a = store.box(for: "a")
        store.setFindMatches(["a": [0..<2]], current: ChatFindMatch(pieceID: "a", range: 0..<2))
        store.setFindMatches([:], current: nil)
        #expect(a.findMatches.isEmpty)
        #expect(a.currentFindMatch == nil)
    }
}

private final class Flag: @unchecked Sendable {
    var isSet = false
}

@MainActor
struct ChatFindBarPlacementTests {
    private func placement(width: CGFloat, trailingReserve: CGFloat = 0, pill: CGFloat) -> ChatFindBarPlacement {
        ChatFindBarPlacement(
            width: width, trailingReserve: trailingReserve, topTrailingReserve: pill,
            columnWidth: 640, edgePadding: 12, gap: 10
        )
    }

    @Test func centersAtFullWidthWhenThePaneLeavesRoom() {
        let bar = placement(width: 1200, pill: 60)
        #expect(bar.barWidth == 640)
        #expect(bar.leading == 280)
    }

    @Test func shrinksCenteredBeforeReachingThePane() {
        let bar = placement(width: 700, pill: 52)
        #expect(bar.leading + bar.barWidth <= 700 - 52 - 10)
        #expect(bar.leading == 700 - bar.leading - bar.barWidth)
        #expect(bar.barWidth < 640)
    }

    @Test func movesLeadingOnceItCannotShrinkFurther() {
        let bar = placement(width: 400, pill: 52)
        #expect(bar.barWidth == ChatFindBarPlacement.minimumBarWidth)
        #expect(abs(bar.leading + bar.barWidth - (400 - 52 - 10)) < 0.001)
    }

    @Test func aPinnedPaneOnlyNarrowsTheColumn() {
        let bar = placement(width: 1000, trailingReserve: 300, pill: 0)
        #expect(bar.barWidth == 640)
        #expect(bar.leading == 30)
    }
}
