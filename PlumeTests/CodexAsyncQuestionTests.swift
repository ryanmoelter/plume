import Foundation
import Testing

@testable import Plume

@MainActor
@Suite(.hangGuard)
struct CodexAsyncQuestionTests {
    @Test(arguments: [true, false])
    func sendsAnswersAsTextInTheCurrentTurnOrANewTurn(active: Bool) async throws {
        let server = Server()
        let session = await server.connect()
        defer { session.stop() }

        server.notify("turn/started", turnID: "original")
        server.notify("item/completed", turnID: "original", item: .object([
            "type": .string("plan"), "id": .string("proposal"), "text": .string("Add a color picker")
        ]))
        server.completeQuestion(id: "question", turnID: "original")
        #expect(session.planProposal?.markdown == "Add a color picker")
        #expect(session.isWorking)
        #expect(session.pendingPermissions.isEmpty)
        if !active {
            server.notify("turn/completed", turnID: "original")
            #expect(!session.isWorking)
        }

        let request = try #require(session.asyncQuestions.first)
        #expect(request.id == CodexItemStore.messageID(itemID: "question", turnID: "original"))
        #expect(request.questions.map(\.question) == ["Which color?", "What name?"])
        #expect(request.questions.map { $0.options.map(\.label) } == [["Blue", "Green"], []])
        let color = try #require(request.questions.first)
        let name = try #require(request.questions.last)
        session.answerAsyncQuestion(request, answers: [color.id: "Blue", name.id: "Ocean"])

        let expectedMethod = active ? "turn/steer" : "turn/start"
        var turnRequests = server.turnRequests.makeAsyncIterator()
        let outbound = await turnRequests.next()
        let sent = try #require(outbound)
        #expect(sent["method"]?.stringValue == expectedMethod)
        #expect(sent["params"]?["threadId"]?.stringValue == server.threadID)
        #expect(sent["params"]?["expectedTurnId"]?.stringValue == (active ? "original" : nil))
        let input = try #require(sent["params"]?["input"]?.arrayValue?.first)
        #expect(input["type"]?.stringValue == "text")
        #expect(input["text"]?.stringValue == "Which color?\nBlue\n\nWhat name?\nOcean")
        await waitForObservedCondition { session.asyncQuestions.isEmpty }
        #expect(session.planProposal?.markdown == "Add a color picker")
    }

    @Test(arguments: CodexCollaborationMode.allCases, [true, false])
    func onlyStructuredQuestionsOpenCards(mode: CodexCollaborationMode, child: Bool) async {
        let server = Server()
        let session = await server.connect(mode: mode, child: child)
        defer { session.stop() }

        server.notify("turn/started", turnID: "live")
        server.notify("item/completed", turnID: "live", item: .object([
            "type": .string("agentMessage"), "id": .string("ordinary"),
            "phase": .string("final_answer"), "text": .string("Which color?\n- Blue\n- Green")
        ]))
        #expect(session.asyncQuestions.isEmpty)
        server.completeQuestion(id: "structured", turnID: "live")
        #expect(session.asyncQuestions.count == 1)
        #expect(session.collaborationMode == mode)
    }

