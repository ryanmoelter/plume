import Foundation
import Testing

@testable import Plume

/// A transcript nests as deep as it is long, and a walk that recurses once a
/// row overflows the stack, which takes the test process down with it.
struct TranscriptDeepChainTests {
    private static let abandonedRows = 20_000
    private static let attachments = 10_000
    private static let liveRows = 20_000

    /// One prompt, a chain of attachments, then two branches off the last of
    /// them. Each walk the parser makes runs the length of one chain.
    private static func transcript() -> Data {
        var lines = [#"{"type":"user","uuid":"root","message":{"role":"user","content":"Go"}}"#]
        var parent = "root"
        for index in 0..<attachments {
            lines.append(#"{"type":"attachment","uuid":"att\#(index)","parentUuid":"\#(parent)"}"#)
            parent = "att\(index)"
        }
        for (branch, count) in [("old", abandonedRows), ("new", liveRows)] {
            var tip = parent
            for index in 0..<count {
                let uuid = "\(branch)\(index)"
                lines.append(index.isMultiple(of: 2)
                    ? #"{"type":"user","uuid":"\#(uuid)","parentUuid":"\#(tip)","message":{"role":"user","content":"Hi"}}"#
                    : #"{"type":"assistant","uuid":"\#(uuid)","parentUuid":"\#(tip)","message":{"id":"\#(uuid)","role":"assistant","content":[{"type":"text","text":"Hi"}]}}"#)
                tip = uuid
            }
        }
        return Data(lines.joined(separator: "\n").utf8)
    }

    @Test(.hangGuard) func aForkAmongFiftyThousandRowsResolves() async {
        // Off the main thread, whose stack is sixteen times larger.
        let transcript = await Task.detached { TranscriptParser.parse(Self.transcript()) }.value

        #expect(transcript.forkPoints == ["att\(Self.attachments - 1)"])
        #expect(transcript.messages.count == 1 + Self.liveRows)
        #expect(transcript.messages.last?.id == "new\(Self.liveRows - 1)")
        #expect(transcript.abandonedBranches.keys.sorted() == ["root"])
        #expect(transcript.abandonedBranches["root"]?.count == Self.abandonedRows)
    }
}
