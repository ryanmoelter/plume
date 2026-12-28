import CoreGraphics
import Foundation
import Testing

@testable import Plume

/// Every wire command reaches its backend method, results come back as
/// `ok`, and thrown errors become an `error` string on the same request id.
@MainActor
struct ControlDispatcherTests {
    @Test func eachCommandRoutesToItsMethod() async {
        let backend = FakeControlBackend()
        let lines = [
            #"{"id":"1","command":"list"}"#,
            #"{"id":"2","command":"describe","target":{"id":"x"}}"#,
            #"{"id":"3","command":"invoke","target":{"id":"x"}}"#,
            #"{"id":"4","command":"setValue","target":{"kind":"composer"},"value":"v"}"#,
            #"{"id":"5","command":"readText","target":{"kind":"composer"}}"#,
            #"{"id":"6","command":"clickSpan","matching":"m"}"#,
            #"{"id":"7","command":"click","x":1,"y":2}"#,
            #"{"id":"8","command":"screenshot"}"#,
            #"{"id":"9","command":"hierarchy"}"#,
            #"{"id":"10","command":"hover","x":1,"y":2}"#,
            #"{"id":"11","command":"clear"}"#,
            #"{"id":"12","command":"selection"}"#,
            #"{"id":"13","command":"selectText","matching":"m"}"#,
            #"{"id":"14","command":"recordStart","fps":10}"#,
            #"{"id":"15","command":"recordStop"}"#,
            #"{"id":"16","command":"tasks"}"#,
            #"{"id":"17","command":"selectTask","task":"Task 1","from":"Task 2","repeat":3}"#,
            #"{"id":"18","command":"appendTurn","repeat":4,"reply":false}"#,
            #"{"id":"19","command":"resize","width":600,"height":400,"live":true,"steps":4}"#,
            #"{"id":"20","command":"scrollTo","edge":"bottom"}"#,
            #"{"id":"21","command":"injectUsage","fable":0.5}"#,
            #"{"id":"22","command":"sidebar.width","width":300}"#,
            #"{"id":"23","command":"menu.open","target":{"id":"x"}}"#,
            #"{"id":"24","command":"menu.items"}"#,
            #"{"id":"25","command":"menu.pick","item":"Copy"}"#,
            #"{"id":"26","command":"menu.close"}"#,
            #"{"id":"27","command":"menu.screenshot"}"#,
            #"{"id":"28","command":"scroll","x":1,"y":2,"dy":-40,"kind":"wheel"}"#,
        ]
        for line in lines {
            let response = await ControlDispatcher.handle(line: line, backend: backend)
            #expect(response.ok, "\(line) → \(response.error ?? "")")
        }
        #expect(backend.calls == ["list", "describe", "invoke", "setValue", "readText", "clickSpan", "click", "screenshot", "hierarchy", "hover", "clear", "selection", "selectText", "recordStart", "recordStop", "tasks", "selectTask", "appendTurn", "resize", "scrollTo", "injectUsage", "sidebar.width", "menu.open", "menu.items", "menu.pick", "menu.close", "menu.screenshot", "scroll"])
        #expect(backend.lastValue == "v")
        #expect(backend.lastSelectTask == SelectTaskParams(task: "Task 1", from: "Task 2", repeatCount: 3))
        #expect(backend.lastAppendTurn == AppendTurnParams(repeatCount: 4, reply: false))
        #expect(backend.lastScroll == ScrollParams(x: 1, y: 2, dy: -40, kind: "wheel"))
    }

    @Test func selectTaskDecodesAClickedSwitch() async {
        let backend = FakeControlBackend()
        _ = await ControlDispatcher.handle(
            line: #"{"id":"1","command":"selectTask","task":"Task 1","via":"click","holdMs":-5}"#, backend: backend
        )
        #expect(backend.lastSelectTask == SelectTaskParams(task: "Task 1", via: .click, holdMs: 0))
    }

