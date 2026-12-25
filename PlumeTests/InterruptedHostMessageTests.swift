import Foundation
import Testing
@testable import Plume

/// An interrupt takes back what only another agent or Plume wrote into the
/// running turn, before the CLI can run it as a turn of its own. What the
/// user or the parent session sent still runs. A withdrawal that comes too
/// late ends the turn the CLI started, and no turn after that one.
@MainActor
struct InterruptedHostMessageTests {
    private final class Recorder {
        var lines: [String] = []
        var returned: [HostMessage] = []
        var missed: [HostMessage] = []
        var outcomes: [AgentTurnOutcome] = []
    }

    private static let alert = HostMessage(display: [.text("shown")], wire: [.text("ALERT")], origin: .outsideNotes([]))
    private static let quietAlert = HostMessage(
        display: [.text("shown")], wire: [.text("QUIET")], origin: .outsideNotes([], wakes: false)
    )
    private static let toolCall = #"{"type":"assistant","uuid":"a1","parent_tool_use_id":null,"message":{"id":"m1","role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"sleep 5"}}]}}"#
    private static let requesting = #"{"type":"system","subtype":"status","status":"requesting"}"#
    private static let result = #"{"type":"result","subtype":"success","is_error":false,"result":"DONE"}"#

    /// A session mid-turn, with a tool call open.
    private func makeSession(prompt: HostMessage? = nil) throws -> (HeadlessSession, StatusEngine, Recorder) {
        let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker())
        let session = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: engine)
        session.queuedMessageDelivery = { .endOfTurn }
        engine.register(tabID: session.tabID, taskID: session.taskID)
        let recorder = Recorder()
        session.debugLineSink = { recorder.lines.append($0) }
        session.onHostMessagesReturned = { messages, _ in recorder.returned += messages }
        session.onHostMessagesMissedTurn = { recorder.missed += $0 }
        session.onTurnFinished = { recorder.outcomes.append($0) }
        if let prompt {
            session.submit(QueuedMessage(parts: [.host(prompt)]))
        } else {
            session.submit(text: "busy")
        }
        try receive(session, Self.toolCall)
        recorder.lines = []
        return (session, engine, recorder)
    }

    private func receive(_ session: HeadlessSession, _ line: String) throws {
        session.handle(try #require(StreamJSONDecoder.decode(line: line)))
    }

    private func requests(_ recorder: Recorder) throws -> [(subtype: String, id: String)] {
        try recorder.lines.compactMap { line in
            let json = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
            guard let subtype = json["request"]?["subtype"]?.stringValue, let id = json["request_id"]?.stringValue else { return nil }
            return (subtype, id)
        }
    }

    private func answer(_ session: HeadlessSession, _ recorder: Recorder, _ subtype: String, payload: String = "{}") throws {
        let id = try #require(try requests(recorder).last { $0.subtype == subtype }?.id)
        try receive(
            session,
            #"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":\#(payload)}}"#
        )
    }

    @Test func theWithdrawalGoesOutBeforeTheInterrupt() throws {
        let (session, _, recorder) = try makeSession()
        #expect(session.steer(Self.alert))
        session.interrupt()

        #expect(try requests(recorder).map(\.subtype) == ["cancel_async_message", "interrupt"])
        #expect(!recorder.lines.contains { $0.contains("cancel_queued") })
        try answer(session, recorder, "cancel_async_message", payload: #"{"cancelled":true}"#)
        #expect(recorder.returned == [Self.alert])
        try receive(session, Self.result)
        #expect(!session.isWorking)
        #expect(recorder.outcomes.map(\.wasInterrupted) == [true])
        #expect(session.queuedMessages.isEmpty)
    }

    @Test func aTurnStartedByALateWithdrawalIsInterrupted() throws {
        let (session, engine, recorder) = try makeSession()
        #expect(session.steer(Self.alert))
        session.interrupt()
        try answer(session, recorder, "cancel_async_message", payload: #"{"cancelled":false}"#)
        try answer(session, recorder, "interrupt")
        try receive(session, Self.result)

        try receive(session, Self.requesting)
        #expect(try requests(recorder).filter { $0.subtype == "interrupt" }.count == 2)
        try receive(session, Self.result)

        #expect(!session.isWorking)
        #expect(engine.status(forTab: session.tabID) == .interrupted)
        #expect(recorder.outcomes.last?.wasInterrupted == true)
        #expect(recorder.returned.isEmpty)
    }

    @Test func theUsersOwnMessageIsLeftToRun() throws {
        let (session, _, recorder) = try makeSession()
        session.sendNow(appending: [.text("mine")])
        #expect(session.steer(Self.alert))
        session.submit(text: "queued")
        session.interrupt()

        #expect(try requests(recorder).map(\.subtype) == ["cancel_async_message", "interrupt"])
        try answer(session, recorder, "cancel_async_message", payload: #"{"cancelled":true}"#)
        #expect(session.deliveringMessages.map(\.blocks) == [[.text("mine")]])
        try answer(session, recorder, "interrupt")
        try receive(session, Self.result)
        try receive(session, Self.requesting)

        #expect(try requests(recorder).filter { $0.subtype == "interrupt" }.count == 1)
        #expect(session.isWorking)
        #expect(recorder.lines.filter { $0.contains("mine") }.count == 1)
        #expect(session.queuedMessages.map(\.plainText) == ["queued"])
        try receive(session, Self.result)
        #expect(recorder.lines.filter { $0.contains("queued") }.count == 1)
    }

    /// The user's message shares the turn, so it runs even though the alert
    /// came too late to withdraw.
    @Test func aTurnThatAlsoCarriesTheUsersMessageRuns() throws {
        let (session, _, recorder) = try makeSession()
        #expect(session.steer(Self.alert))
        session.sendNow(appending: [.text("mine")])
        session.interrupt()
        try answer(session, recorder, "cancel_async_message", payload: #"{"cancelled":false}"#)
        try answer(session, recorder, "interrupt")
        try receive(session, Self.result)
        try receive(session, Self.requesting)

        #expect(session.isWorking)
        #expect(try requests(recorder).filter { $0.subtype == "interrupt" }.count == 1)
    }

    @Test func aParentsMessageIsLeftToRun() throws {
        let (session, _, recorder) = try makeSession()
        #expect(session.steer(
            HostMessage(display: [.text("Go")], wire: [.text("Go")], origin: .fromParent(text: "Go"))
        ))
        session.interrupt()
        #expect(try requests(recorder).map(\.subtype) == ["interrupt"])
    }

    @Test func aStoppedMessageIsHeldWhenTheProcessExits() throws {
        let (session, _, recorder) = try makeSession()
        #expect(session.steer(Self.alert))
        session.interrupt()
        session.debugExit(status: 1, errorLine: nil)
        #expect(recorder.returned == [Self.alert])
        #expect(session.queuedMessages.isEmpty)
    }

    @Test func aDiscardedMessageIsNeverGivenBack() throws {
        let (session, _, recorder) = try makeSession()
        #expect(session.steer(Self.alert))
        session.rewriteUnreadHostMessages { _ in nil }
        session.debugExit(status: 1, errorLine: nil)
        #expect(recorder.returned.isEmpty)
        #expect(session.queuedMessages.isEmpty)
    }

    // MARK: - A stopped message that starts no turn

    /// The CLI took it into the interrupted turn, so nothing is left to stop.
    @Test func aStoppedMessageDoesNotOutliveTheTurnItJoined() async throws {
        let (session, _, recorder) = try makeSession()
        session.deliveryGrace = .milliseconds(20)
        #expect(session.steer(Self.alert))
        session.interrupt()
        try answer(session, recorder, "cancel_async_message", payload: #"{"cancelled":false}"#)
        try answer(session, recorder, "interrupt")
        try receive(session, Self.result)
        try await waitUntil { !session.isWorking }
        #expect(session.deliveringMessages.isEmpty)

        try receive(session, Self.requesting)
        #expect(session.isWorking)
        #expect(try requests(recorder).filter { $0.subtype == "interrupt" }.count == 1)
        try receive(session, Self.result)
        #expect(recorder.outcomes.map(\.wasInterrupted) == [true, false])
        #expect(recorder.outcomes.last?.isHostDriven == false)
    }

    /// The answer comes only after the interrupted turn was given up on.
    @Test func aLateAnswerExpiresTheStoppedMessageToo() async throws {
        let (session, _, recorder) = try makeSession()
        session.deliveryGrace = .milliseconds(20)
        #expect(session.steer(Self.alert))
        session.interrupt()
        try answer(session, recorder, "interrupt")
        try receive(session, Self.result)
        try await waitUntil { !session.isWorking }
        #expect(session.deliveringMessages.count == 1)

        try answer(session, recorder, "cancel_async_message", payload: #"{"cancelled":false}"#)
        try await waitUntil { session.deliveringMessages.isEmpty }
        try receive(session, Self.requesting)
        #expect(try requests(recorder).filter { $0.subtype == "interrupt" }.count == 1)
    }

    /// The CLI answers just before it runs the message.
    @Test func aTurnRightAfterALateAnswerIsStillInterrupted() async throws {
        let (session, _, recorder) = try makeSession()
        session.deliveryGrace = .milliseconds(200)
        #expect(session.steer(Self.alert))
        session.interrupt()
        try answer(session, recorder, "interrupt")
        try receive(session, Self.result)
        try await waitUntil { !session.isWorking }
        try answer(session, recorder, "cancel_async_message", payload: #"{"cancelled":false}"#)
        try receive(session, Self.requesting)
        #expect(try requests(recorder).filter { $0.subtype == "interrupt" }.count == 2)
    }

    // MARK: - A message that misses the turn

    /// The tool call closed just after the write, so the CLI runs the message
    /// by itself. The parent still hears about the work it asked for.
    @Test func theFinishedTurnReportsBeforeTheOneTheAlertStarts() throws {
        let brief = HostMessage(display: [.text("Go")], wire: [.text("Go")], origin: .fromParent(text: "Go"))
        let (session, _, recorder) = try makeSession(prompt: brief)
        #expect(session.steer(Self.alert))
        session.submit(text: "queued")
        try receive(session, #"{"type":"result","subtype":"success","is_error":false,"result":"THE REPORT"}"#)
        #expect(recorder.outcomes.isEmpty)
        try receive(session, Self.requesting)

        #expect(recorder.outcomes.map(\.text) == ["THE REPORT"])
        #expect(recorder.outcomes.first?.isParentDriven == true)
        #expect(session.isWorking)
        #expect(session.queuedMessages.map(\.plainText) == ["queued"])

        try receive(session, #"{"type":"result","subtype":"success","is_error":false,"result":"Noted."}"#)
        #expect(recorder.outcomes.map(\.isParentDriven) == [true, false])
        #expect(recorder.outcomes.last?.isHostDriven == true)
    }

    @Test func anAlertThatFindsNoToolCallIsNeverWritten() throws {
        let (session, _, recorder) = try makeSession()
        try receive(
            session,
            #"{"type":"user","uuid":"u1","parent_tool_use_id":null,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"ok"}]}}"#
        )
        #expect(session.steer(Self.alert))
        #expect(recorder.lines.isEmpty)
        try receive(session, Self.result)
        #expect(!session.isWorking)
        #expect(recorder.missed == [Self.alert])
        #expect(recorder.outcomes.count == 1)
    }

    // MARK: - The queue

    /// A relaunch puts what the last process never took in the queue.
    @Test(arguments: [false, true])
    func stoppingATurnHoldsWhatNobodyAskedForInTheQueue(exits: Bool) throws {
        let (session, _, recorder) = try makeSession()
        let brief = HostMessage(display: [.text("shown")], wire: [.text("BRIEF")], origin: .fromParent(text: "BRIEF"))
        session.submit(QueuedMessage(parts: [.host(Self.alert)]))
        session.submit(text: "Then this")
        session.submit(QueuedMessage(parts: [.host(brief)]))

        session.interrupt()
        if exits {
            session.debugExit(status: 1, errorLine: nil)
        } else {
            try receive(session, Self.result)
        }

        #expect(recorder.returned == [Self.alert])
        #expect(!recorder.lines.contains { $0.contains("ALERT") })
        #expect(recorder.lines.contains { $0.contains("Then this") } == !exits)
        #expect(session.queue.last?.parts == [.host(brief)])
    }

    @Test func aQueuedAlertStillRunsWhenTheTurnFinishes() throws {
        let (session, _, recorder) = try makeSession()
        session.submit(QueuedMessage(parts: [.host(Self.alert)]))
        try receive(session, Self.result)
        #expect(recorder.returned.isEmpty)
        #expect(recorder.lines.contains { $0.contains("ALERT") })
    }

    // MARK: - A process that ends

    /// The resume submits the queue, so only what may start a turn stays there.
    @Test(arguments: [true, false], [true, false])
    func onlyAWakingMessageIsKeptForTheReconnect(isWritten: Bool, restarts: Bool) throws {
        let (session, _, recorder) = try makeSession()
        if !isWritten {
            try receive(
                session,
                #"{"type":"user","uuid":"u1","parent_tool_use_id":null,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_1","content":"ok"}]}}"#
            )
        }
        #expect(session.steer(Self.alert) && session.steer(Self.quietAlert))
        #expect(session.deliveringMessages.count == (isWritten ? 2 : 0))
        if restarts {
            _ = session.stopForRestart()
        } else {
            session.debugExit(status: 1, errorLine: nil)
        }
        #expect(session.queue.map(\.parts) == [[.host(Self.alert)]])
        #expect(recorder.returned == [Self.quietAlert])
        #expect(recorder.missed.isEmpty)
    }

    /// Counts polls, since a full run can keep the main actor busy past any
    /// deadline.
    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<1000 where !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(condition())
    }
}
