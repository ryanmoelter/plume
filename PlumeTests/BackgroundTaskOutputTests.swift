import Foundation
import Testing
@testable import Plume

/// Where a background task's output file is found, how it reaches a live
/// entry, and how its tail is read and cleaned for display.
@MainActor
struct BackgroundTaskOutputTests {
    private let tasks = "/private/tmp/claude-501/-Users-example-Code-widget/8c37f2a5/tasks"

    private func transcript(_ lines: [String]) -> Data {
        Data(lines.joined(separator: "\n").utf8)
    }

    private func toolUse(id: String, name: String, background: Bool = false) -> String {
        let input = background ? #"{"run_in_background":true}"# : "{}"
        return """
        {"type":"assistant","timestamp":"2023-11-14T22:13:20.000Z","message":{"role":"assistant","content":\
        [{"type":"tool_use","id":"\(id)","name":"\(name)","input":\(input)}]}}
        """
    }

    private func toolResult(id: String, text: String) -> String {
        """
        {"type":"user","timestamp":"2023-11-14T22:13:20.000Z","message":{"role":"user","content":\
        [{"type":"tool_result","tool_use_id":"\(id)","content":"\(text)"}]}}
        """
    }

    private func bashAcknowledgement(_ id: String) -> String {
        "Command running in background with ID: \(id). Output is being written to: \(tasks)/\(id).output. "
            + "You will be notified when it completes."
    }

    // MARK: - Parsing

    @Test func aBackgroundCommandNamesItsOutputFile() throws {
        let started = try #require(BackgroundTaskResult.parse(bashAcknowledgement("b000iiw3u")))

        #expect(started.outputPath == "\(tasks)/b000iiw3u.output")
    }

