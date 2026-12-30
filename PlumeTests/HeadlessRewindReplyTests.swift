import Foundation
import Testing
@testable import Plume

/// A rewind's reply either marks where the conversation was cut and puts the
/// message back in the composer, or changes nothing and says why.
@MainActor
struct HeadlessRewindReplyTests {
    private let tabID = UUID()

    /// Asks for a rewind, answers it, and returns the session. `response` is
    /// the reply's fields beside its request id.
    private func rewind(_ session: HeadlessSession, response: String) throws {
        var sent: [String] = []
        session.debugLineSink = { sent.append($0) }
        session.rewindConversation(to: "target", lastSeenMessageID: "newest")
        let line = try #require(sent.last)
        let request = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        let requestID = try #require(request["request_id"] as? String)
        let reply = #"{"type":"control_response","response":{"request_id":"\#(requestID)",\#(response)}}"#
        session.handle(try #require(StreamJSONDecoder.decode(line: reply)))
    }

    private func makeSession() -> HeadlessSession {
        HeadlessSession(tabID: tabID, taskID: UUID())
    }

    @Test func aRewindMarksTheCutAndRestoresTheMessage() throws {
        defer { DraftStore.shared.forget(tabID: tabID) }
        let session = makeSession()
        try rewind(session, response: #""subtype":"success","response":{"rewound":false,"reason":"turn_running"}"#)
        #expect(session.rewindFailure != nil)

        try rewind(session, response: #""subtype":"success","response":{"rewound":true,"prefillText":"ask again"}"#)

        #expect(session.rewoundBeforeMessageID == "target")
        #expect(session.rewindFailure == nil)
        #expect(DraftStore.shared.draft(forTab: tabID) == "ask again")
    }

    @Test func aRewindWithNoTextKeepsTheDraft() throws {
        defer { DraftStore.shared.forget(tabID: tabID) }
        DraftStore.shared.setDraft("half a message", forTab: tabID)
        try rewind(makeSession(), response: #""subtype":"success","response":{"rewound":true,"prefillText":""}"#)
        #expect(DraftStore.shared.draft(forTab: tabID) == "half a message")
    }

    @Test(arguments: [
        ("turn_running", "Wait for the current turn to finish."),
        ("prompt_pending", "Wait for the queued message to be sent."),
        ("commands_queued", "Wait for the queued message to be sent."),
        ("target_not_found", "That message is no longer part of this conversation."),
        ("stale_target", "The conversation moved on. Try again."),
        ("target_splits_tool_call", "That message can't be split from its tool call."),
        ("something_new", "The conversation could not be rewound."),
    ])
    func aRefusalSaysWhyAndCutsNothing(reason: String, message: String) throws {
        defer { DraftStore.shared.forget(tabID: tabID) }
        DraftStore.shared.setDraft("half a message", forTab: tabID)
        let session = makeSession()
        try rewind(session, response: #""subtype":"success","response":{"rewound":false,"reason":"\#(reason)"}"#)
        #expect(session.rewindFailure == message)
        #expect(session.rewoundBeforeMessageID == nil)
        #expect(DraftStore.shared.draft(forTab: tabID) == "half a message")
    }

    @Test func anErrorReplyShowsItsMessage() throws {
        let session = makeSession()
        try rewind(session, response: #""subtype":"error","error":"no such control request""#)
        #expect(session.rewindFailure == "no such control request")
        #expect(session.rewoundBeforeMessageID == nil)
    }

    @Test func rewindingWithNoProcessSaysSo() {
        let session = makeSession()
        session.rewindConversation(to: "target", lastSeenMessageID: "newest")
        #expect(session.rewindFailure == "claude is not running.")
    }
}
