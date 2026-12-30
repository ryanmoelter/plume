import AppKit
import SwiftUI
import os
import Synchronization
import Testing

@testable import Plume

/// The control server's input reaches AppKit views the way a person's does:
/// a click moves a text view's caret even in a window that isn't key, a
/// span scrolled out of view is scrolled in before it is clicked, the arrow
/// keys move the caret with and without Shift, and a live resize brackets
/// its sizes with `viewWillStartLiveResize` and `viewDidEndLiveResize`.
///
/// Needs a GUI session, like `ControlHierarchyTests`.
@MainActor
@Suite(.hangGuard)
struct ControlInputTests {
    @Test func namedKeysAndCapitalsResolve() throws {
        let left = try InProcessControlBackend.shortcut(from: KeyParams(key: "left", modifiers: ["shift", "option"]))
        #expect(left.key == "\u{F702}")
        #expect(left.modifiers == [.shift, .option])
        #expect(SyntheticKey.keyCode(for: left.key) == 123)

        let capital = try InProcessControlBackend.shortcut(from: KeyParams(key: "A"))
        #expect(capital.modifiers == .shift)
        #expect(SyntheticKey.shiftedKeyCode(for: "A") == SyntheticKey.keyCode(for: "a"))

        for name in ["up", "down", "right", "home", "end", "return", "tab", "escape", "forwarddelete"] {
            #expect(SyntheticKey.character(named: name) != nil, "\(name)")
        }
        #expect(throws: ControlError.self) { try InProcessControlBackend.shortcut(from: KeyParams(key: "leftish")) }
    }

    /// SwiftUI's main menu writes its items in `menuNeedsUpdate`, so a press
    /// has to make AppKit call it, as a press on the keyboard does.
    @Test func aChordRunsTheActionTheMenuDelegateWrites() throws {
        let menu = DelegatedMenu()
        #expect(try menu.press(key: "]", modifiers: ["command"]) == ["Next Task, current"])
        #expect(try menu.press(key: "]", modifiers: ["command", "shift"]) == ["Next Tab, current"])
    }

    @Test func readingAMenuItemUpdatesItFirst() throws {
        let menu = DelegatedMenu()
        let item = try #require(InProcessControlBackend.menuItem(matching: MenuShortcut("]"), in: menu.main))
        #expect(item.title == "Next Task, current")
    }

    @Test func anUppercaseKeyEquivalentImpliesShift() {
        let menu = NSMenu()
        menu.addItem(withTitle: "Search With Google", action: nil, keyEquivalent: "L")
        menu.addItem(withTitle: "Open Location", action: nil, keyEquivalent: "l")
        func title(_ modifiers: EventModifiers) -> String? {
            InProcessControlBackend.menuItem(matching: MenuShortcut("l", modifiers: modifiers), in: menu)?.title
        }
        #expect(title(.command) == "Open Location")
        #expect(title([.command, .shift]) == "Search With Google")
    }

    /// A main menu whose items are out of date until its delegate updates them.
    @MainActor private final class DelegatedMenu: NSObject, NSMenuDelegate {
        let main = NSMenu()
        private let submenu = NSMenu(title: "Tab")
        private let window = NSWindow(contentRect: .zero, styleMask: .titled, backing: .buffered, defer: true)
        private var ran: [String] = []

        override init() {
            super.init()
            window.isReleasedWhenClosed = false
            submenu.delegate = self
            main.addItem(withTitle: "Tab", action: nil, keyEquivalent: "").submenu = submenu
            fill(state: "stale")
        }

        func menuNeedsUpdate(_ menu: NSMenu) { fill(state: "current") }

