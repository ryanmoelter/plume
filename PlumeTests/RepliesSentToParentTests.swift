import Foundation
import Testing
@testable import Plume

/// A child's replies sent to its parent persist as one message id per line,
/// and resolve to the rendered message that holds each reply.
struct RepliesSentToParentTests {
    @Test func idsRoundTripThroughTheStoredText() {
        var replies = RepliesSentToParent(raw: "")
        replies.insert("msg_1")
        replies.insert("turn_1#item_2")
        replies.insert("msg_1")

        #expect(replies.raw == "msg_1\nturn_1#item_2")
        #expect(RepliesSentToParent(raw: replies.raw) == replies)
    }

    @Test func removingAnIdUntagsOnlyThatReply() {
        var replies = RepliesSentToParent(raw: "msg_1\nmsg_2")
        replies.remove("msg_1")

        #expect(replies.ids == ["msg_2"])
    }

    @Test func onlyTheNewestRepliesAreKept() {
        var replies = RepliesSentToParent(raw: "")
        for index in 0...RepliesSentToParent.limit { replies.insert("msg_\(index)") }

        #expect(replies.ids.count == RepliesSentToParent.limit)
        #expect(!replies.contains("msg_0"))
        #expect(replies.contains("msg_\(RepliesSentToParent.limit)"))
    }

    @Test func aReplyFoldedIntoAnEarlierMessageResolvesToThatMessage() {
        let lines = [
            #"{"type":"user","uuid":"u1","isSidechain":false,"message":{"role":"user","content":"go"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"msg_1","role":"assistant","content":[{"type":"text","text":"First"}]}}"#,
            #"{"type":"assistant","uuid":"a2","parentUuid":"a1","isSidechain":false,"message":{"id":"msg_2","role":"assistant","content":[{"type":"text","text":"Second"}]}}"#,
        ]
        let transcript = TranscriptParser.parse(Data(lines.joined(separator: "\n").utf8))

        #expect(transcript.messages.map(\.id) == ["u1", "msg_1"])
        #expect(transcript.messageIDByReplyID == ["msg_2": "msg_1"])
        let replies = RepliesSentToParent(raw: "msg_2")
        #expect(replies.messageIDs(aliases: transcript.messageIDByReplyID) == ["msg_1"])
    }

    @Test func aReplyAfterAToolCallKeepsItsOwnId() {
        let lines = [
            #"{"type":"user","uuid":"u1","isSidechain":false,"message":{"role":"user","content":"go"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"msg_1","role":"assistant","content":[{"type":"tool_use","id":"tool-1","name":"Bash","input":{"command":"ls"}}]}}"#,
            #"{"type":"user","uuid":"u2","parentUuid":"a1","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tool-1","content":"ok"}]}}"#,
            #"{"type":"assistant","uuid":"a2","parentUuid":"u2","isSidechain":false,"message":{"id":"msg_2","role":"assistant","content":[{"type":"thinking","thinking":"done?","signature":"s"}]}}"#,
            #"{"type":"assistant","uuid":"a3","parentUuid":"a2","isSidechain":false,"message":{"id":"msg_2","role":"assistant","content":[{"type":"text","text":"All green"}]}}"#,
        ]
        let transcript = TranscriptParser.parse(Data(lines.joined(separator: "\n").utf8))

        #expect(transcript.messages.last?.id == "msg_2")
        #expect(transcript.messageIDByReplyID.isEmpty)
    }

    @Test func aReplySplitFromItsThinkingResolvesToTheMessageHoldingItsText() {
        let lines = [
            #"{"type":"user","uuid":"u1","isSidechain":false,"message":{"role":"user","content":"go"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"msg_2","role":"assistant","content":[{"type":"thinking","thinking":"done?","signature":"s"}]}}"#,
            #"{"type":"system","subtype":"informational","uuid":"s1","parentUuid":"a1","isSidechain":false,"content":"Hook ran"}"#,
            #"{"type":"assistant","uuid":"a2","parentUuid":"s1","isSidechain":false,"message":{"id":"msg_2","role":"assistant","content":[{"type":"text","text":"All green"}]}}"#,
        ]
        let transcript = TranscriptParser.parse(Data(lines.joined(separator: "\n").utf8))

        #expect(transcript.messages.map(\.id) == ["u1", "msg_2", "s1", "a2"])
        let replies = RepliesSentToParent(raw: "msg_2")
        #expect(replies.messageIDs(aliases: transcript.messageIDByReplyID) == ["a2"])
    }

    @Test func aReplyWhoseTextReappearsResolvesToTheNewestMessage() {
        let lines = [
            #"{"type":"user","uuid":"u1","isSidechain":false,"message":{"role":"user","content":"go"}}"#,
            #"{"type":"assistant","uuid":"a1","parentUuid":"u1","isSidechain":false,"message":{"id":"msg_1","role":"assistant","content":[{"type":"text","text":"First"}]}}"#,
            #"{"type":"assistant","uuid":"a2","parentUuid":"a1","isSidechain":false,"message":{"id":"msg_2","role":"assistant","content":[{"type":"text","text":"Second"}]}}"#,
            #"{"type":"system","subtype":"informational","uuid":"s1","parentUuid":"a2","isSidechain":false,"content":"Hook ran"}"#,
            #"{"type":"assistant","uuid":"a3","parentUuid":"s1","isSidechain":false,"message":{"id":"msg_2","role":"assistant","content":[{"type":"text","text":"More"}]}}"#,
        ]
        let transcript = TranscriptParser.parse(Data(lines.joined(separator: "\n").utf8))

        #expect(transcript.messages.map(\.id) == ["u1", "msg_1", "s1", "msg_2"])
        let replies = RepliesSentToParent(raw: "msg_2")
        #expect(replies.messageIDs(aliases: transcript.messageIDByReplyID) == ["msg_2"])
    }
}
