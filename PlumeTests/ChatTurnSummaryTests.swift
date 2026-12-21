import Foundation
import Testing
@testable import Plume

private nonisolated final class StubTurnSummaryModel: TurnSummaryModel, @unchecked Sendable {
    private let lock = NSLock()
    private var _availability: TurnSummaryAvailability = .available
    private var _replies: [Result<String, any Error>] = []
    private var _digests: [String] = []
    let contextSize: Int

    init(contextSize: Int = 4096) {
        self.contextSize = contextSize
    }

    var availability: TurnSummaryAvailability {
        get { lock.withLock { _availability } }
        set { lock.withLock { _availability = newValue } }
    }

    /// Answered in order; the last one repeats.
    var replies: [Result<String, any Error>] {
        get { lock.withLock { _replies } }
        set { lock.withLock { _replies = newValue } }
    }

    var digests: [String] { lock.withLock { _digests } }
    private var _ranOnMainThread = false
    var ranOnMainThread: Bool { lock.withLock { _ranOnMainThread } }

    private static func isMainThread() -> Bool { Thread.isMainThread }

    func tokenCount(for text: String) async throws -> Int {
        ChatTurnDigest.estimatedTokens(text)
    }

    private var _finished: [Bool] = []
    var finished: [Bool] { lock.withLock { _finished } }

    func summarize(digest: String, mode: TurnSummaryMode, isFinished: Bool, bulletLimit: Int) async throws -> String {
        let onMain = Self.isMainThread()
        let reply = lock.withLock { () -> Result<String, any Error> in
            _ranOnMainThread = _ranOnMainThread || onMain
            _digests.append(digest)
            _finished.append(isFinished)
            let reply = _replies.first ?? .success("- Did the work")
            if _replies.count > 1 { _replies.removeFirst() }
            return reply
        }
        return try reply.get()
    }
}

private struct StubFailure: Error {}

/// The turn summary: the digest a turn reduces to and how it is trimmed;
/// the model's reply cleaned for a row; and the per-tab store, which shows
/// today's label with the setting off or the model unavailable, lands one
/// line only once a turn finishes, throttles bullets on a live turn and
/// asks again only when the work changed, and never asks twice for a turn
/// it already summarized.
@MainActor
struct ChatTurnSummaryTests {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    private final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    private func message(
        _ id: String,
        _ role: ChatMessage.Role,
        _ blocks: [ChatBlock],
        stop: String? = nil,
        isLive: Bool = false
    ) -> ChatMessage {
        ChatMessage(id: id, role: role, blocks: blocks, timestamp: start, stopReason: stop, isLive: isLive)
    }

    private func call(_ id: String, _ name: String = "Read", detail: String? = "a.swift", description: String? = nil, result: String? = nil) -> ChatBlock {
        .toolCall(ToolCall(
            id: id,
            name: name,
            summary: ToolCallSummary(name: name, detail: detail, description: description, descriptionIsModelWritten: description != nil),
            input: .json("{}"),
            result: result
        ))
    }

    private var liveTurn: [ChatMessage] {
        [
            message("u1", .user, [.markdown("Fix the flaky login test")]),
            message("a1", .assistant, [.thinking("hm"), call("t1", result: "ok")])
        ]
    }

    private var finishedTurn: [ChatMessage] {
        liveTurn + [message("a2", .assistant, [.markdown("Fixed the race.")], stop: "end_turn")]
    }

    private func plan(_ messages: [ChatMessage], status: TaskStatus, expanded: Bool = false) -> ChatTurnCollapse.Plan {
        ChatTurnCollapse.plan(
            for: messages,
            status: status,
            policy: ChatTurnCollapse.Policy(overrides: expanded ? ["u1": true] : [:])
        )
    }

    private func toggle(of plan: ChatTurnCollapse.Plan) -> ChatTurnCollapse.Toggle? {
        plan.toggle(before: "a1")
    }

    private func makeStore(
        _ model: StubTurnSummaryModel,
        clock: Clock? = nil,
        scheduled: ((TimeInterval) -> Void)? = nil
    ) -> ChatTurnSummaries {
        let clock = clock ?? Clock(start)
        let store = ChatTurnSummaries(model: model, now: { clock.now }, schedule: { delay, _ in scheduled?(delay) })
        store.setVisiblePieceIDs([ChatTurnCollapse.toggleID("u1"), "a1/0/group"])
        return store
    }

    /// Annotates a working plan of `messages`, waits for any summary it
    /// asked for, and returns the live group.
    @discardableResult
    private func annotateLive(
        _ store: ChatTurnSummaries,
        _ messages: [ChatMessage],
        mode: TurnSummaryMode = .bullets
    ) async -> ChatTurnCollapse.Group? {
        var built = plan(messages, status: .working)
        store.annotate(&built, messages: messages, mode: mode)
        store.commit()
        await store.idle()
        built = plan(messages, status: .working)
        store.annotate(&built, messages: messages, mode: mode)
        store.commit()
        return built.newest.liveGroup
    }

    /// Annotates a plan of `messages` and waits for any summary it asked for.
    @discardableResult
    private func annotate(
        _ store: ChatTurnSummaries,
        _ messages: [ChatMessage],
        status: TaskStatus,
        mode: TurnSummaryMode
    ) async -> ChatTurnCollapse.Toggle? {
        var built = plan(messages, status: status)
        store.annotate(&built, messages: messages, mode: mode)
        store.commit()
        await store.idle()
        built = plan(messages, status: status)
        store.annotate(&built, messages: messages, mode: mode)
        store.commit()
        return toggle(of: built)
    }

    // MARK: - Digest

