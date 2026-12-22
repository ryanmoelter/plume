import Foundation
import Testing
@testable import Plume

/// An interrupt takes back what only another agent or Plume wrote into the
/// running turn, before the CLI can run it as a turn of its own. What the
/// user or the parent session sent still runs. A withdrawal that comes too
/// late ends the turn the CLI started.
@MainActor
struct InterruptedHostMessageTests {
    private final class Recorder {
        var lines: [String] = []
        var returned: [HostMessage] = []
        var outcomes: [AgentTurnOutcome] = []
    }

    private static let alert = HostMessage(display: [.text("shown")], wire: [.text("ALERT")], origin: .outsideNotes([]))
    private static let requesting = #"{"type":"system","subtype":"status","status":"requesting"}"#
    private static let result = #"{"type":"result","subtype":"success","is_error":false,"result":"DONE"}"#

    /// A session mid-turn.
    private func makeSession() -> (HeadlessSession, StatusEngine, Recorder) {
        let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker())
        let session = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: engine)
        session.queuedMessageDelivery = { .endOfTurn }
        engine.register(tabID: session.tabID, taskID: session.taskID)
        let recorder = Recorder()
        session.debugLineSink = { recorder.lines.append($0) }
        session.onHostMessagesReturned = { recorder.returned += $0 }
        session.onTurnFinished = { recorder.outcomes.append($0) }
        session.submit(text: "busy")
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
        let (session, _, recorder) = makeSession()
        #expect(session.steer(Self.alert, startsNoTurn: false))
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
        let (session, engine, recorder) = makeSession()
        #expect(session.steer(Self.alert, startsNoTurn: false))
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
        let (session, _, recorder) = makeSession()
        session.sendNow(appending: [.text("mine")])
        #expect(session.steer(Self.alert, startsNoTurn: false))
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
        let (session, _, recorder) = makeSession()
        #expect(session.steer(Self.alert, startsNoTurn: false))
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
        let (session, _, recorder) = makeSession()
        #expect(session.steer(
            HostMessage(display: [.text("Go")], wire: [.text("Go")], origin: .fromParent(text: "Go")), startsNoTurn: false
        ))
        session.interrupt()
        #expect(try requests(recorder).map(\.subtype) == ["interrupt"])
    }

    @Test func aStoppedMessageIsHeldWhenTheProcessExits() throws {
        let (session, _, recorder) = makeSession()
        #expect(session.steer(Self.alert, startsNoTurn: false))
        session.interrupt()
        session.debugExit(status: 1, errorLine: nil)
        #expect(recorder.returned == [Self.alert])
        #expect(session.queuedMessages.isEmpty)
    }

    @Test func aDiscardedMessageIsNeverGivenBack() throws {
        let (session, _, recorder) = makeSession()
        #expect(session.steer(Self.alert, startsNoTurn: false))
        session.discardUnreadHostMessages { _ in true }
        session.debugExit(status: 1, errorLine: nil)
        #expect(recorder.returned.isEmpty)
        #expect(session.queuedMessages.isEmpty)
    }
}