    @Test func historicalItemsAndStartedItemsDoNotAskAgain() async {
        let server = Server()
        server.history = [.object(["turnId": .string("old"), "item": server.question(id: "historical")])]
        let session = await server.connect()
        defer { session.stop() }

        #expect(session.itemStore.transcript(forTab: session.tabID)?.messages.count == 1)
        #expect(session.asyncQuestions.isEmpty)
        server.notify("turn/started", turnID: "live")
        server.notify("item/started", turnID: "live", item: server.question(id: "live"))
        #expect(session.asyncQuestions.isEmpty)
        server.completeQuestion(id: "live", turnID: "live")
        #expect(session.asyncQuestions.map(\.id) == [
            CodexItemStore.messageID(itemID: "live", turnID: "live")
        ])
    }

    @Test(arguments: [true, false])
    func childReportsTheQuestionOnlyWhenItHasNoOtherReply(hasReply: Bool) async {
        let server = Server()
        let session = await server.connect(child: true)
        defer { session.stop() }
        var outcome: AgentTurnOutcome?
        session.onTurnFinished = { outcome = $0 }
        server.notify("turn/started", turnID: "original")
        if hasReply {
            server.notify("item/completed", turnID: "original", item: .object([
                "type": .string("agentMessage"), "id": .string("report"),
                "phase": .string("final_answer"), "text": .string("Done")
            ]))
        }
        server.completeQuestion(id: "question", turnID: "original")
        server.notify("turn/completed", turnID: "original")
        let replyID = hasReply ? "report" : "question"
        #expect(outcome?.replyID == CodexItemStore.messageID(itemID: replyID, turnID: "original"))
    }

    @Test func queuedMessagesCannotAnswerALaterQuestion() async {
        let server = Server()
        let session = await server.connect()
        defer { session.stop() }

        server.notify("turn/started", turnID: "original")
        session.submit(text: "Already queued")
        server.completeQuestion(id: "question", turnID: "original")
        session.submit(text: "Follow up")
        #expect(session.removeQueuedMessage(at: 1) != nil)
        server.notify("turn/completed", turnID: "original")
        await waitForObservedCondition { session.canSteer }
        #expect(session.asyncQuestions.count == 1)
    }

    @Test func dismissAndDuplicateNotificationsCannotSendAStaleAnswer() async throws {
        let server = Server()
        let session = await server.connect()
        defer { session.stop() }

        server.notify("turn/started", turnID: "original")
        server.completeQuestion(id: "one", turnID: "original")
        server.completeQuestion(id: "one", turnID: "original")
        server.completeQuestion(id: "two", turnID: "original")
        let firstID = CodexItemStore.messageID(itemID: "one", turnID: "original")
        let secondID = CodexItemStore.messageID(itemID: "two", turnID: "original")
        #expect(session.asyncQuestions.map(\.id) == [firstID, secondID])

        let old = try #require(session.asyncQuestions.first)
        session.dismissAsyncQuestion(old)
        server.completeQuestion(id: "one", turnID: "original")
        #expect(session.asyncQuestions.map(\.id) == [secondID])
        session.answerAsyncQuestion(old, answers: Dictionary(uniqueKeysWithValues: old.questions.map { ($0.id, "STALE") }))

        let current = try #require(session.asyncQuestions.first)
        let color = try #require(current.questions.first)
        let name = try #require(current.questions.last)
        session.answerAsyncQuestion(current, answers: [color.id: "Green", name.id: "Forest"])
        var turnRequests = server.turnRequests.makeAsyncIterator()
        let outbound = await turnRequests.next()
        let sent = try #require(outbound)
        let text = sent["params"]?["input"]?.arrayValue?.first?["text"]?.stringValue
        #expect(text?.contains("Forest") == true)
        #expect(session.isWorking)
    }

    @MainActor
    private final class Server {
        let threadID = UUID().uuidString
        var history: [JSONValue] = []
        let turnRequests: AsyncStream<JSONValue>
        private let turnRequestsContinuation: AsyncStream<JSONValue>.Continuation

        private lazy var client = CodexAppServerClient { [weak self] line in
            self?.receive(line) ?? false
        }

        init() {
            let stream = AsyncStream.makeStream(of: JSONValue.self)
            turnRequests = stream.stream
            turnRequestsContinuation = stream.continuation
        }

        func connect(mode: CodexCollaborationMode = .default, child: Bool = false) async -> CodexSession {
            let session = CodexSession(tabID: UUID(), taskID: UUID(), client: client)
            session.start(
                workingDirectory: nil, resumeThreadID: nil, model: nil, collaborationMode: mode,
                isChildSession: child, environment: [:]
            )
            await waitForObservedCondition { session.sessionID == threadID && !session.isLoadingHistory }
            return session
        }

        func question(id: String) -> JSONValue {
            .object([
                "id": .string(id),
                "type": .string("agentMessage"),
                "text": .string("Which color?\n- Blue\n- Green\nWhat name?"),
                "phase": .string("final_answer"),
                "delivery": .string("async"),
                "questions": .array([
                    .object(["title": .string("Which color?"), "options": .array([.string("Blue"), .string("Green")])]),
                    .object(["title": .string("What name?")])
                ])
            ])
        }

        func completeQuestion(id: String, turnID: String) {
            notify("item/completed", turnID: turnID, item: question(id: id))
        }

        func notify(_ method: String, turnID: String, item: JSONValue? = nil) {
            var params: [String: JSONValue] = ["threadId": .string(threadID)]
            if let item {
                params["item"] = item
                params["turnId"] = .string(turnID)
            } else {
                let status = method == "turn/completed" ? "completed" : "inProgress"
                params["turn"] = .object(["id": .string(turnID), "status": .string(status)])
            }
            deliver(.object(["method": .string(method), "params": .object(params)]))
        }

        private func receive(_ line: String) -> Bool {
            guard let request = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
                  let id = request["id"], let method = request["method"]?.stringValue
            else { return true }

            let result: JSONValue
            switch method {
            case "thread/start":
                result = .object(["thread": .object(["id": .string(threadID), "name": .string("Questions")])])
            case "thread/items/list":
                result = .object(["data": .array(history), "nextCursor": .null])
            case "turn/start":
                turnRequestsContinuation.yield(request)
                result = .object(["turn": .object(["id": .string("next")])])
            case "turn/steer":
                turnRequestsContinuation.yield(request)
                result = .object(["turnId": request["params"]?["expectedTurnId"] ?? .null])
            default:
                result = .object(["data": .array([])])
            }
            deliver(.object(["id": id, "result": result]))
            return true
        }

        private func deliver(_ envelope: JSONValue) {
            do {
                client.receive(String(decoding: try JSONEncoder().encode(envelope), as: UTF8.self))
            } catch {
                Issue.record(error)
            }
        }
    }
}