    @Test func aMonitorAcknowledgementNamesNoOutputFile() throws {
        let started = try #require(BackgroundTaskResult.parse(
            "Monitor started (task bao64idt0, expires in 25m unless the source ends first)."
        ))

        #expect(started.outputPath == nil)
    }

    @Test func theScannerCarriesTheOutputPathAndItsFolder() throws {
        var state = BackgroundTaskScanner.State()
        let lines = [toolUse(id: "toolu_1", name: "Bash", background: true), toolResult(id: "toolu_1", text: bashAcknowledgement("bq1"))]
        for entry in TranscriptParser.decodedEntries(in: transcript(lines)) { state.consume(entry) }

        let entry = try #require(state.inFlight.first)
        #expect(entry.outputPath == "\(tasks)/bq1.output")
        #expect(state.tasksDirectories == ["8c37f2a5": tasks])
    }

    @Test func aTaskNotificationNamesTheFolder() {
        var state = BackgroundTaskScanner.State()
        let notification = #"{"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<task-id>a1</task-id>\n<output-file>"#
            + tasks + #"/a1.output</output-file>\n<status>completed</status>\n</task-notification>"}"#
        for entry in TranscriptParser.decodedEntries(in: transcript([notification])) { state.consume(entry) }

        #expect(state.tasksDirectories == ["8c37f2a5": tasks])
    }

    /// A forked transcript opens with its parent's history, so the first
    /// folder it names is the parent session's.
    @Test func aForkedTranscriptUsesItsOwnSessionsFolder() {
        var state = BackgroundTaskScanner.State()
        let lines = [toolUse(id: "toolu_1", name: "Bash", background: true), toolResult(id: "toolu_1", text: bashAcknowledgement("bq1"))]
        for entry in TranscriptParser.decodedEntries(in: transcript(lines)) { state.consume(entry) }
        let fork = "/Users/me/.claude/projects/-Users-example-Code-widget/f0f0f0f0.jsonl"
        let forkDefault = "/private/tmp/claude-\(getuid())/-Users-example-Code-widget/f0f0f0f0/tasks"

        #expect(BackgroundTaskOutput.tasksDirectories(transcriptPath: fork, named: state.tasksDirectories) == [forkDefault])
    }

    /// Whether the CLI's folder follows a move to another project is
    /// unmeasured, so the folder named before the move stays a candidate
    /// beside the default for the new key.
    @Test func aMovedSessionKeepsBothFolders() {
        let moved = "/Users/me/.claude/projects/-Users-example-Code-widget-worktree/8c37f2a5.jsonl"
        let movedDefault = "/private/tmp/claude-\(getuid())/-Users-example-Code-widget-worktree/8c37f2a5/tasks"

        #expect(BackgroundTaskOutput.tasksDirectories(transcriptPath: moved, named: ["8c37f2a5": tasks]) == [tasks, movedDefault])
    }

    /// The default folder counts before it exists, since a subagent's
    /// Monitor can be a session's first task.
    @Test func theDefaultFolderIsACandidateBeforeItExists() {
        let transcript = "/Users/me/.claude/projects/-Users-example-nowhere/\(UUID().uuidString).jsonl"

        #expect(BackgroundTaskOutput.tasksDirectories(transcriptPath: transcript, named: [:]).count == 1)
    }

    @Test func theFirstExistingCandidateWins() throws {
        let url = try writeFile("x")
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(BackgroundTaskOutput.firstExisting(["/nonexistent/\(UUID()).output", url.path]) == url.path)
        #expect(BackgroundTaskOutput.firstExisting(["/nonexistent/\(UUID()).output"]) == nil)
    }

    @Test func theNewestFolderForASessionWins() {
        var state = BackgroundTaskScanner.State()
        let moved = "/private/tmp/claude-501/-Users-example-Code-widget-worktree/8c37f2a5/tasks"
        let lines = [
            toolUse(id: "toolu_1", name: "Bash", background: true), toolResult(id: "toolu_1", text: bashAcknowledgement("bq1")),
            toolUse(id: "toolu_2", name: "Bash", background: true),
            toolResult(id: "toolu_2", text: "Command running in background with ID: bq2. Output is being written to: \(moved)/bq2.output."),
        ]
        for entry in TranscriptParser.decodedEntries(in: transcript(lines)) { state.consume(entry) }

        #expect(state.tasksDirectories == ["8c37f2a5": moved])
    }

    // MARK: - Tracker

    private let start = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func aLiveEntryTakesItsOutputPathFromTheTranscript() {
        let tracker = BackgroundTaskTracker()
        let tabID = UUID()
        tracker.replace(tabID: tabID, entries: [
            .init(id: "b1", kind: .backgroundCommand, startedAt: start, expiresAt: nil, outputPath: "/out/b1.output"),
        ])
        tracker.replaceLive(tabID: tabID, entries: [.init(id: "b1", kind: .backgroundCommand, startedAt: start, expiresAt: nil)])

        #expect(tracker.inFlight(tabID: tabID).first?.outputPath == "/out/b1.output")
    }

    @Test func anExplicitPathComesBeforeTheFolders() {
        let tracker = BackgroundTaskTracker()
        let tabID = UUID()
        tracker.replace(tabID: tabID, entries: [
            .init(id: "b1", kind: .backgroundCommand, startedAt: start, expiresAt: nil, outputPath: "/out/b1.output"),
        ], tasksDirectories: [tasks])

        #expect(tracker.inFlight(tabID: tabID, now: start).first?.outputPaths == ["/out/b1.output", "\(tasks)/b1.output"])
    }

    /// Nobody has measured where an MCP monitor writes, so its row stays
    /// unclickable rather than guessing.
    @Test func anMCPMonitorGetsNoDerivedPath() {
        let tracker = BackgroundTaskTracker()
        let tabID = UUID()
        tracker.replace(tabID: tabID, entries: [], tasksDirectories: [tasks])
        tracker.replaceLive(tabID: tabID, entries: [
            .init(id: "m1", kind: .monitor, startedAt: start, expiresAt: nil, derivesOutputPath: false),
        ])

        #expect(tracker.inFlight(tabID: tabID).first?.outputPaths == [])
    }

    @Test func onlyALocalBashTaskDerivesAPath() {
        func task(_ type: String) -> LiveBackgroundTask {
            LiveBackgroundTask(id: "t", taskType: type, description: nil)
        }
        #expect(task("local_bash").derivesOutputPath)
        #expect(!task("monitor_mcp").derivesOutputPath)
    }

    @Test func aMonitorsOutputIsFoundInTheTasksFolder() {
        let tracker = BackgroundTaskTracker()
        let tabID = UUID()
        tracker.replace(tabID: tabID, entries: [], tasksDirectories: [tasks])
        tracker.replaceLive(tabID: tabID, entries: [
            .init(id: "bm1", kind: .monitor, startedAt: start, expiresAt: nil),
            .init(id: "w1", kind: .workflow, startedAt: start, expiresAt: nil),
        ])

        let byID = Dictionary(uniqueKeysWithValues: tracker.inFlight(tabID: tabID).map { ($0.id, $0.outputPaths) })
        #expect(byID["bm1"] == ["\(tasks)/bm1.output"])
        #expect(byID["w1"] == [])
    }

    @Test func withoutAFolderATaskHasNoOutputPath() {
        let tracker = BackgroundTaskTracker()
        let tabID = UUID()
        tracker.replaceLive(tabID: tabID, entries: [.init(id: "bm1", kind: .monitor, startedAt: start, expiresAt: nil)])

        #expect(tracker.inFlight(tabID: tabID).first?.outputPaths == [])
    }

    // MARK: - Reading

    @Test func escapeSequencesAreStripped() {
        let raw = "\u{1B}[1;32mok\u{1B}[0m done \u{1B}]0;title\u{07}end \u{1B}]8;;https://x\u{1B}\\link\u{1B}(B"

        #expect(BackgroundTaskOutput.strippingANSI(raw) == "ok done end link")
    }

    @Test func aRedrawnLineShowsItsLastState() {
        let raw = "step 1\r\n10%\r50%\r100%\ndone\r\n"

        #expect(BackgroundTaskOutput.displayText(raw) == "step 1\n100%\ndone\n")
    }

    @Test func aLineAwaitingItsRedrawKeepsWhatItShowed() {
        #expect(BackgroundTaskOutput.displayText("Progress: 73%\r") == "Progress: 73%")
        #expect(BackgroundTaskOutput.displayText("a\r\r\nb 10%\r20%\r\r") == "a\n20%")
    }

    // MARK: - Edits

    private func applying(_ edit: BackgroundTaskOutput.Edit, to old: String) -> String {
        let text = NSMutableString(string: old)
        text.replaceCharacters(in: NSRange(location: edit.dropFront + edit.keep, length: text.length - edit.dropFront - edit.keep), with: edit.insert)
        text.deleteCharacters(in: NSRange(location: 0, length: edit.dropFront))
        return text as String
    }

    @Test func anAppendKeepsEverything() throws {
        let edit = try #require(BackgroundTaskOutput.edit(from: "a\nb\n", to: "a\nb\nc\n"))

        #expect(edit == .init(dropFront: 0, keep: 4, insert: "c\n"))
    }

    @Test func aRedrawnLastLineReplacesOnlyThatLine() throws {
        let edit = try #require(BackgroundTaskOutput.edit(from: "a\nProgress 10%", to: "a\nProgress 20%"))

        #expect(edit == .init(dropFront: 0, keep: 11, insert: "20%"))
    }

    /// The window dropped "line-1\n" (7 units) and gained "line-4\n".
    @Test func aMovedWindowDropsWholeLinesFromTheFront() throws {
        let old = "line-1\nline-2\nline-3\n"
        let new = "line-2\nline-3\nline-4\n"
        let edit = try #require(BackgroundTaskOutput.edit(from: old, to: new))

        #expect(edit.dropFront == 7)
        #expect(edit.insert == "line-4\n")
        #expect(applying(edit, to: old) == new)
    }

    /// Every "tick" line before "mark" also starts like the new window, so
    /// the true start is the 41st such line.
    @Test func aMovedWindowOfRepeatedLinesKeepsWhatItShared() throws {
        let old = String(repeating: "tick\n", count: 40) + "mark\ntick\nend\n"
        let new = "tick\nend\nmore\n"
        let edit = try #require(BackgroundTaskOutput.edit(from: old, to: new))

        #expect(edit.dropFront == old.utf16.count - "tick\nend\n".utf16.count)
        #expect(edit.keep == "tick\nend\n".utf16.count)
        #expect(edit.insert == "more\n")
        #expect(applying(edit, to: old) == new)
    }

    @Test func unrelatedTextReplacesEverything() throws {
        let old = "é one\ntwo\n"
        let new = "three\nfour\n"
        let edit = try #require(BackgroundTaskOutput.edit(from: old, to: new))

        #expect(applying(edit, to: old) == new)
        #expect(BackgroundTaskOutput.edit(from: new, to: new) == nil)
    }

    @Test func linesAreCountedWithOrWithoutATrailingNewline() {
        #expect(BackgroundTaskOutput.lineCount("") == 0)
        #expect(BackgroundTaskOutput.lineCount("a\nb\n") == 2)
        #expect(BackgroundTaskOutput.lineCount("a\nb") == 2)
    }

    @Test func aMissingFileReadsAsMissing() {
        #expect(BackgroundTaskOutput.read(path: "/nonexistent/\(UUID()).output") == .missing)
    }

    @Test func aSmallFileReadsWhole() throws {
        let url = try writeFile("one\ntwo\n")
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(BackgroundTaskOutput.read(path: url.path) == .text("one\ntwo\n", truncated: false))
    }

    /// The 16-byte limit lands inside "line-2", so the read starts at "line-3".
    @Test func aLargeFileKeepsOnlyTheTailFromALineBoundary() throws {
        let url = try writeFile("line-1\nline-2\nline-3\nline-4\n")
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(BackgroundTaskOutput.read(path: url.path, limit: 16) == .text("line-3\nline-4\n", truncated: true))
    }

    private func writeFile(_ text: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).output")
        try Data(text.utf8).write(to: url)
        return url
    }
}