    @Test func backendErrorsBecomeErrorResponsesOnTheSameID() async {
        let backend = FakeControlBackend()
        backend.failure = ControlError.notFound("x")
        let response = await ControlDispatcher.handle(line: #"{"id":"42","command":"list"}"#, backend: backend)
        #expect(response.id == "42")
        #expect(response.ok == false)
        #expect(response.error == "not found: x")
    }

    @Test func malformedLinesStillAnswer() async {
        let backend = FakeControlBackend()
        let garbage = await ControlDispatcher.handle(line: "not json", backend: backend)
        #expect(garbage.ok == false)
        #expect(garbage.id == nil)

        let unknown = await ControlDispatcher.handle(line: #"{"id":"9","command":"dance"}"#, backend: backend)
        #expect(unknown.ok == false)
        #expect(unknown.id == "9")

        let empty = await ControlDispatcher.handle(line: "   ", backend: backend)
        #expect(empty.ok == false)
        #expect(backend.calls.isEmpty)
    }
}

@MainActor
final class FakeControlBackend: ControlBackend {
    var calls: [String] = []
    var lastValue: String?
    var failure: Error?
    var listResult: [ControlDescription] = []
    var lastSelectTask: SelectTaskParams?
    var lastAppendTurn: AppendTurnParams?
    var lastResize: ResizeParams?
    var lastScroll: ScrollParams?

    private func record(_ name: String) throws {
        calls.append(name)
        if let failure { throw failure }
    }

    func list(_ params: ListParams) throws -> [ControlDescription] {
        try record("list")
        return listResult
    }

    func describe(_ target: ControlTarget) throws -> ControlDescription {
        try record("describe")
        return ControlDescription(id: "x", index: 0, isEnabled: true, frame: Rect(.zero), hasInvoke: false, hasSetValue: false)
    }

    func invoke(_ target: ControlTarget) async throws -> InvokeResult {
        try record("invoke")
        return InvokeResult(via: "closure")
    }

    func setValue(_ target: ControlTarget, value: String) throws {
        try record("setValue")
        lastValue = value
    }

    func readText(_ target: ControlTarget) throws -> TextResult {
        try record("readText")
        return TextResult(text: "", rows: nil)
    }

    func composerHistory(redo: Bool) throws -> TextResult {
        try record(redo ? "composerRedo" : "composerUndo")
        return TextResult(text: "", rows: nil)
    }

    func clickSpan(_ params: ClickSpanParams) async throws -> ClickResult {
        try record("clickSpan")
        return ClickResult(rect: Rect(.zero), windowNumber: 0)
    }

    func click(_ params: ClickParams) async throws -> ClickResult {
        try record("click")
        return ClickResult(rect: Rect(.zero), windowNumber: 0)
    }

    func pointerDrag(_ params: PointerDragParams) async throws -> ClickResult {
        try record("pointerDrag")
        return ClickResult(rect: Rect(.zero), windowNumber: 0)
    }

    func scroll(_ params: ScrollParams) async throws -> ClickResult {
        try record("scroll")
        lastScroll = params
        return ClickResult(rect: Rect(.zero), windowNumber: 0)
    }

    func drag(_ params: DragParams) async throws -> DragResult {
        try record("drag")
        return DragResult(dropped: true)
    }

    func dragStep(_ params: DragStepParams) async throws -> DragStepResult {
        try record("dragStep")
        return DragStepResult(operation: [], feedback: [])
    }

    func screenshot(_ params: ScreenshotParams) throws -> ScreenshotResult {
        try record("screenshot")
        return ScreenshotResult(path: "/dev/null", width: 0, height: 0, scale: 1)
    }

    func recordStart(_ params: RecordStartParams) throws -> RecordStartResult {
        try record("recordStart")
        return RecordStartResult(path: "/dev/null", width: 0, height: 0, scale: 1, fps: params.fps, maxSeconds: params.maxSeconds)
    }

    func recordStop() async throws -> RecordStopResult {
        try record("recordStop")
        return RecordStopResult(path: "/dev/null", width: 0, height: 0, frames: 0, dropped: 0, duration: 0, stoppedBy: .request)
    }

    func hierarchy(_ params: HierarchyParams) throws -> HierarchyResult {
        try record("hierarchy")
        return HierarchyResult(text: "", root: nil)
    }

    func hover(_ params: HoverParams) async throws -> HoverResult {
        try record("hover")
        return HoverResult(rect: Rect(.zero), windowNumber: 0, regions: 0)
    }

    func clear(_ params: ClearParams) async throws {
        try record("clear")
    }

    func key(_ params: KeyParams) async throws -> KeyResult {
        try record("key")
        return KeyResult(chord: params.key, keyCode: 0, windowNumber: 0, handledBy: nil, handledByEnabled: nil)
    }

    func menu() throws -> MenuResult {
        try record("menu")
        return MenuResult(items: [])
    }

    func windowSize(_ params: WindowSizeParams) throws -> WindowSizeResult {
        try record("windowSize")
        return WindowSizeResult(windowNumber: 0, width: params.width ?? 0, height: params.height ?? 0)
    }

    func selection() throws -> SelectionResult {
        try record("selection")
        return SelectionResult(markdown: "", plainText: "", anchor: nil, focus: nil)
    }

    func selectText(_ params: SelectTextParams) throws -> SelectionResult {
        try record("selectText")
        return SelectionResult(markdown: "", plainText: "", anchor: nil, focus: nil)
    }

    func tasks() throws -> TaskListResult {
        try record("tasks")
        return TaskListResult(tasks: [])
    }

    func selectTask(_ params: SelectTaskParams) async throws -> SwitchLatencyReport {
        try record("selectTask")
        lastSelectTask = params
        return SwitchLatencyReport(samples: [])
    }

    func appendTurn(_ params: AppendTurnParams) async throws -> SwitchLatencyReport {
        try record("appendTurn")
        lastAppendTurn = params
        return SwitchLatencyReport(samples: [])
    }

    func resize(_ params: ResizeParams) async throws -> ResizeResult {
        try record("resize")
        lastResize = params
        return ResizeResult(windowNumber: 0, width: params.width, height: params.height, sizes: [], live: params.live)
    }

    func scrollChat(_ params: ScrollChatParams) async throws -> ScrollHitchReport {
        try record("scrollChat")
        return ScrollHitchReport(
            clock: "timer", startOffset: 0, endOffset: 0, distance: 0, timedOut: false, samples: [], worst: 0
        )
    }

    func injectUsage(_ params: InjectUsageParams) async throws -> InjectUsageResult {
        try record("injectUsage")
        return InjectUsageResult(isUsingOverage: false, hasWindows: false, readsUsage: false, alwaysShow: false, shows: [])
    }

    func scrollTo(_ params: ScrollToParams) throws -> ScrollToResult {
        try record("scrollTo")
        return ScrollToResult(offset: 0, maxOffset: 0, visibleHeight: 0, documentHeight: 0, frame: Rect(.zero))
    }

    func sidebarWidth(_ params: SidebarWidthParams) throws -> SidebarWidthResult {
        try record("sidebar.width")
        return SidebarWidthResult(width: params.width ?? 0, isCollapsed: false, requested: params.width, minimum: 0, maximum: 0)
    }

    func openMenu(_ params: MenuOpenParams) async throws -> PopupMenuResult {
        try record("menu.open")
        return PopupMenuResult(items: [], picked: nil)
    }

    func menuItems() throws -> PopupMenuResult {
        try record("menu.items")
        return PopupMenuResult(items: [], picked: nil)
    }

    func pickMenuItem(_ params: MenuPickParams) async throws -> PopupMenuResult {
        try record("menu.pick")
        return PopupMenuResult(items: [], picked: params.item)
    }

    func closeMenus() async {
        try? record("menu.close")
    }

    func menuScreenshot(_ params: MenuScreenshotParams) throws -> ScreenshotResult {
        try record("menu.screenshot")
        return ScreenshotResult(path: "/dev/null", width: 0, height: 0, scale: 1)
    }
}

/// What `appendTurn` refuses to write to, below the dispatcher, where no live
/// window or process is needed.
struct AppendTurnRefusalTests {
    private func transcript(_ contents: String) throws -> String {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("append-turn-\(UUID().uuidString).jsonl").path
        try Data(contents.utf8).write(to: URL(fileURLWithPath: path))
        return path
    }

    private func contents(_ path: String) throws -> String {
        try String(contentsOfFile: path, encoding: .utf8)
    }

    @Test func appendsWholeRowsAfterAFinishedLine() throws {
        let path = try transcript("{\"type\":\"user\"}\n")
        defer { try? FileManager.default.removeItem(atPath: path) }
        try SyntheticTurn(parentUUID: nil, index: 0, withReply: true).append(toFileAt: path)
        let lines = try contents(path).split(separator: "\n", omittingEmptySubsequences: false)
        #expect(lines.count == 4)
        #expect(lines.last == "")
    }

    @Test func refusesAFileEndingMidLine() throws {
        let original = "{\"type\":\"user\"}\n{\"type\":\"assis"
        let path = try transcript(original)
        defer { try? FileManager.default.removeItem(atPath: path) }
        #expect(throws: ControlError.self) {
            try SyntheticTurn(parentUUID: nil, index: 0, withReply: false).append(toFileAt: path)
        }
        #expect(try contents(path) == original)
    }

    @Test func refusesAnUnwritableFile() throws {
        let path = try transcript("{\"type\":\"user\"}\n")
        defer { try? FileManager.default.removeItem(atPath: path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: path)
        #expect(throws: ControlError.self) {
            try SyntheticTurn(parentUUID: nil, index: 0, withReply: false).append(toFileAt: path)
        }
    }

    @Test func refusesALiveTranscriptThatIsNoFixture() {
        let seeds = AppendTurnTarget.seedPaths(in: ["PLUME_SEED_TRANSCRIPT_PATH": "/tmp/a.jsonl,,/tmp/b.jsonl"])
        #expect(seeds == ["/tmp/a.jsonl", "/tmp/b.jsonl"])
        #expect(AppendTurnTarget.refusal(path: "/tmp/b.jsonl", seedPaths: seeds, hasLiveProcess: true) == nil)
        #expect(AppendTurnTarget.seedPaths(in: ["PLUME_SEED_CHILD_TRANSCRIPT_PATH": "/tmp/c.jsonl"]) == ["/tmp/c.jsonl"])
        #expect(AppendTurnTarget.refusal(path: "/tmp/c.jsonl", seedPaths: seeds, hasLiveProcess: false) == nil)
        #expect(AppendTurnTarget.refusal(path: "/tmp/c.jsonl", seedPaths: seeds, hasLiveProcess: true) != nil)
        #expect(AppendTurnTarget.refusal(path: "/tmp/c.jsonl", seedPaths: [], hasLiveProcess: true) != nil)
    }

    @Test func refusesAnyPathInsideTheProjectsDirectory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("append-turn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let projects = root.appendingPathComponent("projects")
        let session = projects.appendingPathComponent("-Users-me-dev/session.jsonl").path
        try FileManager.default.createDirectory(at: projects.appendingPathComponent("-Users-me-dev"), withIntermediateDirectories: true)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: projects)
        let viaLink = link.appendingPathComponent("-Users-me-dev/session.jsonl").path
        let viaDotDot = root.appendingPathComponent("scratch/../projects/-Users-me-dev/session.jsonl").path
        let sibling = root.appendingPathComponent("projects-copy/session.jsonl").path

        for path in [session, viaLink, viaDotDot] {
            #expect(AppendTurnTarget.refusal(
                path: path, seedPaths: [path], hasLiveProcess: false, projectsDirectory: projects
            ) != nil)
        }
        #expect(AppendTurnTarget.refusal(
            path: sibling, seedPaths: [], hasLiveProcess: false, projectsDirectory: projects
        ) == nil)
    }
}
