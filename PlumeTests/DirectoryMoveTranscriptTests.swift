import Foundation
import Testing
@testable import Plume

/// "Moved to" rows. A worktree call that succeeded draws as one, read from its
/// `toolUseResult`. A `/cd` leaves only `relocated` rows, which the CLI
/// repeats every turn and also writes for worktree calls, so only one naming
/// a folder the session isn't already in becomes a row. Relocated rows have no
/// uuid and leave the branch tree alone.
struct DirectoryMoveTranscriptTests {
    private func parse(_ lines: [String]) -> Transcript {
        TranscriptParser.parse(Data(lines.joined(separator: "\n").utf8))
    }

    private func user(_ uuid: String, parent: String?, cwd: String = "/start", text: String = "hi") -> String {
        let parentField = parent.map { #""\#($0)""# } ?? "null"
        return #"{"type":"user","uuid":"\#(uuid)","parentUuid":\#(parentField),"cwd":"\#(cwd)","message":{"role":"user","content":"\#(text)"}}"#
    }

    private func toolUse(_ uuid: String, parent: String, id: String, name: String, input: String, cwd: String = "/start") -> String {
        #"{"type":"assistant","uuid":"\#(uuid)","parentUuid":"\#(parent)","cwd":"\#(cwd)","message":{"id":"msg-\#(uuid)","role":"assistant","content":[{"type":"tool_use","id":"\#(id)","name":"\#(name)","input":\#(input)}]}}"#
    }

    private func toolResult(_ uuid: String, parent: String, id: String, result: String, isError: Bool = false, cwd: String) -> String {
        #"{"type":"user","uuid":"\#(uuid)","parentUuid":"\#(parent)","cwd":"\#(cwd)","toolUseResult":\#(result),"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"\#(id)","content":"ok","is_error":\#(isError)}]}}"#
    }

    private func relocated(_ cwd: String) -> String {
        #"{"type":"relocated","relocatedCwd":"\#(cwd)","sessionId":"s1"}"#
    }

    private func moves(in transcript: Transcript) -> [ChatNotice] {
        transcript.messages.flatMap(\.blocks).compactMap { block in
            switch block {
            case .notice(let notice) where notice.kind == .moved: notice
            case .toolCall(let call): call.directoryMove?.notice
            default: nil
            }
        }
    }

    private func toolCall(_ id: String, in transcript: Transcript) -> ToolCall? {
        for case .toolCall(let call) in transcript.messages.flatMap(\.blocks) where call.id == id { return call }
        return nil
    }

    @Test func aRelocationToTheSameFolderBehindASymlinkIsNotAMove() throws {
        let transcript = parse([
            user("u1", parent: nil, cwd: "/tmp"),
            relocated("/private/tmp"),
        ])

        #expect(moves(in: transcript).isEmpty)
    }

    @Test func enterWorktreeMovesToTheResultsPath() throws {
        let transcript = parse([
            user("u1", parent: nil),
            toolUse("a1", parent: "u1", id: "t1", name: "EnterWorktree", input: #"{"name":"feature"}"#),
            relocated("/start/.worktrees/feature"),
            toolResult("r1", parent: "a1", id: "t1", result: #"{"worktreePath":"/start/.worktrees/feature","worktreeBranch":"feature"}"#, cwd: "/start/.worktrees/feature"),
            relocated("/start/.worktrees/feature"),
        ])

        let call = try #require(toolCall("t1", in: transcript))
        #expect(call.directoryMove == DirectoryMove(path: "/start/.worktrees/feature", isWorktreeMove: true))
        #expect(moves(in: transcript).map(\.title) == ["Moved to feature"])
        #expect(moves(in: transcript).map(\.subtitle) == ["/start/.worktrees/feature"])
    }

    /// The CLI writes `relocated` while the call runs, before the call's own
    /// row reaches the file.
    @Test func aWorktreeCallClaimsTheRelocationWrittenBeforeIt() throws {
        let transcript = parse([
            user("u1", parent: nil),
            relocated("/start/.worktrees/feature"),
            toolUse("a1", parent: "u1", id: "t1", name: "EnterWorktree", input: #"{"name":"feature"}"#),
            toolResult("r1", parent: "a1", id: "t1", result: #"{"worktreePath":"/start/.worktrees/feature"}"#, cwd: "/start/.worktrees/feature"),
            relocated("/start/.worktrees/feature"),
            relocated("/start"),
            toolUse("a2", parent: "r1", id: "t2", name: "ExitWorktree", input: #"{"action":"remove"}"#, cwd: "/start/.worktrees/feature"),
            toolResult("r2", parent: "a2", id: "t2", result: #"{"restoredCwd":"/start","worktreePath":"/start/.worktrees/feature","action":"remove"}"#, cwd: "/start"),
            relocated("/start"),
        ])

        let notices = moves(in: transcript)
        #expect(notices.map(\.title) == ["Moved to feature", "Moved to start · removed worktree"])
        #expect(notices.map(\.symbol) == ["tree", "tree"])
        #expect(try #require(toolCall("t1", in: transcript)).directoryMove == nil)
    }

    @Test func aRemovedWorktreeBehindASymlinkStillClaimsItsRelocation() {
        let missing = "zzq-plume-missing-\(UUID().uuidString)"
        let transcript = parse([
            user("u1", parent: nil, cwd: "/tmp"),
            relocated("/private/tmp/\(missing)"),
            toolUse("a1", parent: "u1", id: "t1", name: "EnterWorktree", input: #"{"name":"feature"}"#, cwd: "/tmp"),
            toolResult("r1", parent: "a1", id: "t1", result: #"{"worktreePath":"/tmp/\#(missing)"}"#, cwd: "/tmp/\(missing)"),
            user("u2", parent: "r1", cwd: "/tmp/\(missing)"),
            relocated("/private/tmp/\(missing)"),
        ])

        #expect(moves(in: transcript).map(\.symbol) == ["tree"])
    }

    @Test func aCdIsNotClaimedByALaterWorktreeCallElsewhere() {
        let transcript = parse([
            user("u1", parent: nil),
            relocated("/elsewhere"),
            toolUse("a1", parent: "u1", id: "t1", name: "EnterWorktree", input: #"{"name":"feature"}"#, cwd: "/elsewhere"),
            toolResult("r1", parent: "a1", id: "t1", result: #"{"worktreePath":"/wt"}"#, cwd: "/wt"),
        ])

        #expect(moves(in: transcript).map(\.symbol) == [nil, "tree"])
    }

    @Test func exitWorktreeMovesBackAndNotesARemoval() throws {
        let transcript = parse([
            user("u1", parent: nil),
            toolUse("a1", parent: "u1", id: "t1", name: "ExitWorktree", input: #"{"action":"remove"}"#, cwd: "/start/.worktrees/feature"),
            toolResult("r1", parent: "a1", id: "t1", result: #"{"restoredCwd":"/start","worktreePath":"/start/.worktrees/feature","action":"remove"}"#, cwd: "/start"),
            relocated("/start"),
        ])

        let notice = try #require(moves(in: transcript).first)
        #expect(moves(in: transcript).count == 1)
        #expect(notice.title == "Moved to start · removed worktree")
        #expect(notice.symbol == "tree")
        #expect(notice.detail == "Removed the worktree at /start/.worktrees/feature.")
    }

    @Test func exitWorktreeThatKeepsTheWorktreeSaysNothingMore() throws {
        let transcript = parse([
            user("u1", parent: nil),
            toolUse("a1", parent: "u1", id: "t1", name: "ExitWorktree", input: #"{"action":"keep"}"#),
            toolResult("r1", parent: "a1", id: "t1", result: #"{"restoredCwd":"/start","worktreePath":"/wt"}"#, cwd: "/start"),
        ])

        #expect(moves(in: transcript).map(\.detail) == [nil])
    }

    @Test func aCallWithoutAResultOrThatFailedStaysAToolRow() throws {
        let pending = parse([
            user("u1", parent: nil),
            toolUse("a1", parent: "u1", id: "t1", name: "EnterWorktree", input: #"{"name":"feature"}"#),
        ])
        #expect(try #require(toolCall("t1", in: pending)).directoryMove == nil)

        let failed = parse([
            user("u1", parent: nil),
            toolUse("a1", parent: "u1", id: "t1", name: "EnterWorktree", input: #"{"name":"feature"}"#),
            toolResult("r1", parent: "a1", id: "t1", result: #""Error: not a git repository""#, isError: true, cwd: "/start"),
        ])
        #expect(try #require(toolCall("t1", in: failed)).directoryMove == nil)
        #expect(moves(in: failed).isEmpty)
    }

    @Test func aCdDrawsOnceDespiteRepeatedRelocations() {
        let transcript = parse([
            user("u1", parent: nil),
            relocated("/elsewhere"),
            user("u2", parent: "u1", cwd: "/elsewhere"),
            relocated("/elsewhere"),
            user("u3", parent: "u2", cwd: "/elsewhere/sub"),
            relocated("/elsewhere"),
        ])

        #expect(moves(in: transcript).map(\.title) == ["Moved to elsewhere"])
    }

    @Test func aCdBackToWhereItStartedIsAMove() {
        let transcript = parse([
            user("u1", parent: nil),
            relocated("/elsewhere"),
            user("u2", parent: "u1", cwd: "/elsewhere"),
            relocated("/start"),
        ])

        #expect(moves(in: transcript).map(\.title) == ["Moved to elsewhere", "Moved to start"])
    }

    @Test func aCdBeforeTheFirstTurnIsAMove() {
        let transcript = parse([
            relocated("/elsewhere"),
            user("u1", parent: nil, cwd: "/elsewhere"),
            relocated("/elsewhere"),
        ])

        #expect(moves(in: transcript).map(\.title) == ["Moved to elsewhere"])
    }

    @Test func aCdAfterAWorktreeIsMeasuredFromTheWorktree() {
        let transcript = parse([
            user("u1", parent: nil),
            toolUse("a1", parent: "u1", id: "t1", name: "EnterWorktree", input: #"{"name":"feature"}"#),
            toolResult("r1", parent: "a1", id: "t1", result: #"{"worktreePath":"/wt"}"#, cwd: "/wt"),
            relocated("/wt"),
            relocated("/other"),
        ])

        #expect(moves(in: transcript).map(\.title) == ["Moved to wt", "Moved to other"])
    }

    @Test func theCliNoteAboutAnAnnouncedCdIsHidden() {
        let note = "<system-reminder>\\nThe session's working directory has changed to /elsewhere (by the user). The environment block is stale.\\n</system-reminder>"
        let transcript = parse([
            user("u1", parent: nil),
            relocated("/elsewhere"),
            #"{"type":"user","uuid":"n1","parentUuid":"u1","isMeta":true,"cwd":"/elsewhere","message":{"role":"user","content":"\#(note)"}}"#,
            user("u2", parent: "n1", cwd: "/elsewhere", text: "next"),
        ])

        #expect(moves(in: transcript).map(\.title) == ["Moved to elsewhere"])
        let blocks = transcript.messages.flatMap(\.blocks)
        #expect(!blocks.contains { if case .injected = $0 { true } else { false } })
    }

    @Test func aNoteForAFolderNoRowAnnouncedStays() {
        let note = "<system-reminder>\\nThe session's working directory has changed to /elsewhere (by the user). Stale.\\n</system-reminder>"
        let transcript = parse([
            user("u1", parent: nil),
            #"{"type":"user","uuid":"n1","parentUuid":"u1","isMeta":true,"cwd":"/elsewhere","message":{"role":"user","content":"\#(note)"}}"#,
        ])

        let blocks = transcript.messages.flatMap(\.blocks)
        #expect(blocks.contains { if case .injected = $0 { true } else { false } })
    }

    @Test func worktreeMovesUseTheTreeSymbol() throws {
        let transcript = parse([
            user("u1", parent: nil),
            toolUse("a1", parent: "u1", id: "t1", name: "EnterWorktree", input: #"{"name":"feature"}"#),
            toolResult("r1", parent: "a1", id: "t1", result: #"{"worktreePath":"/wt"}"#, cwd: "/wt"),
        ])

        #expect(try #require(toolCall("t1", in: transcript)).directoryMove?.notice.symbol == "tree")
        #expect(DirectoryMove(path: "/x").notice.symbol == nil)
    }

    @Test func aCdMovesTheTranscriptsFolderBeforeTheNextTurn() {
        let transcript = parse([
            user("u1", parent: nil),
            relocated("/elsewhere"),
        ])

        #expect(transcript.cwd == "/elsewhere")
    }

    @Test func aMoveRowsIdIsStableAcrossReparses() {
        let lines = [user("u1", parent: nil), relocated("/elsewhere")]

        #expect(parse(lines).messages.map(\.id) == parse(lines).messages.map(\.id))
    }

    @Test func relocationsLeaveTheBranchTreeAlone() {
        let transcript = parse([
            user("u1", parent: nil),
            relocated("/elsewhere"),
            user("u2", parent: "u1", cwd: "/elsewhere", text: "next"),
        ])

        #expect(transcript.forkPoints.isEmpty)
        #expect(transcript.messages.last?.id == "u2")
    }
}
