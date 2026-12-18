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
        #expect(state.tasksDirectory == tasks)
    }

    @Test func aTaskNotificationNamesTheFolder() {
        var state = BackgroundTaskScanner.State()
        let notification = #"{"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<task-id>a1</task-id>\n<output-file>"#
            + tasks + #"/a1.output</output-file>\n<status>completed</status>\n</task-notification>"}"#
        for entry in TranscriptParser.decodedEntries(in: transcript([notification])) { state.consume(entry) }

        #expect(state.tasksDirectory == tasks)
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

    @Test func aMonitorsOutputIsFoundInTheTasksFolder() {
        let tracker = BackgroundTaskTracker()
        let tabID = UUID()
        tracker.replace(tabID: tabID, entries: [], tasksDirectory: tasks)
        tracker.replaceLive(tabID: tabID, entries: [
            .init(id: "bm1", kind: .monitor, startedAt: start, expiresAt: nil),
            .init(id: "w1", kind: .workflow, startedAt: start, expiresAt: nil),
        ])

        let byID = Dictionary(uniqueKeysWithValues: tracker.inFlight(tabID: tabID).map { ($0.id, $0.outputPath) })
        #expect(byID["bm1"] == "\(tasks)/bm1.output")
        #expect(byID["w1"] == .some(nil))
    }

    @Test func withoutAFolderATaskHasNoOutputPath() {
        let tracker = BackgroundTaskTracker()
        let tabID = UUID()
        tracker.replaceLive(tabID: tabID, entries: [.init(id: "bm1", kind: .monitor, startedAt: start, expiresAt: nil)])

        #expect(tracker.inFlight(tabID: tabID).first?.outputPath == nil)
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