    @Test func theDigestNamesTheRequestEachStepAndTheReply() {
        let messages = [
            message("u1", .user, [.markdown("Fix   the\nbuild")]),
            message("a1", .assistant, [
                .thinking("private"),
                .markdown("Looking at the log."),
                call("t1", "Bash", detail: "npm test", description: "Run the unit tests"),
                call("t2")
            ]),
            message("i1", .user, [.markdown("Also check lint")]),
            message("a2", .assistant, [call("t3", "Grep", detail: "TODO"), .markdown("All green now.")], stop: "end_turn")
        ]
        let entries = ChatTurnDigest.entries(opener: messages[0], work: messages[1...])
        #expect(ChatTurnDigest.render(entries) == """
            Request: Fix the build
            Said: Looking at the log.
            Step: Run the unit tests
            Step: Read: a.swift
            Input: Also check lint
            Step: Grep: TODO
            Final reply: All green now.
            """)
    }

    @Test func aTurnWithNoStepsHasNothingToSummarize() {
        let messages = [message("u1", .user, [.markdown("Hi")]), message("a1", .assistant, [.thinking("hm"), .markdown("Hello")])]
        #expect(ChatTurnDigest.entries(opener: messages[0], work: messages[1...]).isEmpty)
    }

    @Test func longTextIsTrimmed() {
        let long = String(repeating: "word ", count: 200)
        let messages = [message("u1", .user, [.markdown(long)]), message("a1", .assistant, [call("t1")])]
        let request = ChatTurnDigest.entries(opener: messages[0], work: messages[1...])[0]
        #expect(request.text.count <= ChatTurnDigest.requestLimit + 1)
        #expect(request.text.hasSuffix("…"))
    }

    @Test func overBudgetTheOldestStepsGoFirst() async throws {
        var entries = [ChatTurnDigest.Entry(kind: .request, text: "Fix it")]
        entries += (0..<50).map { ChatTurnDigest.Entry(kind: .tool, text: "Read: file\($0).swift") }
        entries.append(ChatTurnDigest.Entry(kind: .reply, text: "Done"))
        let text = try await ChatTurnDigest.fitted(entries, budget: 60, count: { ChatTurnDigest.estimatedTokens($0) })
        let lines = text.split(separator: "\n").map(String.init)
        #expect(ChatTurnDigest.estimatedTokens(text) <= 60)
        #expect(lines.first == "Request: Fix it")
        #expect(lines[1] == ChatTurnDigest.omittedLine)
        #expect(lines.last == "Final reply: Done")
        #expect(lines[lines.count - 2] == "Step: Read: file49.swift")
        #expect(!text.contains("file0.swift"))
    }

    @Test func aDigestWithinBudgetIsWhole() async throws {
        let entries = [ChatTurnDigest.Entry(kind: .request, text: "Fix it"), ChatTurnDigest.Entry(kind: .tool, text: "Read")]
        let text = try await ChatTurnDigest.fitted(entries, budget: 1_000, count: { ChatTurnDigest.estimatedTokens($0) })
        #expect(text == ChatTurnDigest.render(entries))
    }

    /// A live turn lists only the calls that answered. Its request and its
    /// prose, which name steps still to come, stay out.
    @Test func aLiveDigestListsOnlyWhatIsDone() {
        let messages = [
            message("u1", .user, [.markdown("Run four checks")]),
            message("a1", .assistant, [call("t1", "Bash", detail: "make lint", result: "ok"), call("t2", "Bash", detail: "make test")]),
            message("i1", .user, [.markdown("Also check lint")]),
            message("a2", .assistant, [.markdown("Now I'll remove d3.")])
        ]
        let entries = ChatTurnDigest.entries(opener: messages[0], work: messages[1...], isFinished: false)
        #expect(ChatTurnDigest.render(entries) == "Done: Bash: make lint")
        let nothingDone = [messages[0], message("a1", .assistant, [call("t1", "Bash", detail: "make lint")])]
        #expect(ChatTurnDigest.entries(opener: nothingDone[0], work: nothingDone[1...], isFinished: false).isEmpty)
    }

    /// A live turn's work is summarized on its live group, and the model
    /// hears that it is still running, so live bullets get instructions
    /// that keep to what is done.
    @Test func aLiveGroupIsSummarizedAsWorkInProgress() async {
        let model = StubTurnSummaryModel()
        model.replies = [.success("- Read a.swift")]
        let store = makeStore(model)
        let group = await annotateLive(store, liveTurn)
        #expect(group?.summary == .bullets(["Read a.swift"]))
        #expect(model.finished == [false])
        #expect(model.digests.first?.contains("Done: Read: a.swift") == true)
        #expect(model.digests.first?.contains("Fix the flaky login test") == false)
        #expect(group.map { ChatTurnRow.controlValue(of: $0) }?.hasSuffix(", summary: Read a.swift") == true)
    }

    @Test func aLiveGroupGetsNoOneLine() async {
        let model = StubTurnSummaryModel()
        let store = makeStore(model)
        let group = await annotateLive(store, liveTurn, mode: .oneLine)
        #expect(group?.summary == nil)
        #expect(model.digests.isEmpty)
    }

    /// Text between runs settles the run before it, which then reads as
    /// a finished turn does. Its digest ends with the run, so it never
    /// names a final reply.
    @Test func aSettledGroupGetsOneLine() async {
        let model = StubTurnSummaryModel()
        model.replies = [.success("Read the test")]
        let store = makeStore(model)
        store.setVisiblePieceIDs(["a1/0/group"])
        let messages = liveTurn + [
            message("a2", .assistant, [.markdown("Now the fix.")]),
            message("a3", .assistant, [call("t2", detail: "b.swift")], isLive: true)
        ]
        var built = plan(messages, status: .working)
        store.annotate(&built, messages: messages, mode: .oneLine)
        store.commit()
        await store.idle()
        built = plan(messages, status: .working)
        store.annotate(&built, messages: messages, mode: .oneLine)
        let settled = built.member("a1")?.groups[0]
        #expect(settled?.summary == .oneLine("Read the test"))
        #expect(settled.map { ChatTurnRow.controlValue(of: $0) } == "collapsed: Worked for 0s, summary: Read the test")
        #expect(model.finished == [true])
        #expect(model.digests.first?.contains("Final reply") == false)
        #expect(model.digests.first?.contains("Now the fix") == false)
    }

    @Test func theSplitterPlacesBulletsAfterACollapsedGroup() {
        let messages = liveTurn
        var built = plan(messages, status: .working)
        built.newest.updateLiveGroup { $0.summary = .bullets(["Read a.swift"]) }
        let ids = ChatPieceSplitter.pieces(
            for: messages, status: .working, hiddenToolUseIDs: [], turns: built, dimensions: Dimensions(bodySize: 13)
        ).map(\.id)
        let groupIndex = ids.firstIndex(of: "a1/0/group")
        #expect(groupIndex.map { ids[$0 + 1] } == "a1/0/group/summary")
    }

    @Test func everyStepOfAFinishedTurnReachesTheModel() async {
        let model = StubTurnSummaryModel()
        let store = makeStore(model)
        let messages = [
            message("u1", .user, [.markdown("List, count and read the scratch files")]),
            message("a1", .assistant, [call("t1", "Bash", description: "List scratch files", result: "ok")]),
            message("a2", .assistant, [call("t2", "Bash", description: "Count scratch files", result: "4")]),
            message("a3", .assistant, [call("t3", detail: "notes.txt", result: "TODO")]),
            message("a4", .assistant, [.markdown("Four files.")], stop: "end_turn")
        ]
        await annotate(store, messages, status: .awaitingReply, mode: .oneLine)
        #expect(model.digests == ["""
            Request: List, count and read the scratch files
            Step: List scratch files
            Step: Count scratch files
            Step: Read: notes.txt
            Final reply: Four files.
            """])
    }

    @Test func theTurnBeforeAQuestionEndsByAsking() async {
        let model = StubTurnSummaryModel()
        let store = makeStore(model)
        var ask = ToolCall(id: "q1", name: "AskUserQuestion", summary: ToolCallSummary(name: "AskUserQuestion", detail: nil), input: .json("{}"))
        ask.interactive = .questions([.init(header: "Pick", question: "A or B?", multiSelect: false, options: [])])
        let messages = [
            message("u1", .user, [.markdown("Run pwd, then ask me A or B")]),
            message("a1", .assistant, [call("t1", "Bash", description: "Print working directory", result: "/tmp")], stop: "tool_use"),
            message("a2", .assistant, [.toolCall(ask)], stop: "tool_use")
        ]
        await annotate(store, messages, status: .questionAsked, mode: .oneLine)
        #expect(model.digests.first?.hasSuffix("Ended: asked the user a question") == true)
        #expect(model.digests.first?.contains("stopped first") == false)
    }

    /// The model copies an example's nouns into turns that never touched
    /// them, so no instruction may quote an example phrase.
    @Test func theInstructionsQuoteNoExample() {
        for instructions in [
            OnDeviceTurnSummaryModel.oneLineInstructions,
            OnDeviceTurnSummaryModel.bulletsInstructions(limit: 4),
            OnDeviceTurnSummaryModel.liveBulletsInstructions
        ] {
            #expect(!instructions.contains("such as"))
            #expect(!instructions.contains("e.g."))
            let quoted = instructions.split(separator: "\"", omittingEmptySubsequences: false).enumerated()
                .filter { $0.offset.isMultiple(of: 2) == false }.map(\.element)
            #expect(quoted.allSatisfy { !$0.contains(/[A-Za-z] [A-Za-z]/) }, "\(quoted)")
        }
    }

    @Test func repeatedCallsShareAStep() {
        let messages = [
            message("u1", .user, [.markdown("Fix it")]),
            message("a1", .assistant, [call("t1", "Edit"), call("t2", "Edit"), call("t3", "Edit"), call("t4")]),
            message("a2", .assistant, [.markdown("Fixed.")], stop: "end_turn")
        ]
        #expect(ChatTurnDigest.render(ChatTurnDigest.entries(opener: messages[0], work: messages[1...])) == """
            Request: Fix it
            Step: Edit: a.swift (3 times)
            Step: Read: a.swift
            Final reply: Fixed.
            """)
    }

    @Test func labelsDropTheWorktreeAndMCPPrefix() {
        let bash = ToolCall(
            id: "t1", name: "Bash",
            summary: ToolCallSummary(name: "Bash", input: ["command": .string("cd \"/Users/me/My Repo\" && git status")]),
            input: .json("{}")
        )
        let mcp = ToolCall(
            id: "t2", name: "mcp__plume-linear__save_issue",
            summary: ToolCallSummary(name: "mcp__plume-linear__save_issue"),
            input: .json(#"{"id": "PLUME-1", "title": "Add a surface"}"#),
            didFail: true
        )
        #expect(ChatTurnDigest.label(of: bash) == "Bash: git status")
        #expect(ChatTurnDigest.label(of: mcp) == "plume-linear save issue: Add a surface")
        let messages = [message("u1", .user, [.markdown("Go")]), message("a1", .assistant, [.toolCall(mcp)])]
        #expect(ChatTurnDigest.render(ChatTurnDigest.entries(opener: messages[0], work: messages[1...])).contains("Add a surface (failed)"))
    }

    @Test func aPatternDescriptionGivesWayToTheDigestsLabel() {
        let read = ToolCall(
            id: "t1", name: "Read",
            summary: ToolCallSummary(name: "Read", input: ["file_path": .string("/a/b.swift"), "offset": .number(40), "limit": .number(80)]),
            input: .json("{}")
        )
        let described = ToolCall(
            id: "t2", name: "Bash",
            summary: ToolCallSummary(name: "Bash", input: ["command": .string("make"), "description": .string("Build the app")]),
            input: .json("{}")
        )
        #expect(ChatTurnDigest.label(of: read) == "Read: b.swift")
        #expect(ChatTurnDigest.label(of: described) == "Build the app")
    }

    @Test func summariesNeedCollapsedTurns() {
        #expect(TurnSummaryMode.bullets.effective(collapsesTurns: false) == .off)
        #expect(TurnSummaryMode.bullets.effective(collapsesTurns: true) == .bullets)
    }

    /// An interrupted turn writes no closing prose, and without saying so
    /// the model reports its last step as done.
    @Test func aTurnThatStoppedSaysSo() {
        let messages = [message("u1", .user, [.markdown("Release")]), message("a1", .assistant, [call("t1")], stop: "tool_use")]
        let lines = ChatTurnDigest.render(ChatTurnDigest.entries(opener: messages[0], work: messages[1...])).split(separator: "\n")
        #expect(lines.last == "Final reply: none, the turn stopped first")
    }

    /// A turn that hands over with a question or a plan was not cut off,
    /// though its last row stopped for `tool_use`.
    @Test func aTurnEndedByAskingSaysSoRatherThanStopped() {
        let messages = [message("u1", .user, [.markdown("Ask me")]), message("a1", .assistant, [call("t1", result: "ok")], stop: "tool_use")]
        for (asked, line) in [(ChatTurnDigest.Ask.question, "Ended: asked the user a question"), (.plan, "Ended: presented a plan for the user to approve")] {
            let lines = ChatTurnDigest.render(ChatTurnDigest.entries(opener: messages[0], work: messages[1...], asked: asked))
                .split(separator: "\n")
            #expect(lines.last.map(String.init) == line)
            #expect(!lines.contains("Final reply: none, the turn stopped first"))
        }
    }

    /// A Stop hook sent the agent on after its reply, and it ended on a
    /// call. The reply the row keeps is the digest's final reply too.
    @Test func aStopHookContinuationKeepsTheReplyBeforeIt() {
        let messages = [
            message("u1", .user, [.markdown("Release")]),
            message("a1", .assistant, [call("t1", result: "ok"), .markdown("Released 0.22.")], stop: "end_turn"),
            message("a2", .assistant, [call("t2", detail: "b.swift", result: "ok")], stop: "tool_use")
        ]
        let lines = ChatTurnDigest.render(ChatTurnDigest.entries(opener: messages[0], work: messages[1...])).split(separator: "\n")
        #expect(lines.contains("Final reply: Released 0.22."))
        #expect(!lines.contains("Final reply: none, the turn stopped first"))
        let fold = ChatTurnCollapse.fold(of: messages[1...], replyIsFinal: true)
        #expect(fold.hiddenBlocks["a1"] == [0])
    }

    @Test func aTurnThatEndedWithoutProseSaysNothingOfIt() {
        let messages = [
            message("u1", .user, [.markdown("Release")]),
            message("a1", .assistant, [call("t1")]),
            message("a2", .assistant, [], stop: "end_turn")
        ]
        let lines = ChatTurnDigest.render(ChatTurnDigest.entries(opener: messages[0], work: messages[1...])).split(separator: "\n")
        #expect(lines == ["Request: Release", "Step: Read: a.swift"])
    }

    @Test func anInterruptedTurnSaysSo() {
        let messages = [
            message("u1", .user, [.markdown("Release")]),
            message("a1", .assistant, [call("t1")], stop: "end_turn")
        ]
        let entries = ChatTurnDigest.entries(opener: messages[0], work: messages[1...], isInterrupted: true)
        let lines = ChatTurnDigest.render(entries).split(separator: "\n")
        #expect(lines.last == "Final reply: none, the turn stopped first")
    }

    @Test func aCommandLabelDropsAQuotedCd() {
        func label(_ command: String) -> String {
            ChatTurnDigest.label(of: ToolCall(
                id: "b", name: "Bash", summary: ToolCallSummary(name: "Bash", detail: command), input: .json("{}")
            ))
        }
        #expect(label("cd '/a b' && make") == "Bash: make")
        #expect(label("cd \"/a b\" && make") == "Bash: make")
    }

    @Test func aCodexMCPCallReadsAsServerAndTool() {
        let call = ToolCall(
            id: "m", name: "mcp__linear__get_issue",
            summary: ToolCallSummary(name: "MCP", detail: "linear.get_issue"),
            input: .json(#"{"id":"PLUME-1"}"#)
        )
        #expect(ChatTurnDigest.label(of: call) == "linear get issue: PLUME-1")
    }

    @Test func injectedInputReadsAsWhatItIs() {
        let notification = "<task-notification><task-id>a1</task-id><summary>Agent \"Explore\" finished</summary></task-notification>"
        let messages = [
            message("u1", .user, [.injected(.taskNotification, text: notification)]),
            message("a1", .assistant, [call("t1", "Skill", detail: "roadmap")]),
            message("i1", .user, [.injected(.skill(name: "roadmap"), text: "Base directory for this skill: /x")]),
            message("a2", .assistant, [call("t2"), .markdown("Done.")], stop: "end_turn")
        ]
        #expect(ChatTurnDigest.render(ChatTurnDigest.entries(opener: messages[0], work: messages[1...])) == """
            Request: Background task finished: Agent "Explore" finished
            Step: Skill: roadmap
            Step: Read: a.swift
            Final reply: Done.
            """)
    }

    /// A few steps get a bullet each; past that, the cap never falls as steps
    /// grow, and never exceeds six.
    @Test func codexStepsReadLikeClaudes() {
        let messages = [
            message("u1", .user, [.markdown("Run it")]),
            message("a1", .assistant, [
                call("t1", "Bash", detail: "Bash(cd /repo && swift test)"),
                call("t2", "Read", detail: "Read(file.swift)")
            ], stop: "end_turn")
        ]
        let lines = ChatTurnDigest.render(ChatTurnDigest.entries(opener: messages[0], work: messages[1...]))
        #expect(lines.contains("Step: Bash: swift test"))
        #expect(lines.contains("Step: Read: file.swift"))
    }

    @Test func aTurnStoppedEarlyIsInterruptedOrStoppedForAReason() {
        func noReply(stop: String?, isInterrupted: Bool = false) -> Bool {
            let messages = [message("u1", .user, [.markdown("Go")]), message("a1", .assistant, [call("t1")], stop: stop)]
            let entries = ChatTurnDigest.entries(opener: messages[0], work: messages[1...], isInterrupted: isInterrupted)
            return entries.contains { $0.kind == .noReply }
        }
        #expect(noReply(stop: "end_turn", isInterrupted: true))
        #expect(noReply(stop: "max_tokens"))
        #expect(!noReply(stop: nil))
        #expect(!noReply(stop: "end_turn"))
    }

    /// A group's run stops where text takes over, so the text after it is
    /// not a final reply and its stop is not the turn's.
    @Test func aRunThatDoesNotEndInAReplyNamesNone() {
        let messages = [
            message("u1", .user, [.markdown("Go")]),
            message("a1", .assistant, [call("t1", result: "ok"), .markdown("Halfway.")], stop: "max_tokens")
        ]
        let entries = ChatTurnDigest.entries(opener: messages[0], work: messages[1...], isFinished: true, endsInReply: false)
        #expect(!entries.contains { $0.kind == .reply || $0.kind == .noReply })
        #expect(ChatTurnDigest.entries(opener: messages[0], work: messages[1...], isFinished: true).contains { $0.kind == .reply })
    }

    @Test func theBulletCapComesFromTheUntrimmedStepsAndLimitsTheReply() async {
        let steps = (0..<40).map { call("t\($0)", "Read", detail: "Sources/Feature/Module/Deeply/Nested/file\($0).swift") }
        let messages = [message("u1", .user, [.markdown("Go")]), message("a1", .assistant, steps, stop: "end_turn")]
        let model = StubTurnSummaryModel(contextSize: 400)
        model.replies = [.success((1...9).map { "- Did thing \($0)" }.joined(separator: "\n"))]
        let outcome = await ChatTurnSummaryJob.run(
            opener: messages[0], work: messages[1...], mode: .bullets, model: model, previousHash: nil
        )
        guard case .summary(_, .bullets(let bullets)) = outcome else {
            Issue.record("no bullets: \(outcome)")
            return
        }
        #expect(!model.digests[0].contains("file0.swift"))
        #expect(bullets.count == 6)
    }

    @Test func aBulletLimitCapsTheReply() {
        let reply = (1...9).map { "- Did thing \($0)" }.joined(separator: "\n")
        #expect(TurnSummaryReply.bullets(reply, limit: 2).count == 2)
        #expect(TurnSummaryReply.bullets(reply).count == 6)
    }

    @Test func boldStrippingLeavesGlobsAlone() {
        #expect(TurnSummaryReply.oneLine("Edited src/**/Chat/**/*.swift") == "Edited src/**/Chat/**/*.swift")
        #expect(TurnSummaryReply.oneLine("Matched **/Chat/** files") == "Matched **/Chat/** files")
        #expect(TurnSummaryReply.oneLine("**Done**") == "Done")
        #expect(TurnSummaryReply.oneLine("Marked **Done**, finally") == "Marked Done, finally")
    }

    @Test func theBulletLimitShrinksWithTheTurn() {
        func limit(_ steps: Int) -> Int {
            OnDeviceTurnSummaryModel.bulletLimit(forDigest: (0..<steps).map { "Step: s\($0)" }.joined(separator: "\n"))
        }
        #expect([0, 1, 3, 4, 7, 8, 16, 24, 32, 100].map(limit) == [1, 1, 3, 3, 3, 3, 4, 5, 6, 6])
        let limits = (1...120).map(limit)
        #expect(zip(limits, limits.dropFirst()).allSatisfy { $0 <= $1 })
    }

    // MARK: - Replies

    @Test func aOneLineReplyLosesItsDressing() {
        #expect(TurnSummaryReply.oneLine("Summary: \"fixed the flaky login test.\"\nMore") == "Fixed the flaky login test")
        #expect(TurnSummaryReply.oneLine("  \n") == nil)
    }

    /// Backticks go wherever they are; only a final period goes, and quotes
    /// only when they wrap the whole line.
    @Test func cleaningStripsOnlyBoldPairs() {
        #expect(TurnSummaryReply.oneLine("Fixed **the login** bug") == "Fixed the login bug")
        #expect(TurnSummaryReply.oneLine("Edited **/*.swift files") == "Edited **/*.swift files")
    }

    @Test func cleaningKeepsWhatIsInsideTheLine() {
        #expect(TurnSummaryReply.oneLine("Ran `npm test` and fixed .env loading.") == "Ran npm test and fixed .env loading")
        #expect(TurnSummaryReply.oneLine("`make` passed after bumping v1.2.") == "Make passed after bumping v1.2")
        #expect(TurnSummaryReply.oneLine("`swift test`") == "Swift test")
        #expect(TurnSummaryReply.oneLine("\"Fixed it\".") == "Fixed it")
        #expect(TurnSummaryReply.oneLine("Waiting on CI...") == "Waiting on CI...")
        #expect(TurnSummaryReply.bullets("- Edited `a.swift` and `b.swift`.") == ["Edited a.swift and b.swift"])
    }

    @Test func bulletsLoseTheirMarkersAndRepeats() {
        let reply = "Here is what happened:\n- read the tests\n* Read the tests\n2. fixed the race.\n• Ran tests\n- - a\n- b\n- c\n- d"
        #expect(TurnSummaryReply.bullets(reply) == ["Read the tests", "Fixed the race", "Ran tests", "A", "B", "C"])
    }

    @Test func boldAndQuestionsAreNoSummary() {
        #expect(TurnSummaryReply.bullets("- **Checked** the footer") == ["Checked the footer"])
        #expect(TurnSummaryReply.oneLine("Did the agent fix the footer?") == nil)
    }

    @Test func bulletsDropASummaryLine() {
        let reply = "- Created d1 and d2\n- Summary: Created d1 and d2, and removed d3"
        #expect(TurnSummaryReply.bullets(reply) == ["Created d1 and d2"])
    }

    @Test func bulletsDropLinesAboutTheProcess() {
        let reply = """
            - Awaiting next call
            - Using Bash tool sequentially with specified parameters
            - Waiting for the build
            - Checked alpha
            """
        #expect(TurnSummaryReply.bullets(reply) == ["Checked alpha"])
        #expect(TurnSummaryReply.bullets("- Ran the tool installer\n- Fixed the tooltip") == ["Ran the tool installer", "Fixed the tooltip"])
    }

    @Test func aReplyOfOnlyProcessKeepsTheLastBullets() async {
        let model = StubTurnSummaryModel()
        model.replies = [.success("- Read a.swift")]
        let clock = Clock(start)
        let store = makeStore(model, clock: clock)
        await annotateLive(store, liveTurn)

        clock.now = start.addingTimeInterval(21)
        model.replies = [.success("- Awaiting next call")]
        var grown = liveTurn
        grown.append(message("a3", .assistant, [call("t2", detail: "b.swift", result: "ok")]))
        let group = await annotateLive(store, grown)
        #expect(model.digests.count == 2)
        #expect(group?.summary == .bullets(["Read a.swift"]))
    }

    /// The model echoes steps the log never lists, so a live bullet must
    /// share a telling word with a done step. "Check" is in every label, so
    /// it backs nothing.
    @Test func liveBulletsKeepOnlyStepsThatAreDone() {
        let labels = ["Check alpha", "Check beta", "Check gamma"]
        let reply = ["Checked alpha", "Checked beta", "Checked gamma", "Checked delta", "Checked epsilon"]
        #expect(TurnSummaryReply.bullets(reply, backedBy: labels) == ["Checked alpha", "Checked beta", "Checked gamma"])
        #expect(TurnSummaryReply.bullets(["Linted the code", "Read b.swift", "Updated the README"], backedBy: ["Bash: make lint", "Read: b.swift"])
            == ["Linted the code", "Read b.swift"])
    }

    @Test func aLiveReplyOfOnlyFutureStepsKeepsTheLastBullets() async {
        let model = StubTurnSummaryModel()
        model.replies = [.success("- Read a.swift")]
        let clock = Clock(start)
        let store = makeStore(model, clock: clock)
        await annotateLive(store, liveTurn)

        clock.now = start.addingTimeInterval(21)
        model.replies = [.success("- Deployed the release")]
        var grown = liveTurn
        grown.append(message("a3", .assistant, [call("t2", detail: "b.swift", result: "ok")]))
        let group = await annotateLive(store, grown)
        #expect(model.digests.count == 2)
        #expect(group?.summary == .bullets(["Read a.swift"]))
    }

    // MARK: - Job

    @Test func anOverflowTrimsHarderOnce() async {
        let model = StubTurnSummaryModel()
        model.replies = [.failure(TurnSummaryError.contextSizeExceeded), .success("Fixed it")]
        let messages = finishedTurn
        let outcome = await ChatTurnSummaryJob.run(
            opener: messages[0], work: messages[1...], mode: .oneLine, model: model, previousHash: nil
        )
        guard case .summary(_, let display) = outcome else {
            Issue.record("expected a summary, got \(outcome)")
            return
        }
        #expect(display == .oneLine("Fixed it"))
        #expect(model.digests.count == 2)
    }

    @Test func anUnchangedDigestSkipsTheModel() async {
        let model = StubTurnSummaryModel()
        let messages = finishedTurn
        let hash = ChatTurnDigest.render(ChatTurnDigest.entries(opener: messages[0], work: messages[1...])).hashValue
        let outcome = await ChatTurnSummaryJob.run(
            opener: messages[0], work: messages[1...], mode: .oneLine, model: model, previousHash: hash
        )
        #expect(outcome == .unchanged)
        #expect(model.digests.isEmpty)
    }

    // MARK: - Store

    @Test func offShowsTodaysLabel() async {
        let model = StubTurnSummaryModel()
        let store = makeStore(model)
        let toggle = await annotate(store, finishedTurn, status: .awaitingReply, mode: .off)
        #expect(toggle?.summary == nil)
        #expect(model.digests.isEmpty)
        #expect(toggle.map { ChatTurnRow.controlValue(of: $0) } == "collapsed: Worked for 0s")
    }

    @Test func oneLineLandsOnlyOnceTheTurnFinishes() async {
        let model = StubTurnSummaryModel()
        model.replies = [.success("Fixed the flaky login test")]
        let store = makeStore(model)
        let live = await annotate(store, liveTurn, status: .working, mode: .oneLine)
        #expect(live?.summary == nil)
        #expect(model.digests.isEmpty)

        let finished = await annotate(store, finishedTurn, status: .awaitingReply, mode: .oneLine)
        #expect(finished?.summary == .oneLine("Fixed the flaky login test"))
        #expect(model.digests.count == 1)
        #expect(finished.map { ChatTurnRow.controlValue(of: $0) }
            == "collapsed: Worked for 0s, summary: Fixed the flaky login test")
    }

    /// The turn has its row while its reply still streams, and every chunk
    /// changes its work. The one ask waits for the whole reply, and is a
    /// finished turn's though the tab still reads working.
    @Test func aStreamingReplyIsSummarizedOnceItEnds() async {
        let model = StubTurnSummaryModel()
        model.replies = [.success("Fixed the flaky login test")]
        let store = makeStore(model)
        for text in ["Fixed", "Fixed the", "Fixed the race"] {
            let streaming = liveTurn + [message("a2", .assistant, [.markdown(text)], stop: "end_turn", isLive: true)]
            let toggle = await annotate(store, streaming, status: .working, mode: .oneLine)
            #expect(toggle != nil)
            #expect(toggle?.summary == nil)
        }
        #expect(store.requestCount == 0)

        let toggle = await annotate(store, finishedTurn, status: .working, mode: .oneLine)
        #expect(toggle?.summary == .oneLine("Fixed the flaky login test"))
        #expect(model.finished == [true])
    }

    /// A group off screen keeps its summary for when it is scrolled to, and
    /// a group scrolled to before the next rebuild is asked about.
    @Test func onlyVisibleGroupsOfAnExpandedTurnAreRead() async {
        let model = StubTurnSummaryModel()
        model.replies = [.success("Read the test")]
        let store = makeStore(model)
        let messages = finishedTurn + [
            message("u2", .user, [.markdown("Now the docs")]),
            message("b1", .assistant, [call("t9", detail: "README.md", result: "ok")])
        ]
        func annotated() -> ChatTurnCollapse.Plan {
            var built = plan(messages, status: .awaitingReply, expanded: true)
            store.annotate(&built, messages: messages, mode: .oneLine)
            store.commit()
            return built
        }
        store.setVisiblePieceIDs([])
        _ = annotated()
        #expect(store.candidateKeys == ["u2"])
        store.setVisiblePieceIDs(["a1/0/group"])
        #expect(store.candidateKeys == ["u2", "a1/0/group"])
        await store.idle()
        store.setVisiblePieceIDs([])
        #expect(annotated().member("a1")?.groups[0]?.summary == .oneLine("Read the test"))
        #expect(store.candidateKeys == ["u2"])
    }

    @Test func aTurnOffScreenIsNotAskedAbout() async {
        let model = StubTurnSummaryModel()
        let store = makeStore(model)
        store.setVisiblePieceIDs([])
        let toggle = await annotate(store, finishedTurn, status: .awaitingReply, mode: .oneLine)
        #expect(toggle?.summary == nil)
        #expect(model.digests.isEmpty)

        store.setVisiblePieceIDs([ChatTurnCollapse.toggleID("u1")])
        await store.idle()
        #expect(model.digests.count == 1)
    }

    @Test func bulletsFollowALiveGroupAtMostEveryInterval() async {
        let model = StubTurnSummaryModel()
        model.replies = [.success("- Read a.swift")]
        let clock = Clock(start)
        var delays: [TimeInterval] = []
        let store = makeStore(model, clock: clock, scheduled: { delays.append($0) })

        let first = await annotateLive(store, liveTurn)
        #expect(first?.summary == .bullets(["Read a.swift"]))
        #expect(model.digests.count == 1)

        clock.now = start.addingTimeInterval(5)
        var grown = liveTurn
        grown.append(message("a3", .assistant, [call("t2", detail: "b.swift", result: "ok")]))
        await annotateLive(store, grown)
        #expect(model.digests.count == 1)
        #expect(delays == [15])

        clock.now = start.addingTimeInterval(21)
        model.replies = [.success("- Read a.swift\n- Read b.swift")]
        let later = await annotateLive(store, grown)
        #expect(model.digests.count == 2)
        #expect(later?.summary == .bullets(["Read a.swift", "Read b.swift"]))
    }

    @Test func finishingAsksAtOnceInsideTheInterval() async {
        let model = StubTurnSummaryModel()
        let clock = Clock(start)
        let store = makeStore(model, clock: clock)
        await annotateLive(store, liveTurn)
        clock.now = start.addingTimeInterval(3)
        await annotate(store, finishedTurn, status: .awaitingReply, mode: .bullets)
        #expect(model.digests.count == 2)
    }

    @Test func workThatLeavesTheDigestAloneIsNotSummarizedAgain() async {
        let model = StubTurnSummaryModel()
        model.replies = [.success("- Read a.swift")]
        let clock = Clock(start)
        let store = makeStore(model, clock: clock)
        await annotateLive(store, liveTurn)
        clock.now = start.addingTimeInterval(30)
        var thought = liveTurn
        thought.append(message("a3", .assistant, [.thinking("more")]))
        let group = await annotateLive(store, thought)
        #expect(store.requestCount == 2)
        #expect(model.digests.count == 1)
        #expect(group?.summary == .bullets(["Read a.swift"]))
    }

    /// A result lands inside its call's block, so only counting answered
    /// calls notices it.
    @Test func aCallAnsweringAsksForBulletsAgain() async {
        let model = StubTurnSummaryModel()
        let clock = Clock(start)
        let store = makeStore(model, clock: clock)
        let pending = liveTurn + [message("a3", .assistant, [call("t2", detail: "b.swift")])]
        await annotateLive(store, pending)
        #expect(model.digests.count == 1)

        clock.now = start.addingTimeInterval(21)
        let answered = liveTurn + [message("a3", .assistant, [call("t2", detail: "b.swift", result: "ok")])]
        await annotateLive(store, answered)
        #expect(model.digests.count == 2)
        #expect(model.digests.last?.contains("Done: Read: b.swift") == true)
    }

    /// An expanded turn draws no bullets, but its row still shows one
    /// line, and the collapsed groups it shows are summarized like any
    /// settled group on screen.
    @Test func anExpandedTurnGetsNoBulletsButStillOneLine() async {
        let model = StubTurnSummaryModel()
        model.replies = [.success("- Read a.swift")]
        let store = makeStore(model)
        func annotated(_ mode: TurnSummaryMode) async -> ChatTurnCollapse.Plan {
            var expanded = plan(finishedTurn, status: .awaitingReply, expanded: true)
            store.annotate(&expanded, messages: finishedTurn, mode: mode)
            store.commit()
            await store.idle()
            expanded = plan(finishedTurn, status: .awaitingReply, expanded: true)
            store.annotate(&expanded, messages: finishedTurn, mode: mode)
            return expanded
        }
        let bullets = await annotated(.bullets)
        #expect(toggle(of: bullets)?.summary == nil)
        #expect(bullets.member("a1")?.groups[0]?.summary == .bullets(["Read a.swift"]))
        #expect(model.digests.count == 1)

        model.replies = [.success("Fixed the race")]
        let oneLine = await annotated(.oneLine)
        #expect(toggle(of: oneLine)?.summary == .oneLine("Fixed the race"))
        #expect(oneLine.member("a1")?.groups[0]?.summary == .oneLine("Fixed the race"))
        #expect(model.digests.count == 3)
    }

    /// A rebuild reads the newest turn and the ones on screen, and a turn
    /// scrolled into view before the next rebuild is still asked about.
    @Test func onlyTheNewestAndVisibleTurnsAreRead() async {
        let model = StubTurnSummaryModel()
        let store = makeStore(model)
        let messages = finishedTurn + [
            message("u2", .user, [.markdown("Now the docs")]),
            message("b1", .assistant, [call("t9", detail: "README.md", result: "ok")]),
            message("b2", .assistant, [.markdown("Updated.")], stop: "end_turn"),
            message("u3", .user, [.markdown("And the changelog")]),
            message("c1", .assistant, [call("t8", detail: "CHANGELOG.md", result: "ok")])
        ]
        store.setVisiblePieceIDs([ChatTurnCollapse.toggleID("u3")])
        var built = plan(messages, status: .awaitingReply)
        store.annotate(&built, messages: messages, mode: .oneLine)
        store.commit()
        #expect(store.candidateKeys == ["u3"])

        store.setVisiblePieceIDs([ChatTurnCollapse.toggleID("u1")])
        await store.idle()
        #expect(store.candidateKeys == ["u1", "u3"])
        #expect(model.digests.count == 2)
        #expect(model.digests.contains { $0.hasPrefix("Request: Fix the flaky login test") })
    }

    @Test func aRemountReusesTheSummary() async {
        let model = StubTurnSummaryModel()
        model.replies = [.success("Fixed it")]
        let store = makeStore(model)
        await annotate(store, finishedTurn, status: .awaitingReply, mode: .oneLine)
        #expect(model.digests.count == 1)

        store.setVisiblePieceIDs([])
        store.setVisiblePieceIDs([ChatTurnCollapse.toggleID("u1")])
        let remounted = await annotate(store, finishedTurn, status: .awaitingReply, mode: .oneLine)
        #expect(remounted?.summary == .oneLine("Fixed it"))
        #expect(!model.ranOnMainThread)
        #expect(model.digests.count == 1)
        #expect(store.requestCount == 1)
    }

    @Test func anUnavailableModelShowsTodaysLabel() async {
        let model = StubTurnSummaryModel()
        model.availability = .appleIntelligenceNotEnabled
        let store = makeStore(model)
        let toggle = await annotate(store, finishedTurn, status: .awaitingReply, mode: .oneLine)
        #expect(toggle?.summary == nil)
        #expect(model.digests.isEmpty)
    }

    @Test func aFailureShowsTodaysLabelUntilARetryLands() async {
        let model = StubTurnSummaryModel()
        model.replies = [.failure(StubFailure()), .success("Fixed the flaky login test")]
        let clock = Clock(start)
        var retries: [(delay: TimeInterval, action: @MainActor () -> Void)] = []
        let store = ChatTurnSummaries(model: model, now: { clock.now }, schedule: { retries.append(($0, $1)) })
        store.setVisiblePieceIDs([ChatTurnCollapse.toggleID("u1")])

        let failed = await annotate(store, finishedTurn, status: .awaitingReply, mode: .oneLine)
        #expect(failed?.summary == nil)
        #expect(model.digests.count == 1)
        #expect(retries.map(\.delay) == [ChatTurnSummaryThrottle.interval])

        clock.now = start.addingTimeInterval(ChatTurnSummaryThrottle.interval)
        retries.removeFirst().action()
        let retried = await annotate(store, finishedTurn, status: .awaitingReply, mode: .oneLine)
        #expect(retried?.summary == .oneLine("Fixed the flaky login test"))
        #expect(model.digests.count == 2)
    }

    @Test func aModelThatKeepsThrowingIsLeftAlone() async {
        let model = StubTurnSummaryModel()
        model.replies = [.failure(StubFailure())]
        let clock = Clock(start)
        var retries: [@MainActor () -> Void] = []
        let store = ChatTurnSummaries(model: model, now: { clock.now }, schedule: { retries.append($1) })
        store.setVisiblePieceIDs([ChatTurnCollapse.toggleID("u1")])
        await annotate(store, finishedTurn, status: .awaitingReply, mode: .oneLine)
        while !retries.isEmpty {
            clock.now = clock.now.addingTimeInterval(ChatTurnSummaryThrottle.interval)
            retries.removeFirst()()
            await annotate(store, finishedTurn, status: .awaitingReply, mode: .oneLine)
        }
        #expect(model.digests.count == ChatTurnSummaryThrottle.maximumFailures)
    }

    @Test func anUnusableReplyIsNotRetried() async {
        let model = StubTurnSummaryModel()
        model.replies = [.success("What would you like me to do?")]
        let store = makeStore(model)
        let toggle = await annotate(store, finishedTurn, status: .awaitingReply, mode: .oneLine)
        #expect(toggle?.summary == nil)
        await annotate(store, finishedTurn, status: .awaitingReply, mode: .oneLine)
        #expect(model.digests.count == 1)
    }

    /// A plan annotated and thrown away, as while a reply reveals, asks
    /// for nothing; only the committed one does.
    @Test func onlyTheCommittedPlanAsks() async {
        let model = StubTurnSummaryModel()
        let store = makeStore(model)
        var thrownAway = plan(liveTurn, status: .working)
        store.annotate(&thrownAway, messages: liveTurn, mode: .bullets)
        var kept = plan(finishedTurn, status: .awaitingReply)
        store.annotate(&kept, messages: finishedTurn, mode: .bullets)
        store.commit()
        await store.idle()
        #expect(model.finished == [true])
    }

    /// The transcript's copy replacing a sent row renames the turn, and its
    /// summary follows.
    @Test func aSummaryFollowsItsTurnToTheCopy() async {
        let model = StubTurnSummaryModel()
        let store = makeStore(model)
        await annotate(store, finishedTurn, status: .awaitingReply, mode: .bullets)
        store.moveTurns(["u1": "u9"])
        var copy = finishedTurn
        copy[0] = message("u9", .user, [.markdown("Fix the flaky login test")])
        var built = ChatTurnCollapse.plan(for: copy, status: .awaitingReply, policy: .init())
        store.annotate(&built, messages: copy, mode: .bullets)
        store.commit()
        #expect(built.toggle(before: "a1")?.summary == .bullets(["Did the work"]))
        #expect(model.digests.count == 1)
    }

    // MARK: - Pieces

    @Test func bulletsSitUnderACollapsedToggleOnly() {
        var toggle = ChatTurnCollapse.Toggle(turnKey: "u1", isExpanded: false)
        toggle.summary = .bullets(["Read a.swift"])
        let dimensions = Dimensions(bodySize: 13)
        let piece = ChatTurnSummaryPiece.piece(after: toggle, key: "u1", turnKey: "u1", dimensions: dimensions)
        #expect(piece?.id == "u1/summary")
        #expect(piece?.content == .turnSummary(["Read a.swift"]))
        toggle.isExpanded = true
        #expect(ChatTurnSummaryPiece.piece(after: toggle, key: "u1", turnKey: "u1", dimensions: dimensions) == nil)
        toggle.isExpanded = false
        toggle.summary = .oneLine("Fixed it")
        #expect(ChatTurnSummaryPiece.piece(after: toggle, key: "u1", turnKey: "u1", dimensions: dimensions) == nil)
    }

    @Test func theSplitterPlacesBulletsAfterTheToggle() {
        let messages = finishedTurn
        var built = plan(messages, status: .awaitingReply)
        built.newest.toggles["a1"]?.summary = .bullets(["Read a.swift"])
        let ids = ChatPieceSplitter.pieces(
            for: messages, status: .awaitingReply, hiddenToolUseIDs: [], turns: built, dimensions: Dimensions(bodySize: 13)
        ).map(\.id)
        let toggleIndex = ids.firstIndex(of: "u1/turn")
        #expect(toggleIndex != nil)
        #expect(toggleIndex.map { ids[$0 + 1] } == "u1/summary")
    }

    // MARK: - Throttle

    @Test func theThrottleRules() {
        let live = ChatTurnSummaryStamp(work: liveTurn[1...], isFinished: false)
        var grown = live
        grown.blockCount += 1
        var finished = grown
        finished.isFinished = true
        #expect(ChatTurnSummaryThrottle.decide(stamp: live, last: nil, now: start) == .now)
        #expect(ChatTurnSummaryThrottle.decide(stamp: live, last: (live, start), now: start.addingTimeInterval(60)) == .skip)
        #expect(ChatTurnSummaryThrottle.decide(stamp: grown, last: (live, start), now: start.addingTimeInterval(5))
            == .at(start.addingTimeInterval(20)))
        #expect(ChatTurnSummaryThrottle.decide(stamp: grown, last: (live, start), now: start.addingTimeInterval(20)) == .now)
        #expect(ChatTurnSummaryThrottle.decide(stamp: finished, last: (live, start), now: start.addingTimeInterval(1)) == .now)
        #expect(ChatTurnSummaryThrottle.decide(stamp: finished, last: (finished, start), failures: 1, now: start.addingTimeInterval(5))
            == .at(start.addingTimeInterval(20)))
        #expect(ChatTurnSummaryThrottle.decide(stamp: finished, last: (finished, start), failures: 1, now: start.addingTimeInterval(20)) == .now)
        #expect(ChatTurnSummaryThrottle.decide(
            stamp: finished, last: (finished, start), failures: ChatTurnSummaryThrottle.maximumFailures, now: start.addingTimeInterval(60)
        ) == .skip)
    }

    #if DEBUG
    @Test func theFakeAnswersFromTheDigestsSteps() {
        let digest = "Request: Fix it\nStep: Read: a.swift\nStep: Run tests\nFinal reply: Done"
        #expect(FakeTurnSummaryModel.reply(to: digest, mode: .oneLine) == "Ran Read: a.swift and 1 more steps")
        #expect(FakeTurnSummaryModel.reply(to: digest, mode: .bullets) == "- Took 2 steps\n- Ran Read: a.swift\n- Ran Run tests")
        #expect(FakeTurnSummaryModel.fromEnvironment(["PLUME_FAKE_TURN_SUMMARY": "unavailable"])?.availability
            == .appleIntelligenceNotEnabled)
        #expect(FakeTurnSummaryModel.fromEnvironment([:]) == nil)
    }
    #endif
}