        func press(key: String, modifiers: [String]) throws -> [String] {
            fill(state: "stale")
            ran = []
            let shortcut = try InProcessControlBackend.shortcut(from: KeyParams(key: key, modifiers: modifiers))
            let code = try #require(SyntheticKey.keyCode(for: shortcut.key))
            let event = try #require(SyntheticKey.menuEvent(
                .keyDown, code: code,
                flags: MenuShortcut.appKitFlags(shortcut.modifiers), in: window
            ))
            #expect(main.performKeyEquivalent(with: event))
            return ran
        }

        private func fill(state: String) {
            submenu.removeAllItems()
            for (title, modifiers) in [("Next Tab", [.command, .shift]), ("Next Task", .command)] as [(String, NSEvent.ModifierFlags)] {
                let item = NSMenuItem(title: "\(title), \(state)", action: #selector(run), keyEquivalent: "]")
                item.keyEquivalentModifierMask = modifiers
                item.target = self
                submenu.addItem(item)
            }
        }

        @objc private func run(_ item: NSMenuItem) { ran.append(item.title) }
    }

    @Test func resizeDecodesAndClamps() throws {
        let request = try JSONDecoder().decode(
            ControlServerRequest.self,
            from: Data(#"{"id":"1","command":"resize","width":500,"height":400,"live":true,"steps":1000}"#.utf8)
        )
        guard case .resize(let params) = request.command else { Issue.record("not resize"); return }
        #expect(params == ResizeParams(width: 500, height: 400, live: true, steps: ResizeParams.stepLimit))
        let plain = try JSONDecoder().decode(ControlServerRequest.self, from: Data(#"{"id":"2","command":"resize","width":1,"height":2}"#.utf8))
        guard case .resize(let defaults) = plain.command else { Issue.record("not resize"); return }
        #expect(defaults.live == false && defaults.steps == 8)
    }

    @Test func clicksAndArrowKeysDriveAScrolledTextView() async throws {
        let (window, textView) = makeScrolledTextView()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        textView.setSelectedRange(NSRange(location: 0, length: 0))

        let hit = try #require(TextSpanLocator.locate("needle 150", occurrence: 0, in: [textView], revealing: true))
        let center = CGPoint(x: hit.rectInWindow.midX, y: hit.rectInWindow.midY)
        #expect(hit.isVisible)
        #expect(SyntheticClick.hitView(at: center, in: window) === textView)

        let mouseUps = MouseUpCounter(window: window)
        defer { mouseUps.stop() }
        trace("click start")
        await SyntheticClick.perform(at: center, in: window)
        trace("click end")
        let needle = (textView.string as NSString).range(of: "needle 150")
        // A click gives up on its mouse-up after 2 s, and a loaded run can
        // deliver it later; the text view then moves the caret back under it.
        trace("mouse-up wait start")
        await eventually { mouseUps.count == 1 }
        trace("mouse-up wait end")
        #expect(NSLocationInRange(textView.selectedRange().location, needle))

        let start = needle.location + 3
        textView.setSelectedRange(NSRange(location: start, length: 0))
        try await press("left", in: window)
        #expect(textView.selectedRange() == NSRange(location: start - 1, length: 0))
        try await press("right", modifiers: ["shift"], in: window)
        #expect(textView.selectedRange() == NSRange(location: start - 1, length: 1))
        try await press("down", in: window)
        #expect(textView.selectedRange().location > NSMaxRange(needle))

        if SyntheticKey.keyCode(for: "@") == nil, SyntheticKey.shiftedKeyCode(for: "@") != nil {
            try await press("@", in: window)
            #expect(textView.string.contains("@"))
        }
    }

    /// A text view reads the keyboard's modifiers, not the event's, so a click
    /// has to supply its own or it picks up whatever the user is holding down.
    @Test func aTextViewSeesTheClicksOwnModifiers() async throws {
        let (window, textView) = makeScrolledTextView()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        let hit = try #require(TextSpanLocator.locate("needle 3", occurrence: 0, in: [textView]))
        let mouseUps = MouseUpCounter(window: window)
        defer { mouseUps.stop() }

        await SyntheticClick.perform(at: CGPoint(x: hit.rectInWindow.midX, y: hit.rectInWindow.midY), in: window, modifiers: .shift)
        await eventually { mouseUps.count == 1 }

        let needle = (textView.string as NSString).range(of: "needle 3")
        #expect(textView.selectedRange().location == 0)
        #expect(NSLocationInRange(textView.selectedRange().length, needle))
    }

    @Test func spansScrolledOutOfViewReportNotVisibleWithoutRevealing() async throws {
        let (window, textView) = makeScrolledTextView()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        let hit = try #require(TextSpanLocator.locate("needle 150", occurrence: 0, in: [textView]))
        #expect(!hit.isVisible)
    }

    @Test func aChordThatRunsAModalStillReturns() async throws {
        let view = ModalChordView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        let window = makeWindow(content: view, size: view.frame.size)
        defer { window.close() }

        for attempt in 1... {
            guard attempt <= 100 else {
                Issue.record("A parallel test held the main queue through 100 attempts, so no press was tested")
                return
            }
            trace("modal probe start")
            let probe = await ModalChordView.probe()
            trace("modal probe end: \(probe)")
            guard probe != .cancelled else {
                Issue.record("Cancelled while waiting for the probe's run-loop block")
                return
            }
            guard probe == .drains else {
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            view.isReleased = false
            trace("modal press start")
            defer { trace("modal press end") }
            try await withTaskCancellationHandler {
                try await press("k", modifiers: ["command", "control", "option"], in: window)
            } onCancel: {
                RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { view.isReleased = true } }
                // A block queued off the main thread runs only once the run loop wakes.
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
            guard !view.wasDeliveredFromMainQueue else {
                Issue.record("The key request sent its press from main-queue work, so it could only return after the modal ended")
                return
            }
            // A parallel test's nested run loop took the main queue between the probe and the press.
            guard !view.wasInsideMainQueueWork else { continue }
            #expect(view.isInModal)
            view.isReleased = true
            trace("modal exit wait start")
            await eventually { !view.isInModal }
            trace("modal exit wait end")
            return
        }
    }

    /// Spins a modal run loop on its chord, as `NSApp.runModal` does for ⌘Q
    /// with an agent running. A real modal session would disable every other
    /// test's menu chords while it runs.
    ///
    /// A parallel test can leave a nested run loop running inside main-queue
    /// work, and inside that the main queue never drains, so no press could
    /// return mid-modal. `probe` checks for that before the test presses,
    /// and the press's nearest run-loop callout tells the key request's own
    /// main-queue work apart from another test's.
    private final class ModalChordView: NSView {
        var isInModal = false
        var isReleased = false
        private(set) var wasInsideMainQueueWork = false
        private(set) var wasDeliveredFromMainQueue = false

        enum Probe: Sendable { case drains, stuck, cancelled }

        /// Whether the main queue drains inside a nested run loop started the
        /// way the key request starts its press.
        static func probe() async -> Probe {
            let answer = AnswerOnce()
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    answer.attach(continuation)
                    RunLoop.main.perform(inModes: [.common]) {
                        MainActor.assumeIsolated { answer.resume(mainQueueDrains() ? .drains : .stuck) }
                    }
                }
            } onCancel: {
                answer.resume(.cancelled)
            }
        }

        private nonisolated final class AnswerOnce: Sendable {
            private struct State {
                var continuation: CheckedContinuation<Probe, Never>?
                var answer: Probe?
            }

            private let state = Mutex(State())

            func attach(_ continuation: CheckedContinuation<Probe, Never>) {
                let early = state.withLock { state -> Probe? in
                    if state.answer == nil { state.continuation = continuation }
                    return state.answer
                }
                if let early { continuation.resume(returning: early) }
            }

            func resume(_ answer: Probe) {
                let pending = state.withLock { state -> CheckedContinuation<Probe, Never>? in
                    guard state.answer == nil else { return nil }
                    state.answer = answer
                    defer { state.continuation = nil }
                    return state.continuation
                }
                pending?.resume(returning: answer)
            }
        }

        /// The main queue drains on a nested loop's first pass when it can at
        /// all, so twenty passes without it means it is stuck.
        private static func mainQueueDrains() -> Bool {
            let flag = Flag()
            DispatchQueue.main.async { MainActor.assumeIsolated { flag.isSet = true } }
            for _ in 0..<20 where !flag.isSet {
                RunLoop.current.run(mode: .modalPanel, before: Date(timeIntervalSinceNow: 0.05))
            }
            return flag.isSet
        }

        @MainActor private final class Flag {
            var isSet = false
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            guard event.charactersIgnoringModifiers == "k",
                  event.modifierFlags.isSuperset(of: [.command, .control, .option])
            else { return super.performKeyEquivalent(with: event) }
            isInModal = true
            let callout = Thread.callStackSymbols.first {
                $0.contains("__CFRUNLOOP_IS_CALLING_OUT_TO_A_BLOCK__") || $0.contains("__CFRUNLOOP_IS_SERVICING_THE_MAIN_DISPATCH_QUEUE__")
            }
            wasDeliveredFromMainQueue = callout?.contains("MAIN_DISPATCH_QUEUE") ?? false
            wasInsideMainQueueWork = !Self.mainQueueDrains()
            while !wasInsideMainQueueWork, !isReleased {
                RunLoop.current.run(mode: .modalPanel, before: Date(timeIntervalSinceNow: 0.05))
            }
            isInModal = false
            return true
        }
    }

    /// Puts a default-mode run loop block in front of every main-actor turn,
    /// and notes whether one ran from within a main-queue job.
    @MainActor private final class RunLoopBlocks {
        private(set) var runs = 0
        private(set) var ranInsideTheClick = false
        /// A block that a nested run loop runs sees the pumping task's values.
        @TaskLocal static var isClicking = false
        private var isPending = false
        private var scheduling: Task<Void, Never>?

        func start() {
            scheduling = Task {
                while !Task.isCancelled {
                    schedule()
                    await Task.yield()
                }
            }
        }

        func stop() {
            scheduling?.cancel()
        }

        private func schedule() {
            guard !isPending else { return }
            isPending = true
            RunLoop.main.perform(inModes: [.default]) {
                MainActor.assumeIsolated {
                    self.runs += 1
                    if Self.isClicking { self.ranInsideTheClick = true }
                    self.isPending = false
                }
            }
        }
    }

    @MainActor private final class MouseUpCounter {
        private(set) var count = 0
        private var monitor: Any?

        init(window: NSWindow) {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
                if event.window === window { self?.count += 1 }
                return event
            }
        }

        func stop() {
            monitor.map(NSEvent.removeMonitor)
            monitor = nil
        }
    }

    /// Brackets a wait in the run's output, so a hung run names the one that never ended.
    private func trace(_ tag: String) {
        Log.control.debug("ControlInputTests wait: \(tag, privacy: .public)")
    }

    private func press(_ key: String, modifiers: [String] = [], in window: NSWindow) async throws {
        try await SyntheticKey.perform(try InProcessControlBackend.shortcut(from: KeyParams(key: key, modifiers: modifiers)), in: window)
    }

    /// A menu or modal opened by a run loop block that ran inside the click's
    /// task would leave the control server unable to answer.
    @Test func aClickRunsNoRunLoopBlocksInsideItsTask() async throws {
        let view = NSView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        let window = makeWindow(content: view, size: view.frame.size)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        let blocks = RunLoopBlocks()
        blocks.start()
        defer { blocks.stop() }

        // Whether a block is pending just as the click waits varies by run.
        for _ in 0..<10 where !blocks.ranInsideTheClick {
            await RunLoopBlocks.$isClicking.withValue(true) {
                await SyntheticClick.perform(at: CGPoint(x: 100, y: 50), in: window)
            }
        }

        #expect(blocks.runs > 0)
        #expect(!blocks.ranInsideTheClick)
    }

    /// No other main-actor work runs until a tracking loop inside a main-actor
    /// job ends, so that work can't be what posts the mouse-up.
    @Test(arguments: [false, true])
    func aClickSeesAMouseUpThatATrackingLoopTakes(insideMainActorJob: Bool) async throws {
        let view = TrackingView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        view.tracksInsideMainActorJob = insideMainActorJob
        let window = makeWindow(content: view, size: view.frame.size)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))

        let sawMouseUp = await SyntheticClick.perform(at: CGPoint(x: 100, y: 50), in: window)

        // The click gives up after 2 s, which a loaded run can outlast.
        #expect(sawMouseUp || !view.tookMouseUp)
        await eventually { view.hasTracked }
        #expect(view.tookMouseUp)
    }

    private final class TrackingView: NSView {
        var tracksInsideMainActorJob = false
        private(set) var hasTracked = false
        private(set) var tookMouseUp = false

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard tracksInsideMainActorJob else { return track() }
            Task { track() }
            for _ in 0..<300 where !hasTracked {
                RunLoop.current.run(mode: .eventTracking, before: Date(timeIntervalSinceNow: 0.01))
            }
        }

        /// The queue is the whole app's, so a test running beside this one
        /// can have its mouse-up there, which goes back once ours arrives.
        /// Other tests' main-actor work can hold one wait for many seconds,
        /// so this gives up after a number of waits, not a time.
        private func track() {
            var others: [NSEvent] = []
            defer {
                others.forEach { NSApp.postEvent($0, atStart: false) }
                hasTracked = true
            }
            var emptyWaits = 0
            while emptyWaits < 300 {
                let next = window?.nextEvent(
                    matching: .leftMouseUp, until: Date(timeIntervalSinceNow: 0.01), inMode: .eventTracking, dequeue: true
                )
                if let next, next.windowNumber == window?.windowNumber {
                    tookMouseUp = true
                    return
                }
                if let next { others.append(next) } else { emptyWaits += 1 }
            }
        }
    }

    @Test func aLiveResizeBracketsEverySize() async throws {
        let probe = LiveResizeProbe(frame: CGRect(x: 0, y: 0, width: 400, height: 300))
        probe.autoresizingMask = [.width, .height]
        let content = NSView(frame: probe.frame)
        content.addSubview(probe)
        let window = makeWindow(content: content, size: probe.frame.size)
        defer { window.close() }
        probe.log.removeAll()

        let result = try await InProcessControlBackend().resize(
            ResizeParams(width: 320, height: 300, windowNumber: window.windowNumber, live: true, steps: 4, stepDelay: 0)
        )
        #expect(result.width == 320 && result.sizes.count == 4)
        #expect(probe.log.first == "will")
        #expect(probe.log.last == "did")
        #expect(probe.log.dropFirst().dropLast().allSatisfy { $0.hasSuffix("live") }, "\(probe.log)")
        #expect(!window.inLiveResize)

        probe.log.removeAll()
        _ = try await InProcessControlBackend().resize(ResizeParams(width: 360, height: 300, windowNumber: window.windowNumber))
        #expect(probe.log == ["360"])
    }

    private final class LiveResizeProbe: NSView {
        var log: [String] = []

        override func viewWillStartLiveResize() {
            super.viewWillStartLiveResize()
            log.append("will")
        }

        override func viewDidEndLiveResize() {
            super.viewDidEndLiveResize()
            log.append("did")
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            log.append("\(Int(newSize.width))" + (inLiveResize ? " live" : ""))
        }
    }

    /// A posted click is handled on a later run-loop pass than the one that
    /// posted it, and under a parallel test run that can be many, so this
    /// counts no passes.
    private func eventually(_ condition: () -> Bool) async {
        while !condition(), !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(condition())
    }

    private func makeScrolledTextView() -> (NSWindow, NSTextView) {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.frame = CGRect(x: 0, y: 0, width: 300, height: 120)
        let textView = scrollView.documentView as! NSTextView
        textView.string = (1...200).map { "line \($0) needle \($0)" }.joined(separator: "\n")
        return (makeWindow(content: scrollView, size: scrollView.frame.size), textView)
    }

    private func makeWindow(content: NSView, size: CGSize) -> NSWindow {
        content.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: content.frame, styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        window.orderFrontRegardless()
        return window
    }
}
