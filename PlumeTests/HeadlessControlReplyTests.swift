import Foundation
import Testing
@testable import Plume

/// What a headless session does with the CLI's answers to a rewind and a
/// title request, and with the CLI withdrawing a permission request.
@MainActor
struct HeadlessControlReplyTests {
    private let engine = StatusEngine(backgroundTasks: BackgroundTaskTracker())
    private let session: HeadlessSession
    private let sent = Lines()

    private final class Lines {
        var last: String?
    }

    init() {
        session = HeadlessSession(tabID: UUID(), taskID: UUID(), statusEngine: engine)
        engine.register(tabID: session.tabID, taskID: session.taskID)
        let sent = sent
        session.debugLineSink = { sent.last = $0 }
    }

    private func receive(_ line: String) throws {
        session.handle(try #require(StreamJSONDecoder.decode(line: line)))
    }

    private func reply(_ payload: String) throws {
        let request = try JSONDecoder().decode(JSONValue.self, from: Data(try #require(sent.last).utf8))
        let id = try #require(request["request_id"]?.stringValue)
        try receive(#"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":\#(payload)}}"#)
    }

    private func rewind(_ payload: String) throws {
        session.rewindConversation(to: "message-2", lastSeenMessageID: "message-9")
        try reply(payload)
    }

    private func title(_ payload: String) throws {
        session.requestSessionTitle(description: "Fix the login")
        try reply(payload)
    }

    @Test(arguments: [
        ("turn_running", "Wait for the current turn to finish."),
        ("target_not_found", "That message is no longer part of this conversation."),
        ("something_new", "The conversation could not be rewound."),
    ])
    func aRefusedRewindSaysWhyAndCutsNothing(reason: String, message: String) throws {
        defer { DraftStore.shared.forget(tabID: session.tabID) }
        try rewind(#"{"rewound":false,"reason":"\#(reason)","prefillText":"old prompt"}"#)

        #expect(session.rewindFailure == message)
        #expect(session.rewoundBeforeMessageID == nil)
        #expect(DraftStore.shared.draft(forTab: session.tabID).isEmpty)
    }

    @Test func aRewindCutsAtItsTargetAndGivesTheMessageBack() throws {
        defer { DraftStore.shared.forget(tabID: session.tabID) }
        try rewind(#"{"rewound":false,"reason":"turn_running"}"#)
        try rewind(#"{"rewound":true,"prefillText":"old prompt"}"#)

        #expect(session.rewindFailure == nil)
        #expect(session.rewoundBeforeMessageID == "message-2")
        #expect(DraftStore.shared.draft(forTab: session.tabID) == "old prompt")
    }

    @Test func aGeneratedTitleNamesTheTabAndAnEmptyOneKeepsIt() throws {
        defer { TitleStore.shared.forget(tabID: session.tabID) }
        try title(#"{"title":"Fix login"}"#)
        #expect(TitleStore.shared.title(forTab: session.tabID) == "Fix login")
        #expect(TitleStore.shared.source(forTab: session.tabID) == .reply)

        try title(#"{"title":"  "}"#)
        #expect(TitleStore.shared.title(forTab: session.tabID) == "Fix login")
        try title(#"{"title":null}"#)
        #expect(TitleStore.shared.title(forTab: session.tabID) == "Fix login")
    }

    @Test func aWithdrawnPermissionRequestStopsAsking() throws {
        for id in ["r1", "r2"] {
            try receive(#"{"type":"control_request","request_id":"\#(id)","request":{"subtype":"can_use_tool","tool_name":"Write","input":{}}}"#)
        }
        try receive(#"{"type":"control_cancel_request","request_id":"r1"}"#)
        #expect(session.pendingPermissions.map(\.id) == ["r2"])
        #expect(engine.ownStatus(forTab: session.tabID) == .permissionNeeded)

        try receive(#"{"type":"control_cancel_request","request_id":"r2"}"#)
        #expect(session.pendingPermissions.isEmpty)
        #expect(engine.ownStatus(forTab: session.tabID) == .awaitingReply)
    }
}
