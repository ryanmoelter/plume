import Foundation
import SwiftData
import Testing

@testable import Plume

/// Drives `CodexSession` through its notification and request handlers with a
/// client that has no process behind it, so the mapping onto Plume's own
/// types is what gets asserted.
@MainActor
@Suite(.hangGuard)
struct CodexSessionTests {
    private final class Box {
        var lines: [String] = []
    }

    private func makeSession() -> (CodexSession, CodexAppServerClient, () -> [String]) {
        let sent = Box()
        let client = CodexAppServerClient { line in
            sent.lines.append(line)
            return true
        }
        let session = CodexSession(tabID: UUID(), taskID: UUID(), client: client)
        return (session, client, { sent.lines })
    }

    @Test func alreadyHydratedChildRefreshesBackgroundWorkAfterCommandsAndTurnCompletion() async throws {
        @MainActor final class Harness {
            var client: CodexAppServerClient!
            var inventories: [String: [String]] = [:]
            var childHistoryReads = 0
            init() {
                client = CodexAppServerClient { [weak self] line in
                    guard let self,
                          let request = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
                          let id = request["id"], let method = request["method"]?.stringValue else { return true }
                    let threadID = request["params"]?["threadId"]?.stringValue ?? "parent"
                    let result: JSONValue
                    switch method {
                    case "thread/start", "thread/read":
                        result = .object(["thread": .object(["id": .string(threadID)])])
                    case "thread/backgroundTerminals/list":
                        result = .object(["data": .array((inventories[threadID] ?? []).map {
                            .object(["processId": .string($0)])
                        })])
                    default:
                        if method == "thread/items/list", threadID == "child" { childHistoryReads += 1 }
                        result = .object(["data": .array([])])
                    }
                    let response = try! JSONEncoder().encode(JSONValue.object(["id": id, "result": result]))
                    client.receive(String(decoding: response, as: UTF8.self))
                    return true
                }
            }
        }
        let h = Harness()
        let session = CodexSession(tabID: UUID(), taskID: UUID(), client: h.client)
        defer {
            session.stop()
            CodexSubagentStore.shared.forget(tabID: session.tabID)
            session.itemStore.forget(tabID: session.tabID)
        }
        session.start(workingDirectory: nil, resumeThreadID: nil, model: nil, environment: [:])
        try await waitUntil { session.sessionID == "parent" }
        h.client.receive(#"{"method":"item/started","params":{"threadId":"parent","item":{"id":"spawn","type":"subAgentActivity","agentThreadId":"child","kind":"started"}}}"#)
        h.client.receive(#"{"method":"turn/started","params":{"threadId":"child","turn":{"id":"child-turn"}}}"#)
        try await waitUntil { h.childHistoryReads == 1 }
        #expect(BackgroundTaskTracker.shared.inFlight(tabID: session.tabID).isEmpty)

        // The first inventory was empty. A later command must acquire a hold
        // without relying on hydration (which runs once) or an existing poll.
        h.inventories["child"] = ["process"]
        h.client.receive(#"{"method":"item/started","params":{"threadId":"child","turnId":"child-turn","item":{"id":"command","type":"commandExecution","command":"sleep 30","status":"inProgress"}}}"#)
        try await waitUntil { BackgroundTaskTracker.shared.inFlight(tabID: session.tabID).map(\.id) == ["child/process"] }
        h.inventories["child"] = []
        h.client.receive(#"{"method":"turn/completed","params":{"threadId":"child","turn":{"id":"child-turn","status":"completed"}}}"#)
        try await waitUntil { BackgroundTaskTracker.shared.inFlight(tabID: session.tabID).isEmpty }
        #expect(h.childHistoryReads == 1)
    }

    @Test func startupFailureUsesCodexAndCanOfferInstallation() throws {
        let (session, client, _) = makeSession()
        #expect(session.startFailure == nil)
        client.onExit?(127, "zsh: command not found: codex")
        let failure = try #require(session.startFailure)
        #expect(failure.title == "Codex isn't on PATH")
        #expect(failure.remedy == .installCLI)
    }

    @Test func unsolicitedCleanExitStillReportsCodexDisconnect() throws {
        let (session, client, _) = makeSession()
        client.onExit?(0, nil)
        let failure = try #require(session.startFailure)
        #expect(failure.title == "Codex couldn't start")
        #expect(failure.remedy == .retry)
    }

    @Test func intentionalStopWithoutAnErrorIsNotAStartupFailure() {
        let (session, _, _) = makeSession()
        session.stop()
        #expect(session.startFailure == nil)
    }

    @Test func initializeOptsIntoTheExperimentalThreadAPI() async throws {
        let (session, _, sent) = makeSession()
        defer { session.stop() }
        session.start(workingDirectory: nil, resumeThreadID: nil, model: nil, environment: [:])

        try await waitUntil { !sent().isEmpty }
        let request = try #require(decodedObject(sent()[0]))
        #expect(request["method"] == .string("initialize"))
        #expect(request["params"]?["capabilities"]?["experimentalApi"] == .bool(true))
    }

    @Test func aThreadNotificationCannotChooseTheSessionsIdentity() {
        let (session, client, _) = makeSession()
        client.receive(#"{"method":"thread/started","params":{"thread":{"id":"th-1","model":"gpt-6-astra"}}}"#)
        #expect(session.sessionID == nil)
        #expect(session.model == nil)
    }

    @Test func handshakePublishesIdentityButWaitsForHistoryBeforeSending() async throws {
        let (session, client, sent) = makeSession()
        defer {
            session.stop()
            session.itemStore.forget(tabID: session.tabID)
            CodexSubagentStore.shared.forget(tabID: session.tabID)
            CodexCatalogStore.shared.forget(tabID: session.tabID)
            TabDirectoryStore.shared.forget(tabID: session.tabID)
        }
        session.start(
            workingDirectory: "/tmp/project",
            resumeThreadID: "persisted-thread",
            model: nil,
            collaborationMode: .plan,
            environment: [:]
        )
        session.submit(text: "queued while loading")

        var cursor = 0
        try await answer("initialize", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        try await answer("account/rateLimits/read", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        try await answer("model/list", result: .object(["data": .array([])]), client: client, sent: sent, cursor: &cursor)
        try await answer("permissionProfile/list", result: .object(["data": .array([])]), client: client, sent: sent, cursor: &cursor)
        try await answer("thread/resume", result: .object([
            "model": .string("gpt-6-astra"),
            "reasoningEffort": .string("high"),
            "thread": .object([
                "id": .string("persisted-thread"),
                "cwd": .string("/tmp/project-worktree"),
                "model": .string("stale-nested-model"),
                "reasoningEffort": .string("low")
            ])
        ]), client: client, sent: sent, cursor: &cursor)

        try await waitUntil { session.sessionID == "persisted-thread" }
        #expect(TabDirectoryStore.shared.directory(forTab: session.tabID) == "/tmp/project-worktree")
        #expect(session.model?.id == "gpt-6-astra")
        #expect(session.effort == .high)
        #expect(!sent().contains { requestMethod(in: $0) == "turn/start" })

        client.receive(#"{"method":"thread/started","params":{"thread":{"id":"child-thread","source":{"subAgent":{"thread_spawn":{"parent_thread_id":"persisted-thread"}}}}}}"#)

        // Child approval traffic shares this app-server. Cache its patch for
        // the approval row without allowing the child item into the root chat.
        client.receive(#"{"method":"item/started","params":{"threadId":"child-thread","turnId":"child-turn","item":{"id":"child-edit","type":"fileChange","changes":[{"path":"child.swift","diff":"@@ -1 +1 @@\\n-old\\n+new"}]}}}"#)
        client.receive(#"{"method":"item/started","params":{"threadId":"child-thread","turnId":"child-turn","item":{"id":"child-message","type":"agentMessage","text":""}}}"#)
        client.receive(#"{"method":"item/agentMessage/delta","params":{"threadId":"child-thread","turnId":"child-turn","itemId":"child-message","delta":"Child reply"}}"#)
        client.receive(#"{"method":"item/agentMessage/delta","params":{"threadId":"child-thread","turnId":"child-turn","itemId":"child-message","delta":" once"}}"#)
        try await waitUntil { sent().filter { requestMethod(in: $0) == "thread/read" }.count == 1 }
        #expect(sent().filter { requestMethod(in: $0) == "thread/read" }.count == 1)
        #expect(CodexSubagentStore.shared.subagents(forTab: session.tabID).first?.transcript.messages.last?.blocks == [.markdown("Child reply once")])
        #expect(session.itemStore.transcript(forTab: session.tabID)?.messages.contains { $0.id.contains("child-message") } != true)
        client.receive(#"{"id":"child-approval","method":"item/fileChange/requestApproval","params":{"threadId":"child-thread","turnId":"child-turn","itemId":"child-edit","reason":"child edit"}}"#)
        let childPermission = try #require(session.pendingPermissions.first)
        #expect(childPermission.agentID == "child-thread")
        #expect(childPermission.toolUseID == "child-turn#child-edit")
        #expect(childPermission.input["changes"]?.arrayValue?.first?["path"] == .string("child.swift"))
        client.receive(#"{"method":"serverRequest/resolved","params":{"threadId":"child-thread","requestId":"child-approval"}}"#)
        #expect(session.pendingPermissions.isEmpty)

        client.receive(#"{"id":"child-url","method":"mcpServer/elicitation/request","params":{"threadId":"child-thread","turnId":"child-turn","serverName":"test","mode":"url","message":"Open test","url":"https://example.com/test","elicitationId":"url-1"}}"#)
        let childElicitation = try #require(session.pendingPermissions.first)
        #expect(childElicitation.agentID == "child-thread")
        #expect(childElicitation.codexElicitation?.serverName == "test")
        client.receive(#"{"method":"serverRequest/resolved","params":{"threadId":"child-thread","requestId":"child-url"}}"#)
        #expect(session.pendingPermissions.isEmpty)
        let responseCount = sent().count
        session.answerElicitation(childElicitation, action: .accept)
        #expect(sent().count == responseCount)

        // This live row lands while history is outstanding. The item store's
        // revision merge keeps it after the authoritative page arrives.
        client.receive(#"{"method":"item/started","params":{"threadId":"persisted-thread","turnId":"live-turn","item":{"id":"live","type":"agentMessage","text":"Live"}}}"#)
        try await answer("thread/items/list", result: .object([
            "data": .array([.object([
                "turnId": .string("old-turn"),
                "item": .object(["id": .string("old"), "type": .string("userMessage"), "content": .array([.object(["type": .string("text"), "text": .string("Old")])])])
            ])])
        ]), client: client, sent: sent, cursor: &cursor)

        try await waitUntil { sent().contains { requestMethod(in: $0) == "turn/start" } }
        let turnLine = try #require(sent().first { requestMethod(in: $0) == "turn/start" })
        let turnParams = try #require(decodedObject(turnLine)?["params"])
        #expect(turnParams["collaborationMode"]?["mode"] == .string("plan"))
        #expect(turnParams["collaborationMode"]?["settings"]?["model"] == .string("gpt-6-astra"))
        #expect(turnParams["collaborationMode"]?["settings"]?["reasoning_effort"] == .string("high"))
        #expect(turnParams["collaborationMode"]?["settings"]?["developer_instructions"] == .null)
        #expect(session.itemStore.transcript(forTab: session.tabID)?.messages.map(\.id) == ["old-turn#old", "live-turn#live"])
    }

    @Test func agentMessageDeltasStayBeforeToolsWithoutADuplicateOverlay() throws {
        let (session, client, _) = makeSession()
        defer { session.itemStore.forget(tabID: session.tabID) }
        client.receive(#"{"method":"item/started","params":{"turnId":"u","item":{"id":"i","type":"agentMessage","text":""}}}"#)
        client.receive(#"{"method":"item/agentMessage/delta","params":{"delta":"Hel","itemId":"i","threadId":"t","turnId":"u"}}"#)
        client.receive(#"{"method":"item/started","params":{"turnId":"u","item":{"id":"tool","type":"commandExecution","command":"ls"}}}"#)
        client.receive(#"{"method":"item/agentMessage/delta","params":{"delta":"lo","itemId":"i","turnId":"u"}}"#)
        let live = try #require(session.itemStore.transcript(forTab: session.tabID))
        #expect(live.messages.map(\.id) == ["u#i", "u#tool"])
        #expect(live.messages.first?.blocks == [.markdown("Hello")])
        #expect(session.streamingText.isEmpty)

        client.receive(#"{"method":"item/completed","params":{"turnId":"u","item":{"id":"i","type":"agentMessage","text":"Hello"}}}"#)
        client.receive(#"{"method":"item/started","params":{"turnId":"u","item":{"id":"final","type":"agentMessage","text":""}}}"#)
        client.receive(#"{"method":"item/agentMessage/delta","params":{"delta":"Done","itemId":"final","turnId":"u"}}"#)
        let completed = try #require(session.itemStore.transcript(forTab: session.tabID))
        #expect(completed.messages.map(\.id) == ["u#i", "u#tool", "u#final"])
        #expect(completed.messages.first?.blocks == [.markdown("Hello")])
        #expect(completed.messages.last?.blocks == [.markdown("Done")])
        #expect(session.streamingText.isEmpty)
    }

    @Test func reasoningDeltasPreserveIndexedPartsInTheirOwnRow() throws {
        let (session, client, _) = makeSession()
        defer { session.itemStore.forget(tabID: session.tabID) }
        client.receive(#"{"method":"item/reasoning/textDelta","params":{"itemId":"r","contentIndex":0,"delta":"pondering"}}"#)
        #expect(session.itemStore.transcript(forTab: session.tabID)?.messages.first?.blocks == [.thinking("pondering")])
        client.receive(#"{"method":"item/reasoning/summaryTextDelta","params":{"itemId":"r","summaryIndex":0,"delta":"First"}}"#)
        client.receive(#"{"method":"item/reasoning/summaryTextDelta","params":{"itemId":"r","summaryIndex":1,"delta":"Second"}}"#)
        client.receive(#"{"method":"item/reasoning/summaryTextDelta","params":{"itemId":"r","summaryIndex":0,"delta":" part"}}"#)
        let transcript = try #require(session.itemStore.transcript(forTab: session.tabID))
        #expect(transcript.messages.count == 1)
        #expect(transcript.messages.first?.blocks == [.thinking("First part\nSecond")])
        #expect(session.streamingThinking.isEmpty)
        #expect(session.streamingText.isEmpty)
    }

    @Test func aTurnStartsAndFinishesWorking() {
        let (session, client, _) = makeSession()
        client.receive(#"{"method":"turn/started","params":{"threadId":"t","turn":{"id":"turn-1"}}}"#)
        #expect(session.isWorking)
        client.receive(#"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"turn-1","status":"completed"}}}"#)
        #expect(!session.isWorking)
    }

    @Test func aTurnFinishesWithAnOpenToolAndAnUnphasedReply() throws {
        let (session, client, _) = makeSession()
        let tab = session.tabID
        let store = session.itemStore
        client.receive(#"{"method":"turn/started","params":{"threadId":"t","turn":{"id":"a"}}}"#)
        client.receive(#"{"method":"item/completed","params":{"turnId":"a","item":{"id":"u","type":"userMessage","content":[{"type":"text","text":"Go"}]}}}"#)
        client.receive(#"{"method":"item/started","params":{"turnId":"a","item":{"id":"tool","type":"commandExecution","command":"sleep 10"}}}"#)
        client.receive(#"{"method":"item/completed","params":{"turnId":"a","item":{"id":"answer","type":"agentMessage","text":"Started"}}}"#)

        let live = try #require(store.transcript(forTab: tab)).messages
        let running = ChatTurnCollapse.plan(for: live, status: .working, policy: .init())
        #expect(running.member("a#answer")?.isHidden == false)
        #expect(running.newest.live?.activity != nil)
        #expect(running.newest.liveGroup == nil)

        client.receive(#"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"a","status":"completed","items":[]}}}"#)
        let completed = try #require(store.transcript(forTab: tab)).messages
        #expect(completed.filter(\.closesTurn).map(\.id) == ["a#answer"])
        #expect(!completed.contains { $0.isLive })
        for status in [TaskStatus.working, .waitingOnSubagents, .waitingOnBackgroundTasks] {
            let plan = ChatTurnCollapse.plan(for: completed, status: status, policy: .init())
            #expect(plan.member("a#answer")?.isHidden == false)
            #expect(plan.member("a#tool")?.isHidden == true)
            #expect(plan.toggle(before: "a#tool")?.activity == nil)
            #expect(plan.finishedMessageIDs == ["a#tool", "a#answer"])
            #expect(plan.suppressesWorkingIndicator == (status == .working))
        }

        let snapshot = try #require(store.snapshot(tabID: tab, threadID: "t"))
        let reopened = CodexItemStore()
        let data = try JSONEncoder().encode(snapshot)
        reopened.restoreSnapshot(tabID: tab, snapshot: try JSONDecoder().decode(CodexHistoryCache.Snapshot.self, from: data))
        #expect(reopened.transcript(forTab: tab)?.messages == completed)
    }

    @Test func aLateUnknownCompletionCannotAppendBehindANewTurn() {
        let (session, client, _) = makeSession()
        client.receive(#"{"method":"turn/started","params":{"threadId":"t","turn":{"id":"new"}}}"#)
        client.receive(#"{"method":"item/started","params":{"turnId":"new","item":{"id":"answer","type":"agentMessage","text":"Live"}}}"#)
        client.receive(#"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"old","status":"completed","items":[{"id":"answer","type":"agentMessage","text":"Stale"}]}}}"#)
        #expect(session.isWorking)
        #expect(session.itemStore.transcript(forTab: session.tabID)?.messages.map(\.id) == ["new#answer"])
    }

    @Test func aFailedTurnReportsItsMessage() {
        let (session, client, _) = makeSession()
        client.receive(#"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"x","status":"failed","error":{"message":"model exploded"}}}}"#)
        #expect(session.lastError == "model exploded")
        #expect(!session.isWorking)
    }

    /// A retry is the same turn still in flight, so it must not surface as a
    /// failure the user has to act on.
    @Test func aRetryableErrorDoesNotEndTheTurn() {
        let (session, client, _) = makeSession()
        client.receive(#"{"method":"turn/started","params":{"threadId":"t","turn":{"id":"turn-1"}}}"#)
        client.receive(#"{"method":"error","params":{"threadId":"t","turnId":"u","willRetry":true,"error":{"message":"429"}}}"#)
        #expect(session.isWorking)
        #expect(session.lastError == "429")
    }

    @Test func tokenUsageFeedsTheContextMeter() {
        let (session, client, _) = makeSession()
        client.receive(#"""
        {"method":"thread/tokenUsage/updated","params":{"threadId":"t","turnId":"u","tokenUsage":{"modelContextWindow":272000,"total":{"totalTokens":1234},"last":{"totalTokens":10}}}}
        """#)
        #expect(session.contextWindow == 272_000)
        #expect(session.contextUsedTokens == 10)
    }

    @Test func aCommandApprovalBecomesAPendingPermission() {
        let (session, client, _) = makeSession()
        client.receive(#"""
        {"id":5,"method":"item/commandExecution/requestApproval","params":{"itemId":"it-1","threadId":"t","turnId":"u","startedAtMs":0,"command":"ls -la","reason":"needs approval","availableDecisions":["accept","acceptForSession","decline"]}}
        """#)
        let permission = try? #require(session.pendingPermissions.first)
        #expect(permission?.id == "number:5")
        #expect(permission?.toolUseID == "u#it-1")
        #expect(permission?.description == "ls -la")
        #expect(permission?.decisionReason == "needs approval")
        #expect(permission?.decisions.map(\.id) == ["accept", "acceptForSession", "decline"])
    }

    @Test func aServerChosenDecisionRoundTripsVerbatim() throws {
        let (session, client, sent) = makeSession()
        client.receive(#"{"id":7,"method":"item/commandExecution/requestApproval","params":{"itemId":"it-3","command":"ls","availableDecisions":["acceptForSession","cancel"]}}"#)
        let permission = try #require(session.pendingPermissions.first)
        session.resolve(permission, with: permission.decisions[0])
        #expect(try #require(sent().last).contains("\"decision\":\"acceptForSession\""))
    }

    @Test func approvalRowsUseTypedRequestIdentityAndAllowDuplicateItemIDs() throws {
        let (session, client, sent) = makeSession()
        client.receive(#"{"id":5,"method":"item/commandExecution/requestApproval","params":{"itemId":"same","threadId":"t","turnId":"one","command":"one"}}"#)
        client.receive(#"{"id":"5","method":"item/commandExecution/requestApproval","params":{"itemId":"same","threadId":"t","turnId":"two","command":"two"}}"#)

        #expect(session.pendingPermissions.map(\.id) == ["number:5", "string:5"])
        #expect(session.pendingPermissions.map(\.toolUseID) == ["one#same", "two#same"])

        let second = try #require(session.pendingPermissions.last)
        session.resolve(second, with: second.decisions[0])
        #expect(session.pendingPermissions.map(\.id) == ["number:5"])
        #expect(try #require(sent().last).contains("\"id\":\"5\""))

        client.receive(#"{"method":"serverRequest/resolved","params":{"requestId":5,"threadId":"t"}}"#)
        #expect(session.pendingPermissions.isEmpty)
    }

    @Test func liveCommandDecisionShapeKeepsOnlySupportedChoices() throws {
        let (session, client, sent) = makeSession()
        client.receive(#"{"id":0,"method":"item/commandExecution/requestApproval","params":{"itemId":"exec-probe","command":"printf APPROVAL_OK","availableDecisions":["accept",{"acceptWithExecpolicyAmendment":{"execpolicy_amendment":["printf","APPROVAL_OK"]}},"cancel"]}}"#)
        let permission = try #require(session.pendingPermissions.first)
        #expect(permission.decisions.map(\.id) == ["accept", "cancel"])
        session.resolve(permission, with: permission.decisions[1])
        #expect(try #require(sent().last).contains("\"decision\":\"cancel\""))
    }

    @Test func disconnectedApprovalCannotBeAnsweredThroughItsStaleRow() throws {
        let (session, client, sent) = makeSession()
        client.receive(#"{"id":0,"method":"item/fileChange/requestApproval","params":{"itemId":"edit","threadId":"thread","turnId":"turn"}}"#)
        let permission = try #require(session.pendingPermissions.first)
        client.handleExit(status: 9, message: "Probe disconnect")
        #expect(session.pendingPermissions.isEmpty)
        let count = sent().count
        session.resolve(permission, with: permission.decisions[0])
        #expect(sent().count == count)
        #expect(session.hasExited)
    }

    @Test func aCodexQuestionAnswersByQuestionID() throws {
        let (session, client, sent) = makeSession()
        client.receive(#"{"id":9,"method":"item/tool/requestUserInput","params":{"itemId":"q-item","threadId":"t","turnId":"u","isBlocking":true,"questions":[{"id":"language","header":"Choice","question":"Which language?","options":[{"label":"Swift","description":"Native"}]}]}}"#)
        let permission = try #require(session.pendingPermissions.first)
        guard case .questions(let questions)? = permission.interactive else {
            Issue.record("Expected questions")
            return
        }
        #expect(questions.first?.id == "language")
        session.answer(permission, answers: ["Which language?": "Swift"])
        let reply = try #require(sent().last)
        #expect(reply.contains("\"language\":{\"answers\":[\"Swift\"]}"))
    }

    @Test func anElicitationRepliesWithTypedContentExactlyOnce() throws {
        let (session, client, sent) = makeSession()
        let request = #"{"id":19,"method":"mcpServer/elicitation/request","params":{"threadId":"t","turnId":"u","serverName":"test","mode":"form","message":"Details","requestedSchema":{"type":"object","required":["on","count","colors"],"properties":{"on":{"type":"boolean"},"count":{"type":"integer"},"colors":{"type":"array","items":{"enum":["red","blue"]}}}}}}"#
        client.receive(request)
        client.receive(request)
        let permission = try #require(session.pendingPermissions.first)
        #expect(session.pendingPermissions.count == 1)
        session.answerElicitation(permission, action: .accept, content: ["count": .string("2")])
        #expect(sent().isEmpty)
        let content: [String: JSONValue] = [
            "on": .bool(false), "count": .number(2), "colors": .array([.string("red"), .string("blue")])
        ]
        session.answerElicitation(permission, action: .accept, content: content)
        session.answerElicitation(permission, action: .decline)
        let line = try #require(sent().first)
        let envelope = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
        #expect(envelope["id"] == .number(19))
        #expect(envelope["result"] == .object(["action": .string("accept"), "content": .object(content)]))
        #expect(sent().count == 1)
        #expect(session.pendingPermissions.isEmpty)
    }

    @Test func unsupportedElicitationDeclinesWithoutAForm() throws {
        let (session, client, sent) = makeSession()
        client.receive(#"{"id":"openai","method":"mcpServer/elicitation/request","params":{"threadId":"t","serverName":"test","mode":"openai/form","message":"Details","requestedSchema":{}}}"#)
        let line = try #require(sent().first)
        let envelope = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
        #expect(envelope["id"] == .string("openai"))
        #expect(envelope["result"] == .object(["action": .string("decline")]))
        #expect(session.pendingPermissions.isEmpty)
    }

    @Test func turnCompletionCancelsOnlyItsElicitations() throws {
        let (session, client, sent) = makeSession()
        client.receive(#"{"id":"turn","method":"mcpServer/elicitation/request","params":{"threadId":"t","turnId":"u","serverName":"test","mode":"url","message":"Continue","url":"https://example.com/","elicitationId":"first"}}"#)
        client.receive(#"{"id":"independent","method":"mcpServer/elicitation/request","params":{"threadId":"t","turnId":null,"serverName":"test","mode":"url","message":"Continue","url":"https://example.com/","elicitationId":"second"}}"#)
        client.receive(#"{"method":"turn/started","params":{"threadId":"t","turn":{"id":"new-turn"}}}"#)
        client.receive(#"{"method":"turn/completed","params":{"threadId":"t","turn":{"id":"u","status":"interrupted"}}}"#)
        #expect(session.pendingPermissions.map(\.id) == ["string:independent"])
        #expect(session.isWorking)
        let independent = try #require(session.pendingPermissions.first)
        session.answerElicitation(independent, action: .decline)
        let envelopes = try sent().map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        #expect(envelopes.map { $0["id"] } == [.string("turn"), .string("independent")])
        #expect(envelopes.map { $0["result"] } == [
            .object(["action": .string("cancel")]), .object(["action": .string("decline")])
        ])
    }

    @Test func expandedPermissionsCanBeGrantedForTheSession() throws {
        let (session, client, sent) = makeSession()
        client.receive(#"{"id":10,"method":"item/permissions/requestApproval","params":{"itemId":"p-item","threadId":"t","turnId":"u","cwd":"/tmp","startedAtMs":0,"permissions":{"network":{"enabled":true}},"reason":"Fetch docs"}}"#)
        let permission = try #require(session.pendingPermissions.first)
        #expect(permission.decisions.map(\.id) == ["turn", "session", "decline"])
        session.resolve(permission, with: permission.decisions[1])
        let reply = try #require(sent().last)
        #expect(reply.contains("\"scope\":\"session\""))
        #expect(reply.contains("\"network\":{\"enabled\":true}"))
    }

    @Test func answeringAnApprovalRepliesToItsRequestAndClearsTheRow() throws {
        let (session, client, sent) = makeSession()
        client.receive(#"""
        {"id":5,"method":"item/commandExecution/requestApproval","params":{"itemId":"it-1","threadId":"t","turnId":"u","startedAtMs":0,"command":"ls"}}
        """#)
        let permission = try #require(session.pendingPermissions.first)
        session.resolve(permission, with: .allow(updatedInput: [:]))

        let reply = try #require(sent().last)
        #expect(reply.contains("\"decision\":\"accept\""))
        #expect(reply.contains("\"id\":5"))
        #expect(session.pendingPermissions.isEmpty)
    }

    /// Codex's decisions carry no free text, so a reason has nowhere to go and
    /// a denial is just `decline`.
    @Test func denyingAnApprovalSendsDeclineWithoutTheReason() throws {
        let (session, client, sent) = makeSession()
        client.receive(#"""
        {"id":6,"method":"item/commandExecution/requestApproval","params":{"itemId":"it-2","threadId":"t","turnId":"u","startedAtMs":0,"command":"rm -rf /"}}
        """#)
        let permission = try #require(session.pendingPermissions.first)
        session.resolve(permission, with: .deny(message: "absolutely not"))

        let reply = try #require(sent().last)
        #expect(reply.contains("\"decision\":\"decline\""))
        #expect(!reply.contains("absolutely not"))
    }

    /// An unanswered server request stalls the turn, so anything unimplemented
    /// still gets a reply.
    @Test func anUnsupportedServerRequestIsRefusedRatherThanIgnored() throws {
        let (session, client, sent) = makeSession()
        _ = session
        client.receive(#"{"id":8,"method":"item/tool/call","params":{}}"#)
        let reply = try #require(sent().last)
        #expect(reply.contains("\"error\""))
    }

    @Test func aResolvedRequestDropsItsPendingRow() throws {
        let (session, client, _) = makeSession()
        client.receive(#"""
        {"id":7,"method":"item/commandExecution/requestApproval","params":{"itemId":"it-3","threadId":"t","turnId":"u","startedAtMs":0,"command":"ls"}}
        """#)
        #expect(session.pendingPermissions.count == 1)
        client.receive(#"{"method":"serverRequest/resolved","params":{"requestId":7,"threadId":"t"}}"#)
        #expect(session.pendingPermissions.isEmpty)
    }

    @Test func messagesTypedBeforeTheThreadExistsAreQueued() {
        let (session, _, _) = makeSession()
        session.submit(text: "first")
        #expect(session.queuedMessages.map(\.plainText) == ["first"])
    }

    @Test func steeringTargetsTheActiveTurnAndDoesNotUseTheQueue() async throws {
        let (session, client, sent) = makeSession()
        defer { session.stop() }
        session.start(
            workingDirectory: "/tmp/project",
            resumeThreadID: nil,
            model: nil,
            collaborationMode: .default,
            environment: [:]
        )

        var cursor = 0
        try await answer("initialize", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        try await answer("account/rateLimits/read", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        try await answer("model/list", result: .object(["data": .array([])]), client: client, sent: sent, cursor: &cursor)
        try await answer("permissionProfile/list", result: .object(["data": .array([])]), client: client, sent: sent, cursor: &cursor)
        try await answer("thread/start", result: .object([
            "thread": .object(["id": .string("thread-1")])
        ]), client: client, sent: sent, cursor: &cursor)
        try await answer("thread/items/list", result: .object([
            "data": .array([]), "nextCursor": .null
        ]), client: client, sent: sent, cursor: &cursor)

        client.receive(#"{"id":"standalone","method":"mcpServer/elicitation/request","params":{"threadId":"thread-1","serverName":"test","mode":"url","message":"Continue","url":"https://example.com/","elicitationId":"url"}}"#)
        session.submit(text: "start")
        #expect(StatusEngine.shared.status(forTab: session.tabID) == .questionAsked)
        client.receive(#"{"method":"serverRequest/resolved","params":{"threadId":"thread-1","requestId":"standalone"}}"#)
        try await answer("turn/start", result: .object([
            "turn": .object(["id": .string("turn-1")])
        ]), client: client, sent: sent, cursor: &cursor)
        client.receive(#"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-1"}}}"#)
        #expect(session.canSteer)

        let steeringImage = ChatImage(mediaType: "image/png", base64: "aW1hZ2U=")
        let outcome = Task { await session.steer(blocks: [.text("  change course  "), .image(steeringImage)]) }
        try await waitUntil { sent().contains { requestMethod(in: $0) == "turn/steer" } }
        let request = try #require(sent().first { requestMethod(in: $0) == "turn/steer" })
        let params = try #require(decodedObject(request)?["params"])
        #expect(params["threadId"] == .string("thread-1"))
        #expect(params["expectedTurnId"] == .string("turn-1"))
        #expect(params["input"]?.arrayValue?.first?["text"] == .string("change course"))
        #expect(params["input"]?.arrayValue?.last?["url"] == .string("data:image/png;base64,aW1hZ2U="))
        #expect(session.queuedMessages.isEmpty)
        #expect(session.isSteering)
        #expect(!session.canSteer)

        try await answer("turn/steer", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        #expect(await outcome.value)
        #expect(!session.isSteering)

        let rejected = Task { await session.steer(text: "do not lose this") }
        try await waitUntil { sent().filter { requestMethod(in: $0) == "turn/steer" }.count == 2 }
        let second = try #require(sent().last { requestMethod(in: $0) == "turn/steer" })
        let secondID = try #require(decodedObject(second)?["id"])
        let error = try JSONEncoder().encode(JSONValue.object([
            "id": secondID,
            "error": .object(["code": .number(-32000), "message": .string("turn cannot be steered")])
        ]))
        client.receive(String(decoding: error, as: UTF8.self))
        #expect(!(await rejected.value))
        #expect(session.queuedMessages.isEmpty)
        #expect(session.lastError != nil)
    }

    @Test func aSteeredParentMessageMakesTheTurnParentDriven() async throws {
        let (session, client, sent) = makeSession()
        defer { session.stop() }
        var outcomes: [AgentTurnOutcome] = []
        session.onTurnFinished = { outcomes.append($0) }
        session.start(
            workingDirectory: "/tmp/project",
            resumeThreadID: nil,
            model: nil,
            collaborationMode: .default,
            environment: [:]
        )
        var cursor = 0
        try await answer("initialize", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        try await answer("account/rateLimits/read", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        try await answer("model/list", result: .object(["data": .array([])]), client: client, sent: sent, cursor: &cursor)
        try await answer("permissionProfile/list", result: .object(["data": .array([])]), client: client, sent: sent, cursor: &cursor)
        try await answer("thread/start", result: .object([
            "thread": .object(["id": .string("thread-1")])
        ]), client: client, sent: sent, cursor: &cursor)
        try await answer("thread/items/list", result: .object([
            "data": .array([]), "nextCursor": .null
        ]), client: client, sent: sent, cursor: &cursor)
        session.submit(text: "start")
        try await answer("turn/start", result: .object([
            "turn": .object(["id": .string("turn-1")])
        ]), client: client, sent: sent, cursor: &cursor)
        client.receive(#"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-1"}}}"#)

        session.submit(text: "queued by the user")
        let note = HostMessage(display: [.text("shown")], wire: [.text("wire")], origin: .fromParent(text: "shown"))
        let steered = Task { await session.steer(note) }
        try await answer("turn/steer", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        #expect(await steered.value)
        #expect(session.queuedMessages.count == 1)
        client.receive(#"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"completed"}}}"#)

        #expect(outcomes.map(\.isParentDriven) == [true])
    }

    @Test func checklistFollowsOnlyTheActiveRootTurn() async throws {
        let (session, client, sent) = makeSession()
        defer {
            session.stop()
            session.itemStore.forget(tabID: session.tabID)
            CodexSubagentStore.shared.forget(tabID: session.tabID)
        }
        _ = try await startedTurn(session, client: client, sent: sent)
        let update = #"{"method":"turn/plan/updated","params":{"threadId":"thread-1","turnId":"turn-1","plan":[{"step":"Read","status":"completed"},{"step":"Test","status":"pending"},{"step":"Edit","status":"inProgress"}]}}"#
        client.receive(update)
        #expect(session.turnProgress?.steps.map(\.text) == ["Read", "Test", "Edit"])
        #expect(session.turnProgress?.count == "1/3")
        #expect(session.turnProgress?.sidebarStep?.text == "Edit")
        #expect(session.planProposal == nil)

        let finished = update.replacingOccurrences(of: "pending", with: "completed")
            .replacingOccurrences(of: "inProgress", with: "completed")
        client.receive(finished.replacingOccurrences(of: "turn-1", with: "old"))
        client.receive(finished.replacingOccurrences(of: "thread-1", with: "child"))
        #expect(session.turnProgress?.count == "1/3")
        client.receive(finished)
        #expect(session.turnProgress?.count == "3/3")
        #expect(session.turnProgress?.sidebarStep == nil)

        client.receive(#"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"next"}}}"#)
        #expect(session.turnProgress == nil)
        let next = update.replacingOccurrences(of: "turn-1", with: "next")
        client.receive(next)
        client.receive(#"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"next","status":"interrupted"}}}"#)
        client.receive(next)
        #expect(session.turnProgress == nil)
    }

    @Test func sideQuestionReconnectLeavesTheDisconnectedSessionAndQueueUntouched() throws {
        let task = WorkTask(title: "Test", orderIndex: 0)
        let tab = TaskTab(kind: .agent, orderIndex: 0, task: task)
        tab.provider = .codex
        tab.agentSessionID = UUID().uuidString
        let manager = AgentSessionManager.shared
        let ownerTabID = UUID()
        _ = manager.session(for: ownerTabID, taskID: task.id, provider: .codex)
        defer { manager.closeSession(for: ownerTabID) }
        // A missed guard must fail ownership checks before starting a server.
        try #require(manager.claimCodexThread(tab.agentSessionID, for: ownerTabID))
        let session = try #require(manager.session(for: tab.id, taskID: task.id, provider: .codex) as? CodexSession)
        defer {
            manager.closeSession(for: tab.id)
            session.itemStore.forget(tabID: tab.id)
        }
        session.submit(text: "Queued follow-up")
        session.stop()

        let resumed = AgentLauncher.relaunchHeadless(task: task, tab: tab, requiresEmptyQueue: true)

        #expect(resumed == nil)
        #expect(manager.existingSession(for: tab.id) as? CodexSession === session)
        #expect(session.queuedMessages.map(\.plainText) == ["Queued follow-up"])
    }

    @Test func sideQuestionWaitsForTheResumedThreadAndSkipsAnEmptySnapshot() async throws {
        let (session, client, sent) = makeSession()
        defer {
            session.stop()
            session.itemStore.forget(tabID: session.tabID)
            CodexSubagentStore.shared.forget(tabID: session.tabID)
            CodexCatalogStore.shared.forget(tabID: session.tabID)
            TabDirectoryStore.shared.forget(tabID: session.tabID)
        }
        session.start(workingDirectory: "/tmp/project", resumeThreadID: "saved", model: nil, environment: [:])
        let sideQuestion = Task { await session.askSideQuestion("What happened?", threadID: "saved") }
        var cursor = 0
        try await answer("initialize", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        try await answer("account/rateLimits/read", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        try await answer("model/list", result: .object(["data": .array([])]), client: client, sent: sent, cursor: &cursor)
        try await answer("permissionProfile/list", result: .object(["data": .array([])]), client: client, sent: sent, cursor: &cursor)
        try await answer("thread/resume", result: .object(["thread": .object(["id": .string("saved")])]),
                         client: client, sent: sent, cursor: &cursor)
        try await waitUntil { sent().contains { requestMethod(in: $0) == "thread/items/list" } }
        #expect(session.sideQuestions.isEmpty)
        #expect(!sent().contains { requestMethod(in: $0) == "thread/turns/list" })
        try await answer("thread/items/list", result: .object(["data": .array([])]), client: client, sent: sent, cursor: &cursor)
        try await answer("thread/turns/list", result: .object(["data": .array([])]), client: client, sent: sent, cursor: &cursor)
        #expect(await sideQuestion.value == "No completed turns with text are available yet.")
        let request = sent().compactMap(decodedObject).first { $0["method"] == .string("thread/turns/list") }
        #expect(request?["params"]?["threadId"] == .string("saved"))
        #expect(!sent().contains { requestMethod(in: $0) == "turn/start" })
        #expect(await session.askSideQuestion("Wrong thread", threadID: "other") != nil)
        #expect(session.sideQuestions.count == 1)
    }

    @Test func compactWaitsForTurnNotificationAndQueuesOrdinaryMessages() async throws {
        let (session, client, sent) = makeSession()
        defer {
            session.stop()
            session.itemStore.forget(tabID: session.tabID)
        }
        #expect(await session.compact() != nil)
        var cursor = try await startedTurn(session, client: client, sent: sent)
        #expect(await session.compact() != nil)
        client.receive(#"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"completed"}}}"#)
        await waitForObservedCondition { session.compactAvailability == .available }
        let compact = Task { await session.compact() }
        try await answer("thread/compact/start", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        #expect(await compact.value == nil)
        #expect(await session.compact() != nil)
        session.submit(text: "after compaction")
        #expect(session.queuedMessages.count == 1)
        client.receive(#"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"manual"}}}"#)
        #expect(session.queuedMessages.count == 1)
        client.receive(#"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"manual","status":"completed"}}}"#)
        try await answer("turn/start", result: .object(["turn": .object(["id": .string("next")])]),
                         client: client, sent: sent, cursor: &cursor)
        #expect(session.queuedMessages.isEmpty)
    }

    @Test func compactFailureAllowsRetry() async throws {
        let (session, client, sent) = makeSession()
        defer {
            session.stop()
            session.itemStore.forget(tabID: session.tabID)
        }
        var cursor = try await startedTurn(session, client: client, sent: sent)
        client.receive(#"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"completed"}}}"#)
        await waitForObservedCondition { session.compactAvailability == .available }
        let compact = Task { await session.compact() }
        try await waitUntil { sent().contains { self.requestMethod(in: $0) == "thread/compact/start" } }
        let request = try #require(sent().compactMap(decodedObject).first { $0["method"] == .string("thread/compact/start") })
        #expect(request["params"]?["threadId"] == .string("thread-1"))
        let id = try #require(request["id"])
        cursor += 1
        session.submit(text: "Keep this message")
        #expect(session.queuedMessages.count == 1)
        let error = JSONValue.object(["code": .number(-1), "message": .string("Unavailable")])
        let data = try JSONEncoder().encode(JSONValue.object(["id": id, "error": error]))
        client.receive(String(decoding: data, as: UTF8.self))
        #expect(await compact.value != nil)
        try await answer("turn/start", result: .object(["turn": .object(["id": .string("next")])]),
                         client: client, sent: sent, cursor: &cursor)
        #expect(session.queuedMessages.isEmpty)
        client.receive(#"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"next","status":"completed"}}}"#)
        // The turn/start continuation may still have to acknowledge the queued turn.
        await waitForObservedCondition { session.compactAvailability == .available }
        #expect(session.compactAvailability == .available)
    }

    /// Starts a thread and a turn, `turn-1`, for "start".
    private func startedTurn(
        _ session: CodexSession, client: CodexAppServerClient, sent: @escaping () -> [String], history: [JSONValue] = []
    ) async throws -> Int {
        session.start(
            workingDirectory: "/tmp/project",
            resumeThreadID: nil,
            model: nil,
            collaborationMode: .default,
            environment: [:]
        )
        var cursor = 0
        try await answer("initialize", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        try await answer("account/rateLimits/read", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        try await answer("model/list", result: .object(["data": .array([])]), client: client, sent: sent, cursor: &cursor)
        try await answer("permissionProfile/list", result: .object(["data": .array([])]), client: client, sent: sent, cursor: &cursor)
        try await answer("thread/start", result: .object([
            "thread": .object(["id": .string("thread-1")])
        ]), client: client, sent: sent, cursor: &cursor)
        try await answer("thread/items/list", result: .object([
            "data": .array(history), "nextCursor": .null
        ]), client: client, sent: sent, cursor: &cursor)
        if !history.isEmpty { try await waitUntil { session.planProposal != nil } }
        session.submit(text: "start")
        try await answer("turn/start", result: .object([
            "turn": .object(["id": .string("turn-1")])
        ]), client: client, sent: sent, cursor: &cursor)
        client.receive(#"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"turn-1"}}}"#)
        return cursor
    }

    /// Codex takes one alert into the turn the user then interrupts, and the
    /// other rides in front of the next prompt.
    @Test func quotaAlertsAroundAnInterruptShowInTheirTurns() async throws {
        let (session, client, sent) = makeSession()
        defer {
            session.stop()
            session.itemStore.forget(tabID: session.tabID)
        }
        func note(_ percent: Int) -> String {
            ChildSessionFormats.quotaAlertNote(
                [.init(windowID: "5h", label: "5h", percent: percent, resetsAt: Date(timeIntervalSinceNow: 4200), threshold: percent)],
                provider: "Codex", now: .now
            )
        }
        func receive(_ item: [String: JSONValue], turnID: String) throws {
            let line = try JSONEncoder().encode(JSONValue.object([
                "method": .string("item/completed"),
                "params": .object(["threadId": .string("thread-1"), "turnId": .string(turnID), "item": .object(item)])
            ]))
            client.receive(String(decoding: line, as: UTF8.self))
        }
        func user(_ id: String, _ content: JSONValue) -> [String: JSONValue] {
            ["id": .string(id), "type": .string("userMessage"), "content": content]
        }
        func text(_ text: String) -> JSONValue { .array([.object(["type": .string("text"), "text": .string(text)])]) }
        func alerts(expanded: Bool) -> [String] {
            let messages = session.itemStore.transcript(forTab: session.tabID)?.messages ?? []
            let turns = ChatTurnCollapse.plan(
                for: messages, status: .awaitingReply, policy: .init(overrides: ["turn-1#u1": expanded])
            )
            return ChatPieceSplitter.pieces(
                for: messages, status: .awaitingReply, hiddenToolUseIDs: [], turns: turns, dimensions: Dimensions(bodySize: 13)
            ).compactMap { piece in
                guard case .injected(.sideSessionEvent, _) = piece.content else { return nil }
                return piece.messageID
            }
        }

        var cursor = try await startedTurn(session, client: client, sent: sent)
        try receive(user("u1", text("start")), turnID: "turn-1")
        let command: [String: JSONValue] = ["type": .string("commandExecution"), "command": .string("sleep 30"), "exitCode": .number(0)]
        try receive(command.merging(["id": .string("c1")]) { $1 }, turnID: "turn-1")
        try receive(user("steered", text(note(70))), turnID: "turn-1")
        try receive(command.merging(["id": .string("c2")]) { $1 }, turnID: "turn-1")
        session.interrupt()
        try await answer("turn/interrupt", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        client.receive(#"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"interrupted"}}}"#)
        try await waitUntil { !session.isWorking }

        var held: HostMessage? = HostMessage(display: [], wire: [.text(note(90))], origin: .preamble(.init(held: [], waking: [])))
        session.userMessagePreamble = {
            defer { held = nil }
            return held
        }
        session.submit(text: "Go on")
        try await waitUntil { sent().filter { requestMethod(in: $0) == "turn/start" }.count == 2 }
        let request = try #require(sent().last { requestMethod(in: $0) == "turn/start" })
        let input = try #require(decodedObject(request)?["params"]?["input"])
        try await answer("turn/start", result: .object(["turn": .object(["id": .string("turn-2")])]), client: client, sent: sent, cursor: &cursor)
        try receive(user("prompt", input), turnID: "turn-2")

        #expect(alerts(expanded: true) == ["turn-1#steered", "turn-2#prompt"])
        #expect(alerts(expanded: false) == ["turn-2#prompt"])
    }

    /// No item settled the message, and once the turn has completed none
    /// ever will.
    @Test func aSentMessageTheTurnNeverSettledRetiresWithTheTurn() async throws {
        let (session, client, sent) = makeSession()
        defer {
            session.stop()
            session.itemStore.forget(tabID: session.tabID)
        }
        _ = try await startedTurn(session, client: client, sent: sent)
        #expect(session.sentMessages.map(\.turnID) == ["turn-1"])

        client.receive(#"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"completed"}}}"#)

        try await waitUntil { session.sentMessages.isEmpty }
    }

    @Test func anExitWhileASteerIsInFlightRecordsNoRowForIt() async throws {
        let (session, client, sent) = makeSession()
        defer { session.itemStore.forget(tabID: session.tabID) }
        var cursor = try await startedTurn(session, client: client, sent: sent)

        let steered = Task { await session.steer(text: "also this") }
        try await answer("turn/steer", result: .object([:]), client: client, sent: sent, cursor: &cursor)
        session.stop()

        #expect(await steered.value)
        #expect(session.sentMessages.isEmpty)
    }

    /// The turn can complete before the steer's reply arrives, and its
    /// retirement has to find the steer already listed.
    @Test func aTurnCompletingDuringTheSteerRetiresIt() async throws {
        let (session, client, sent) = makeSession()
        defer {
            session.stop()
            session.itemStore.forget(tabID: session.tabID)
        }
        var cursor = try await startedTurn(session, client: client, sent: sent)

        let steered = Task { await session.steer(text: "also this") }
        try await waitUntil { sent().contains { requestMethod(in: $0) == "turn/steer" } }
        #expect(session.sentMessages.map(\.text) == ["start", "also this"])
        client.receive(#"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"turn-1","status":"completed"}}}"#)
        try await waitUntil { session.sentMessages.isEmpty }
        try await answer("turn/steer", result: .object([:]), client: client, sent: sent, cursor: &cursor)

        #expect(await steered.value)
        #expect(session.sentMessages.isEmpty)
    }

    @Test func aRefusedSteerRemovesOnlyItsOwnRow() async throws {
        let (session, client, sent) = makeSession()
        defer {
            session.stop()
            session.itemStore.forget(tabID: session.tabID)
        }
        _ = try await startedTurn(session, client: client, sent: sent)

        let steered = Task { await session.steer(text: "also this") }
        try await waitUntil { sent().contains { requestMethod(in: $0) == "turn/steer" } }
        #expect(session.sentMessages.map(\.text) == ["start", "also this"])
        let request = try #require(sent().last { requestMethod(in: $0) == "turn/steer" })
        let error = try JSONEncoder().encode(JSONValue.object([
            "id": try #require(decodedObject(request)?["id"]),
            "error": .object(["code": .number(-32000), "message": .string("turn cannot be steered")])
        ]))
        client.receive(String(decoding: error, as: UTF8.self))

        #expect(!(await steered.value))
        #expect(session.sentMessages.map(\.text) == ["start"])
    }

    // MARK: - Notes nobody asked for

    @MainActor private final class NotedAgent {
        let tab: TaskTab
        let session: CodexSession
        let client: CodexAppServerClient
        let coordinator = ChildSessionCoordinator(scheduleCheck: { _, _ in {} })
        let sent: () -> [String]
        private let context: ModelContext
        private(set) var outcomes: [AgentTurnOutcome] = []

        init() throws {
            context = ModelContext(try ModelContainer(
                for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
                configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
            ))
            let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
            tab = try #require(task.tabs.first)
            tab.providerID = AgentProviderKind.codex.rawValue
            tab.transport = .headless
            let sentLines = Box()
            client = CodexAppServerClient { line in
                sentLines.lines.append(line)
                return true
            }
            sent = { sentLines.lines }
            session = CodexSession(tabID: tab.id, taskID: task.id, client: client)
            AgentSessionManager.shared.debugHold(session)
            coordinator.attach(to: session, tab: tab)
            let report = session.onTurnFinished
            session.onTurnFinished = { [weak self] in
                self?.outcomes.append($0)
                report?($0)
            }
        }

        func addSender() throws -> (TaskTab, AgentMessaging) {
            let task = TaskStore.createTask(in: context, title: "Sender", siblings: [])
            try context.save()
            return (try #require(task.tabs.first), AgentMessaging(context: context, coordinator: coordinator))
        }

        func forget() {
            _ = AgentSessionManager.shared.detachSession(for: tab.id)
            coordinator.tabForgotten(tab.id)
            session.stop()
            session.itemStore.forget(tabID: session.tabID)
        }

        func receive(_ method: String, _ item: [String: JSONValue]) throws {
            let line = try JSONEncoder().encode(JSONValue.object([
                "method": .string(method),
                "params": .object(["threadId": .string("thread-1"), "turnId": .string("turn-1"), "item": .object(item)])
            ]))
            client.receive(String(decoding: line, as: UTF8.self))
        }

        func command(_ method: String, id: String = "c1") throws {
            try receive(method, ["id": .string(id), "type": .string("commandExecution"), "command": .string("sleep 5")])
        }

        func reply(_ text: String) throws {
            try receive("item/completed", ["id": .string(text), "type": .string("agentMessage"), "text": .string(text)])
        }

        func finishTurn(_ status: String = "completed", id: String = "turn-1") {
            client.receive(#"{"method":"turn/completed","params":{"threadId":"thread-1","turn":{"id":"\#(id)","status":"\#(status)"}}}"#)
        }

        func startTurn(_ id: String) {
            client.receive(#"{"method":"turn/started","params":{"threadId":"thread-1","turn":{"id":"\#(id)"}}}"#)
        }

        func reportError(turn id: String = "turn-1", _ message: String = "out of quota") {
            client.receive(#"{"method":"error","params":{"threadId":"thread-1","turnId":"\#(id)","willRetry":false,"error":{"message":"\#(message)"}}}"#)
        }
    }

    private static let alertNote = ChildSessionWakePolicy.Note(
        childID: nil,
        text: ChildSessionFormats.quotaAlertNote(
            [.init(windowID: "5h", label: "5h", percent: 71, resetsAt: nil, threshold: 70)], provider: "Codex", now: .now
        ),
        kind: .fromOutside, quotaWindows: ["5h"]
    )

    private func requests(_ method: String, _ agent: NotedAgent) -> [String] {
        agent.sent().filter { requestMethod(in: $0) == method }
    }

    private func answerSteer(_ agent: NotedAgent, refused: Bool = false) throws {
        let steer = try #require(requests("turn/steer", agent).last)
        let id = try #require(decodedObject(steer)?["id"])
        let answer: JSONValue = refused
            ? .object(["id": id, "error": .object(["code": .number(-32000), "message": .string("turn cannot be steered")])])
            : .object(["id": id, "result": .object([:])])
        agent.client.receive(String(decoding: try JSONEncoder().encode(answer), as: UTF8.self))
    }

    private func answerTurnStart(_ agent: NotedAgent, id: String) throws {
        let start = try #require(requests("turn/start", agent).last)
        let answer = JSONValue.object([
            "id": try #require(decodedObject(start)?["id"]),
            "result": .object(["turn": .object(["id": .string(id)])])
        ])
        agent.client.receive(String(decoding: try JSONEncoder().encode(answer), as: UTF8.self))
    }

    private func steeredAlert(_ agent: NotedAgent) async throws {
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        try agent.command("item/started")
        await agent.coordinator.deliverQuotaAlert(Self.alertNote, to: agent.tab, isQuiet: false).value
        try await waitUntil { !requests("turn/steer", agent).isEmpty }
    }

    // MARK: - A turn that fails

    /// Codex sends the error first and completes the turn after it.
    @Test func aWaitingNoteStartsItsTurnOnlyOnceTheFailedOneCompletes() async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        agent.session.submit(text: "Then this")
        #expect(agent.coordinator.deliver(Self.alertNote, to: agent.tab, wakes: true) == .queued)

        agent.reportError()
        try await Task.sleep(for: .milliseconds(50))
        #expect(requests("turn/start", agent).count == 1)
        agent.finishTurn("failed")
        #expect(agent.session.isWorking)
        try await waitUntil { requests("turn/start", agent).count == 2 }
        #expect(agent.outcomes.map(\.text) == ["out of quota"])
        #expect(agent.outcomes.map(\.isError) == [true])

        try answerTurnStart(agent, id: "turn-2")
        agent.startTurn("turn-2")
        agent.finishTurn(id: "turn-2")
        try await waitUntil { agent.session.queuedMessages.isEmpty }
        #expect(agent.session.isWorking)
    }

    /// Codex never completes the failed turn, or does once another one runs.
    /// Until Codex names the new turn, nothing but its ID marks the completion as old.
    @Test(arguments: [false, true])
    func aFailedTurnWithoutACompletionEndsAndLeavesTheNextOneAlone(hasNextTurnID: Bool) async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        let scheduler = ManualTimeoutScheduler()
        agent.session.failedTurnScheduler = scheduler
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        agent.session.submit(text: "Then this")

        agent.reportError()
        #expect(agent.session.isWorking)
        try await scheduler.advanceOnceScheduled(by: CodexSession.failedTurnTimeout)
        try await waitUntil { !agent.session.isWorking }
        #expect(agent.outcomes.map(\.text) == ["out of quota"])
        #expect(agent.session.lastError == "out of quota")
        #expect(agent.session.queuedMessages.map(\.plainText) == ["Then this"])

        #expect(agent.coordinator.deliver(Self.alertNote, to: agent.tab, wakes: true) == .sent)
        try await waitUntil { requests("turn/start", agent).count == 2 }
        if hasNextTurnID { agent.startTurn("turn-2") }
        agent.finishTurn("failed")
        #expect(agent.session.isWorking)
        #expect(agent.outcomes.count == 1)

        try answerTurnStart(agent, id: "turn-2")
        agent.startTurn("turn-2")
        agent.finishTurn(id: "turn-2")
        #expect(agent.outcomes.map(\.isHostDriven) == [false, true])
        try await waitUntil { agent.session.queuedMessages.isEmpty }
    }

    /// Codex adds a `turn/start` to a turn that is still ending, and answers with that turn's ID.
    @Test func aTurnStartAddedToTheFailedTurnEndsWithIt() async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        let scheduler = ManualTimeoutScheduler()
        agent.session.failedTurnScheduler = scheduler
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        agent.reportError()
        try await scheduler.advanceOnceScheduled(by: CodexSession.failedTurnTimeout)
        try await waitUntil { !agent.session.isWorking }

        agent.session.submit(text: "Again")
        try await waitUntil { requests("turn/start", agent).count == 2 }
        agent.finishTurn("failed")
        #expect(agent.session.isWorking)
        try answerTurnStart(agent, id: "turn-1")

        try await waitUntil { !agent.session.isWorking }
        #expect(agent.outcomes.map(\.isError) == [true, true])
    }

    @Test func aFailedTurnThatCompletesLeavesNoTimeout() async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        let scheduler = ManualTimeoutScheduler()
        agent.session.failedTurnScheduler = scheduler
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        agent.reportError()
        #expect(scheduler.pendingCount == 1)
        #expect(!agent.session.canSteer)
        agent.finishTurn("failed")
        #expect(scheduler.pendingCount == 0)
        #expect(!agent.session.isWorking)
        #expect(agent.session.lastError == "out of quota")
    }

    @Test func anErrorForAnotherTurnLeavesTheRunningOneAlone() async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)

        agent.reportError(turn: "rejected-request")

        #expect(agent.session.isWorking)
        #expect(agent.outcomes.isEmpty)
        #expect(agent.session.lastError == "out of quota")
    }

    // MARK: - An alert whose steer is still in flight

    @Test(arguments: [false, true])
    func anAlertInFlightWhenTheTurnEndsArrivesOnce(refused: Bool) async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        try await steeredAlert(agent)

        try answerSteer(agent, refused: refused)
        agent.finishTurn()
        #expect(requests("turn/start", agent).count == 1)
        try await waitUntil { !agent.session.isSteering }
        try await Task.sleep(for: .milliseconds(50))

        #expect(requests("turn/steer", agent).count == 1)
        #expect(requests("turn/start", agent).filter { $0.contains("quota_alert") }.count == (refused ? 1 : 0))
        #expect(agent.session.isWorking == refused)
        #expect(agent.session.userMessagePreamble?() == nil)
    }

    /// A rate limit update quiets the alert while Codex decides whether to take it.
    @Test(arguments: [false, true])
    func anAlertQuietedInFlightArrivesOnce(refused: Bool) async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        try await steeredAlert(agent)

        agent.coordinator.holdQuotaAlerts(for: agent.tab.id, on: ["5h"])
        try answerSteer(agent, refused: refused)
        try await waitUntil { !agent.session.isSteering || requests("turn/steer", agent).count > 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(requests("turn/steer", agent).count == 1)
        agent.finishTurn()

        #expect(!agent.session.isWorking)
        #expect(agent.session.userMessagePreamble?()?.wire.plainText.contains("quota_alert") == (refused ? true : nil))
    }

    /// The watch ends while Codex decides whether to take the alert.
    @Test(arguments: [false, true])
    func anAlertCodexRefusesIsDroppedOnceItsWatchEnds(ended: Bool) async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        try agent.command("item/started")

        await agent.coordinator.deliverQuotaAlert(Self.alertNote, to: agent.tab, isQuiet: false).value
        try await waitUntil { !requests("turn/steer", agent).isEmpty }
        if ended { agent.coordinator.withdrawQuotaAlerts(from: agent.tab.id, on: nil) }
        try answerSteer(agent, refused: true)
        try await waitUntil { !agent.session.isSteering }

        agent.finishTurn()
        #expect(agent.session.isWorking == !ended)
        #expect(agent.session.userMessagePreamble?() == nil)
    }

    @Test func anAlertIsSteeredOnlyWhileAToolCallIsOpen() async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        try agent.command("item/started")
        try agent.command("item/completed")

        await agent.coordinator.deliverQuotaAlert(Self.alertNote, to: agent.tab, isQuiet: false).value
        #expect(agent.session.hostMessagesAwaitingToolCall.count == 1)
        #expect(!agent.session.isSteering)

        try agent.command("item/started", id: "c2")
        try await waitUntil { requests("turn/steer", agent).count == 1 }
        try answerSteer(agent)
        try await waitUntil { !agent.session.isSteering && agent.session.hostMessagesAwaitingToolCall.isEmpty }
    }

    @Test(arguments: [false, true])
    func theTurnReportsBeforeAnAlertThatFoundNoToolCall(quiet: Bool) async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        await agent.coordinator.deliverQuotaAlert(Self.alertNote, to: agent.tab, isQuiet: quiet).value
        try agent.reply("DONE")
        agent.finishTurn()

        #expect(agent.outcomes.map(\.text) == ["DONE"])
        #expect(requests("turn/steer", agent).isEmpty)
        #expect(agent.session.isWorking == !quiet)
        #expect(agent.session.userMessagePreamble?()?.wire.plainText.contains("quota_alert") == (quiet ? true : nil))
    }

    /// Codex reads a steered message in its next request, which may come only
    /// after the reply that finished the work.
    @Test(arguments: [false, true])
    func theAnswerToALateAlertIsNotTheReport(isLate: Bool) async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        try agent.command("item/started")
        await agent.coordinator.deliverQuotaAlert(Self.alertNote, to: agent.tab, isQuiet: false).value
        try await waitUntil { !requests("turn/steer", agent).isEmpty }
        try agent.command("item/completed")
        try answerSteer(agent)
        try await waitUntil { !agent.session.isSteering && agent.session.hostMessagesAwaitingToolCall.isEmpty }

        try agent.reply("First")
        if !isLate {
            try agent.command("item/started", id: "c2")
            try agent.command("item/completed", id: "c2")
        }
        let alert: [String: JSONValue] = ["id": .string("alert"), "type": .string("userMessage"), "content": .array([
            .object(["type": .string("text"), "text": .string(Self.alertNote.text)])
        ])]
        try agent.receive("item/started", alert)
        try agent.receive("item/completed", alert)
        try agent.reply("Second")
        agent.finishTurn()

        let outcome = try #require(agent.outcomes.first)
        #expect(outcome.text == (isLate ? "First" : "Second"))
        #expect(outcome.replyID?.hasSuffix(isLate ? "First" : "Second") == true)
    }

    @Test func stoppingATurnHoldsWhatNobodyAskedForInTheQueue() async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        agent.session.submit(QueuedMessage(parts: [.host(HostMessage(notes: [Self.alertNote]))]))
        agent.session.submit(text: "Then this")

        agent.session.interrupt()
        agent.finishTurn("interrupted")

        #expect(agent.session.queuedMessages.map(\.plainText) == ["Then this"])
        #expect(!agent.session.isWorking)
        #expect(agent.session.userMessagePreamble?()?.wire.plainText.contains("quota_alert") == true)
    }

    @Test func aStoppedTurnTakesNoAlert() async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        try agent.command("item/started")
        agent.session.interrupt()
        await agent.coordinator.deliverQuotaAlert(Self.alertNote, to: agent.tab, isQuiet: false).value
        agent.finishTurn("interrupted")

        #expect(requests("turn/steer", agent).isEmpty)
        #expect(!agent.session.isWorking)
    }

    private static let plan: [String: JSONValue] = [
        "id": .string("proposal"), "type": .string("plan"), "text": .string("Build it")
    ]

    @Test func aSteeredAlertLeavesThePlanUp() async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        try agent.receive("item/completed", Self.plan)
        try agent.command("item/started")
        await agent.coordinator.deliverQuotaAlert(Self.alertNote, to: agent.tab, isQuiet: false).value
        try await waitUntil { !requests("turn/steer", agent).isEmpty }
        try answerSteer(agent)
        try await waitUntil { !agent.session.isSteering && agent.session.hostMessagesAwaitingToolCall.isEmpty }

        #expect(agent.session.planProposal?.markdown == "Build it")
    }

    @Test(arguments: [false, true])
    func nothingWakesAnAgentWhosePlanWaits(arrivesFirst: Bool) async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        if arrivesFirst {
            #expect(agent.coordinator.deliver(Self.alertNote, to: agent.tab, wakes: true) == .queued)
        }
        try agent.receive("item/completed", Self.plan)
        agent.finishTurn()
        if !arrivesFirst {
            #expect(agent.coordinator.deliver(Self.alertNote, to: agent.tab, wakes: true) == .heldForUser)
        }
        #expect(!agent.session.isWorking)
        #expect(agent.session.planProposal != nil)

        try await waitUntil { agent.session.implementPlan(feedback: "Keep the old API") }
        try await waitUntil { requests("turn/start", agent).count == 2 }
        let answer = try #require(requests("turn/start", agent).last)
        #expect(answer.contains("quota_alert") && answer.contains("Keep the old API"))
        #expect(agent.session.planProposal == nil)
    }

    @Test(arguments: [false, true])
    func aReceiptPromisesATurnAfterThePlanOnlyToAMessageThatWakes(isQuiet: Bool) async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        agent.session.setPermissionProfile(.codexWorkspace)
        try agent.receive("item/completed", Self.plan)
        agent.finishTurn()
        let (sender, messaging) = try agent.addSender()

        let receipt = try messaging.send(
            .init(tabID: sender.id, to: agent.tab.id.uuidString, text: "Schema is final", quiet: isQuiet), by: .agent
        ).get()
        #expect(receipt.delivery == .held && receipt.needsUser == nil)
        #expect(receipt.holdReason == (isQuiet ? .quiet : .planAwaitsAnswer))
    }

    @Test(arguments: [true, false], ["", "Keep the old API"])
    func onlyTypedFeedbackOnAPlanCarriesHeldNotes(approves: Bool, feedback: String) async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        try agent.receive("item/completed", Self.plan)
        agent.finishTurn()
        #expect(agent.coordinator.deliver(Self.alertNote, to: agent.tab, wakes: false) == .heldForUser)

        try await waitUntil {
            approves ? agent.session.implementPlan(feedback: feedback) : agent.session.requestPlanChanges(feedback)
        }
        try await waitUntil { requests("turn/start", agent).count == 2 }
        #expect(requests("turn/start", agent).last?.contains("quota_alert") == !feedback.isEmpty)
        #expect((agent.session.userMessagePreamble?() != nil) == feedback.isEmpty)
    }

    @Test(arguments: ["Blue", "Teal"])
    func onlyATypedAnswerToAQuestionCarriesHeldNotes(answer: String) async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        try agent.receive("item/completed", [
            "id": .string("question"), "type": .string("agentMessage"), "text": .string("Which color?"),
            "questions": .array([.object(["title": .string("Which color?"), "options": .array([.string("Blue"), .string("Green")])])])
        ])
        agent.finishTurn()
        #expect(agent.coordinator.deliver(Self.alertNote, to: agent.tab, wakes: false) == .heldForUser)

        let question = try #require(agent.session.asyncQuestions.first)
        try await waitUntil { agent.session.canAnswerAsyncQuestion(question) }
        agent.session.answerAsyncQuestion(question, answers: [question.questions[0].id: answer])
        try await waitUntil { requests("turn/start", agent).count == 2 }
        let isTyped = answer == "Teal"
        #expect(requests("turn/start", agent).last?.contains(answer) == true)
        #expect(requests("turn/start", agent).last?.contains("quota_alert") == isTyped)
        #expect((agent.session.userMessagePreamble?() != nil) == !isTyped)
    }

    @Test func pickingAnOptionEndsAnInterrupt() async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        try agent.receive("item/completed", [
            "id": .string("question"), "type": .string("agentMessage"), "text": .string("Which color?"),
            "questions": .array([.object(["title": .string("Which color?"), "options": .array([.string("Blue")])])])
        ])
        agent.session.setPermissionProfile(.codexWorkspace)
        agent.session.submit(text: "Carry on")
        agent.finishTurn()
        try await waitUntil { requests("turn/start", agent).count == 2 }
        // The access is known once Plume has read the answer.
        try answerTurnStart(agent, id: "turn-2")
        agent.startTurn("turn-2")
        // An interrupted turn takes its own questions with it, not older ones.
        let question = try #require(agent.session.asyncQuestions.first)
        try await waitUntil { RecipientAccess(of: agent.tab) == .limited }
        agent.finishTurn("interrupted", id: "turn-2")
        #expect(agent.coordinator.deliver(Self.alertNote, to: agent.tab, wakes: true) == .heldForUser)

        try await waitUntil { agent.session.canAnswerAsyncQuestion(question) }
        agent.session.answerAsyncQuestion(question, answers: [question.questions[0].id: "Blue"])
        try await waitUntil { requests("turn/start", agent).count == 3 }
        let pick = try #require(requests("turn/start", agent).last)
        #expect(pick.contains("Blue") && !pick.contains("quota_alert"))
        try answerTurnStart(agent, id: "turn-3")
        agent.startTurn("turn-3")
        try await waitUntil { RecipientAccess(of: agent.tab) == .limited }

        agent.finishTurn(id: "turn-3")
        try #require(agent.session.isWorking)
        try await waitUntil { requests("turn/start", agent).count == 4 }
        #expect(requests("turn/start", agent).last?.contains("quota_alert") == true)
    }

    /// Plume can't tell the access of an agent whose `turn/start` Codex
    /// hasn't answered.
    @Test func aQueuedParentsMessageDoesNotHoldALimitedAgentsNotes() async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent)
        agent.session.setPermissionProfile(.codexWorkspace)
        agent.session.submit(text: "Carry on")
        agent.finishTurn()
        try await waitUntil { requests("turn/start", agent).count == 2 }
        try answerTurnStart(agent, id: "turn-2")
        agent.startTurn("turn-2")
        try await waitUntil { RecipientAccess(of: agent.tab) == .limited }
        agent.session.submit(QueuedMessage(parts: [.host(HostMessage(
            display: [.text("Rebase first")], wire: [.text("Rebase first")], origin: .fromParent(text: "Rebase first")
        ))]))
        var note = ChildSessionWakePolicy.Note(childID: nil, text: "Schema is final", kind: .fromOutside)
        note.isFromLimitedSender = true
        #expect(agent.coordinator.deliver(note, to: agent.tab, wakes: true) == .queued)

        agent.finishTurn(id: "turn-2")
        #expect(RecipientAccess(of: agent.tab) == .unknown)
        try await waitUntil { requests("turn/start", agent).count == 3 }
        #expect(requests("turn/start", agent).last?.contains("Rebase first") == true)
        try answerTurnStart(agent, id: "turn-3")
        agent.startTurn("turn-3")
        try await waitUntil { RecipientAccess(of: agent.tab) == .limited }

        agent.finishTurn(id: "turn-3")
        try #require(agent.session.isWorking)
        try await waitUntil { requests("turn/start", agent).count == 4 }
        #expect(requests("turn/start", agent).last?.contains("Schema is final") == true)
    }

    /// The relaunch learns of the plan only once it has read the history.
    @Test func aResumedPlanHoldsTheAlertThatResumedIt() async throws {
        let agent = try NotedAgent()
        defer { agent.forget() }
        agent.session.submit(QueuedMessage(parts: [.host(HostMessage(notes: [Self.alertNote]))]))
        _ = try await startedTurn(agent.session, client: agent.client, sent: agent.sent, history: [
            .object(["turnId": .string("planning"), "item": .object(Self.plan)])
        ])

        let starts = requests("turn/start", agent)
        #expect(starts.count == 1)
        #expect(starts.first?.contains("quota_alert") == true && starts.first?.contains("start") == true)
        #expect(agent.session.queuedMessages.isEmpty)
    }

    @Test func aSteerWithoutAnAddressableTurnIsRetainedByTheCaller() async {
        let (session, _, _) = makeSession()
        #expect(!session.canSteer)
        #expect(!(await session.steer(text: "keep this draft")))
        #expect(session.queuedMessages.isEmpty)
    }

    @Test func implementingAPlanQueuesANewCodeModeTurn() {
        let (session, client, _) = makeSession()
        defer { session.itemStore.forget(tabID: session.tabID) }
        session.setCollaborationMode(.plan)
        client.receive(#"{"method":"item/completed","params":{"turnId":"planning","item":{"id":"proposal","type":"plan","text":"Build it"}}}"#)
        #expect(session.planProposal?.markdown == "Build it")

        session.implementPlan(feedback: " Preserve compatibility ")

        #expect(session.collaborationMode == .default)
        #expect(session.planProposal == nil)
        #expect(session.queuedMessages.map(\.plainText) == ["Implement the proposed plan with this feedback:\n\nPreserve compatibility"])
        #expect(session.supportsPlanApproval)
        #expect(session.sessionCostUSD == nil)
    }

    @Test func rejectingAPlanQueuesFeedbackInPlanMode() {
        let (session, client, _) = makeSession()
        defer { session.itemStore.forget(tabID: session.tabID) }
        client.receive(#"{"method":"item/completed","params":{"turnId":"planning","item":{"id":"proposal","type":"plan","text":"Build it"}}}"#)

        session.requestPlanChanges(" Keep the old API ")

        #expect(session.collaborationMode == .plan)
        #expect(session.planProposal == nil)
        #expect(session.queuedMessages.map(\.plainText) == ["Revise the proposed plan with this feedback:\n\nKeep the old API"])
    }

    @Test func planDecisionWaitsForThePlanningTurnToFinish() {
        let (session, client, _) = makeSession()
        defer { session.itemStore.forget(tabID: session.tabID) }
        client.receive(#"{"method":"turn/started","params":{"turn":{"id":"planning"}}}"#)
        client.receive(#"{"method":"item/completed","params":{"turnId":"planning","item":{"id":"proposal","type":"plan","text":"Build it"}}}"#)

        #expect(!session.implementPlan())
        #expect(session.planProposal != nil)
        #expect(session.queuedMessages.isEmpty)
    }

    @Test func stopThenRefreshConversationKeepsPausedQueuePausedAndNewMessageUnpauses() async throws {
        let context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = try #require(task.tabs.first)
        tab.provider = .codex
        tab.transport = .headless
        tab.agentSessionID = "th-refresh"

        let previousFactory = CodexAppServerClient.debugClientFactory
        var turnStartTextsByClient: [ObjectIdentifier: [String]] = [:]
        var lastCreatedClient: CodexAppServerClient?
        var holdHandshake = false
        var resumeHandshake: (() -> Void)?

        CodexAppServerClient.debugClientFactory = {
            var clientBox: CodexAppServerClient?
            let client = CodexAppServerClient { line in
                guard let request = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
                      let id = request["id"],
                      let method = request["method"]?.stringValue
                else { return true }
                @MainActor func respond(_ result: JSONValue) {
                    let encoded = try! JSONEncoder().encode(JSONValue.object(["id": id, "result": result]))
                    clientBox?.receive(String(decoding: encoded, as: UTF8.self))
                }
                switch method {
                case "initialize":
                    respond(.object([:]))
                case "thread/resume", "thread/start":
                    let payload: JSONValue = .object([
                        "thread": .object(["id": .string("th-refresh"), "turns": .array([])]),
                        "runtimeWorkspaceRoots": .array([])
                    ])
                    if holdHandshake {
                        resumeHandshake = { respond(payload) }
                    } else {
                        respond(payload)
                    }
                case "turn/start":
                    if let client = clientBox,
                       let text = request["params"]?["input"]?.arrayValue?.first?["text"]?.stringValue {
                        turnStartTextsByClient[ObjectIdentifier(client), default: []].append(text)
                    }
                    let count = clientBox.map { turnStartTextsByClient[ObjectIdentifier($0), default: []].count } ?? 1
                    respond(.object(["turn": .object(["id": .string("turn-\(count)")])]))
                case "turn/interrupt":
                    respond(.object([:]))
                    clientBox?.receive(#"{"method":"turn/completed","params":{"threadId":"th-refresh","turn":{"id":"turn-1","status":"interrupted"}}}"#)
                default:
                    respond(.object(["data": .array([])]))
                }
                return true
            }
            clientBox = client
            lastCreatedClient = client
            return client
        }
        defer {
            CodexAppServerClient.debugClientFactory = previousFactory
            AgentSessionManager.shared.closeSession(for: tab.id)
            CodexItemStore.shared.forget(tabID: tab.id)
            CodexSubagentStore.shared.forget(tabID: tab.id)
            StatusEngine.shared.forget(tabID: tab.id, taskID: task.id)
        }

        AgentLauncher.launch(blocks: [], task: task, tab: tab, resumeSessionID: "th-refresh")
        let first = try #require(AgentSessionManager.shared.existingSession(for: tab.id) as? CodexSession)
        let firstClientID = ObjectIdentifier(try #require(lastCreatedClient))
        try await waitUntil { first.sessionID == "th-refresh" && !first.isLoadingHistory }

        // Start a turn, queue a message, then Stop -> queue is paused.
        first.submit(text: "Running turn")
        try await waitUntil {
            first.isWorking && turnStartTextsByClient[firstClientID] == ["Running turn"]
        }
        first.submit(text: "Paused message")
        first.interrupt()
        try await waitUntil { !first.isWorking }
        #expect(first.queuedMessages == [[.text("Paused message")]])

        // Refresh Conversation: the new session keeps the paused queue paused after connecting.
        AgentLauncher.refresh(task: task, tab: tab)
        let second = try #require(AgentSessionManager.shared.existingSession(for: tab.id) as? CodexSession)
        let secondClientID = ObjectIdentifier(try #require(lastCreatedClient))
        #expect(second !== first)
        try await waitUntil { second.sessionID == "th-refresh" && !second.isLoadingHistory }
        for _ in 0..<10 { await Task.yield() }
        #expect(!second.isWorking)
        #expect(second.queuedMessages == [[.text("Paused message")]])
        #expect(turnStartTextsByClient[secondClientID, default: []].isEmpty)

        // Refresh again while handshake is held: submitting a new message before ready unpauses and goes first.
        holdHandshake = true
        AgentLauncher.refresh(task: task, tab: tab)
        let third = try #require(AgentSessionManager.shared.existingSession(for: tab.id) as? CodexSession)
        let thirdClientID = ObjectIdentifier(try #require(lastCreatedClient))
        #expect(third !== second)
        try await waitUntil { resumeHandshake != nil }
        third.submit(text: "Fresh message")
        #expect(third.queuedMessages == [[.text("Fresh message")], [.text("Paused message")]])
        resumeHandshake?()
        try await waitUntil {
            third.sessionID == "th-refresh"
                && !third.isLoadingHistory
                && turnStartTextsByClient[thirdClientID] == ["Fresh message"]
        }
        #expect(third.queuedMessages == [[.text("Paused message")]])
    }

    private func answer(
        _ method: String,
        result: JSONValue,
        client: CodexAppServerClient,
        sent: () -> [String],
        cursor: inout Int
    ) async throws {
        // Catalog and background inventory refresh independently after startup.
        // They are not part of the ordered turn-control exchange under test.
        func requests() -> [String] {
            sent().filter {
                decodedObject($0)?["id"] != nil
                    && !["skills/list", "thread/backgroundTerminals/list"].contains(requestMethod(in: $0) ?? "")
            }
        }
        try await waitUntil {
            requests().indices.contains(cursor) && requestMethod(in: requests()[cursor]) == method
        }
        let request = try #require(decodedObject(requests()[cursor]))
        let id = try #require(request["id"])
        cursor += 1
        let response = try JSONEncoder().encode(JSONValue.object(["id": id, "result": result]))
        client.receive(String(decoding: response, as: UTF8.self))
    }

    private func requestMethod(in line: String) -> String? {
        decodedObject(line)?["method"]?.stringValue
    }

    private func decodedObject(_ line: String) -> [String: JSONValue]? {
        guard let data = line.data(using: .utf8),
              case .object(let object)? = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return nil }
        return object
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        while !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}
