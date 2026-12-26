import AppKit
import SwiftUI
import Testing

@testable import Plume

/// Hosts real views in an `NSWindow` and checks what the control server sees:
/// `plumeID` registers a hosted SwiftUI control with a real frame, the text
/// dump names text and disabled controls and skips hidden views, a
/// substring resolves to a rect inside its text view, a synthetic click fires
/// a SwiftUI tap gesture, and a synthetic hover
/// reaches a `plumeHover` region and draws the overlay cursor. None of it
/// activates the app.
///
/// Needs a GUI session, like `SurfaceCommandTests`; from a headless shell the
/// windows never lay out.
@MainActor
@Suite(.serialized)
struct ControlHierarchyTests {
    @Test func plumeIDRegistersAHostedControlWithItsFrame() async throws {
        // Other suites register controls in parallel, so scope lookups to this window.
        let registry = ControlRegistry.shared
        let host = NSHostingView(rootView:
            VStack {
                Text("x").plumeID("probe-text", label: "Probe")
                Button("Go") {}.plumeID("probe-button").disabled(true)
            }
            .frame(width: 200, height: 100)
        )
        let window = makeWindow(content: host, size: CGSize(width: 200, height: 100))
        defer { window.close() }
        func mine(_ id: String) -> [ControlEntry] {
            registry.entries(id: id, windowNumber: window.windowNumber).map(\.entry)
        }
        try await settle(window) {
            ["probe-text", "probe-button"].allSatisfy { id in
                mine(id).count == 1 && mine(id).allSatisfy { $0.frame.width > 0 }
            }
        }

        let text = try #require(mine("probe-text").first)
        #expect(text.label == "Probe")
        #expect(text.frame.width > 0 && text.frame.height > 0)
        #expect(text.frame.minX >= 0 && text.frame.maxY <= 100)
        #expect(text.window === window)

        let button = try #require(mine("probe-button").first)
        #expect(button.isEnabled == false)

        let backend = InProcessControlBackend(registry: registry)
        let dump = try backend.hierarchy(HierarchyParams(windowNumber: window.windowNumber))
        let rendered = try #require(dump.text)
        #expect(rendered.contains("control probe-text#0 label=\"Probe\""))
        #expect(rendered.contains("control probe-button#0") && rendered.contains("disabled"))
    }

    /// A re-render that changes only what a closure captures, as switching
    /// tasks does for the tab strip, must still reach the registered entry.
    @Test func invokeRunsTheClosureFromTheLatestRender() async throws {
        let registry = ControlRegistry.shared
        let model = InvokeTarget()
        let host = NSHostingView(rootView: InvokeProbe(model: model).frame(width: 100, height: 40))
        let window = makeWindow(content: host, size: CGSize(width: 100, height: 40))
        defer { window.close() }
        try await settle(window) { registry.entries(id: "probe-latest-invoke").contains { $0.entry.window === window } }

        model.target = "B"
        try await settle(window)
        _ = try await InProcessControlBackend(registry: registry).invoke(.control(id: "probe-latest-invoke", index: nil, label: nil))
        #expect(model.hits == ["B"])
    }

    @Test func dumpReadsTextAndSkipsHiddenViews() throws {
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        let label = NSTextField(labelWithString: "hello")
        label.frame = CGRect(x: 10, y: 150, width: 100, height: 20)
        let button = NSButton(title: "Press", target: nil, action: nil)
        button.frame = CGRect(x: 10, y: 100, width: 100, height: 30)
        button.isEnabled = false
        let hidden = NSTextField(labelWithString: "secret")
        hidden.frame = CGRect(x: 10, y: 50, width: 100, height: 20)
        hidden.isHidden = true
        let plain = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        plain.addSubview(label)
        plain.addSubview(button)
        plain.addSubview(hidden)
        root.addSubview(plain)
        let window = makeWindow(content: root, size: CGSize(width: 300, height: 200))
        defer { window.close() }

        let node = HierarchyDumper.dump(root: root, controls: [], contentHeight: 200, textLimit: 200)
        let text = HierarchyDumper.render(node)
        #expect(text.contains("NSTextField \"hello\" (10,30 100×20)"))
        #expect(text.contains("NSButton \"Press\" (10,70 100×30) disabled"))
        #expect(!text.contains("secret"))
        #expect(node.children.allSatisfy { $0.kind != "NSView" }, "a plain container view collapses into its children")
    }

    @Test func aScopedDumpLeavesOutControlsOutsideItsRoot() throws {
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 200))
        let panel = NSView(frame: CGRect(x: 0, y: 0, width: 300, height: 50))
        root.addSubview(panel)
        let window = makeWindow(content: root, size: CGSize(width: 300, height: 200))
        defer { window.close() }
        func entry(_ id: String, y: CGFloat) -> (index: Int, entry: ControlEntry) {
            (0, ControlEntry(token: UUID(), id: id, label: nil, value: nil, isEnabled: true, frame: CGRect(x: 10, y: y, width: 20, height: 10), window: window, invoke: nil, setValue: nil))
        }
        let controls = [entry("inside", y: 170), entry("outside", y: 20)]

        let scoped = HierarchyDumper.render(HierarchyDumper.dump(root: panel, controls: controls, contentHeight: 200, textLimit: 200))
        #expect(scoped.contains("inside"))
        #expect(!scoped.contains("outside"))
        let whole = HierarchyDumper.render(HierarchyDumper.dump(root: root, controls: controls, contentHeight: 200, textLimit: 200))
        #expect(whole.contains("inside") && whole.contains("outside"))
    }

    @Test func aSubstringResolvesToARectInsideItsTextView() async throws {
        let textView = NSTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 60))
        textView.string = "hello world, hello again"
        let window = makeWindow(content: textView, size: CGSize(width: 300, height: 60))
        defer { window.close() }
        try await settle(window)
        let wasActive = NSApp.isActive

        let first = try #require(TextSpanLocator.locate("hello", occurrence: 0, in: [textView]))
        let second = try #require(TextSpanLocator.locate("hello", occurrence: 1, in: [textView]))
        let frame = textView.convert(textView.bounds, to: nil)
        #expect(frame.contains(first.rectInWindow))
        #expect(frame.contains(second.rectInWindow))
        #expect(second.rectInWindow.minX > first.rectInWindow.maxX)
        #expect(TextSpanLocator.locate("absent", occurrence: 0, in: [textView]) == nil)

        await SyntheticClick.perform(at: CGPoint(x: first.rectInWindow.midX, y: first.rectInWindow.midY), in: window)
        #expect(wasActive || !NSApp.isActive)
    }

    @Test func aClickFiresATapGestureInAHostedView() async throws {
        let taps = Hovered()
        let host = NSHostingView(rootView:
            VStack(spacing: 0) {
                Color.red.frame(width: 200, height: 50).onTapGesture { taps.log.append("top") }
                Color.blue.frame(width: 200, height: 50).onTapGesture { taps.log.append("bottom") }
            }
        )
        let window = makeWindow(content: host, size: CGSize(width: 200, height: 100))
        defer { window.close() }
        try await settle(window)
        let wasActive = NSApp.isActive

        // SwiftUI drops a tap held past about 0.75s, which a busy main thread
        // can stretch any hold into.
        await SyntheticClick.perform(at: CGPoint(x: 100, y: 25), in: window, hold: .zero)
        #expect(taps.log == ["bottom"])
        #expect(wasActive || !NSApp.isActive)
    }

    /// The default hold, which the control server's clicks use. A stalled main
    /// thread stretches it past what a tap allows, so only such a click is
    /// tried again.
    @Test func aDefaultClickFiresATapGestureInAHostedView() async throws {
        let taps = Hovered()
        let host = NSHostingView(rootView: Color.red.frame(width: 200, height: 100).onTapGesture { taps.log.append("tap") })
        let window = makeWindow(content: host, size: CGSize(width: 200, height: 100))
        defer { window.close() }
        try await settle(window)
        var down = 0.0
        var held = 0.0
        let monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp]) { event in
            guard event.windowNumber == window.windowNumber else { return event }
            let now = ProcessInfo.processInfo.systemUptime
            if event.type == .leftMouseDown { down = now } else { held = now - down }
            return event
        }
        defer { monitor.map(NSEvent.removeMonitor) }

        for _ in 0..<10 {
            await SyntheticClick.perform(at: CGPoint(x: 100, y: 50), in: window)
            // Comfortably under the limit, so a hold that short must have tapped.
            if !taps.log.isEmpty || held < 0.5 { break }
        }

        #expect(taps.log == ["tap"], "held \(held) s")
    }

    @Test func syntheticHoverReachesAPlumeHoverRegionAndShowsTheOverlay() async throws {
        let registry = HoverRegistry.shared
        let hovered = Hovered()
        let host = NSHostingView(rootView:
            VStack(spacing: 0) {
                Color.red.frame(width: 200, height: 50).plumeHover { hovered.top = $0; hovered.log.append("top \($0)") }
                Color.blue.frame(width: 200, height: 50).plumeHover { hovered.bottom = $0; hovered.log.append("bottom \($0)") }
            }
        )
        let window = makeWindow(content: host, size: CGSize(width: 200, height: 100))
        defer { window.close() }
        try await settle(window) {
            let mine = registry.all.filter { $0.window === window }
            return mine.count == 2 && mine.allSatisfy { $0.frame.width > 0 }
        }
        let wasActive = NSApp.isActive

        SyntheticHover.move(to: CGPoint(x: 100, y: 75), in: window)
        #expect(hovered.top == true && hovered.bottom == false, "\(hovered.log)")
        let overlay = try #require(ControlOverlay.existing(for: window))
        #expect(window.childWindows?.count == 1)
        #expect(overlay.view.cursor == CGPoint(x: 100, y: 75))

        SyntheticHover.move(to: CGPoint(x: 100, y: 25), in: window)
        #expect(hovered.top == false && hovered.bottom == true, "\(hovered.log)")

        SyntheticHover.leave(window)
        #expect(hovered.top == false && hovered.bottom == false, "\(hovered.log)")
        overlay.remove()
        #expect(window.childWindows?.isEmpty ?? true)
        #expect(ControlOverlay.existing(for: window) == nil)
        #expect(wasActive || !NSApp.isActive)
    }

    @MainActor @Observable
    final class InvokeTarget {
        var target = "A"
        var hits: [String] = []
    }

    private struct InvokeProbe: View {
        let model: InvokeTarget

        var body: some View {
            let target = model.target
            Color.clear.frame(width: 50, height: 20).plumeID("probe-latest-invoke", invoke: { model.hits.append(target) })
        }
    }

    @MainActor
    private final class Hovered {
        var top = false
        var bottom = false
        var log: [String] = []
    }

    private func makeWindow(content: NSView, size: CGSize) -> NSWindow {
        content.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: content.frame, styleMask: [.titled], backing: .buffered, defer: false)
        // A programmatic window releases itself on close; ARC would then
        // release it a second time and crash inside a pending window animation.
        window.isReleasedWhenClosed = false
        window.contentView = content
        window.setFrameOrigin(Self.originAwayFromPointer(for: window.frame.size))
        window.orderFrontRegardless()
        return window
    }

    /// `plumeHover` forwards the real pointer's hover too, so a window under
    /// the real pointer would hear hovers the test never sent.
    private static func originAwayFromPointer(for size: CGSize) -> CGPoint {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return .zero }
        return CGPoint(
            x: pointer.x < visible.midX ? visible.maxX - size.width : visible.minX,
            y: pointer.y < visible.midY ? visible.maxY - size.height : visible.minY
        )
    }

    /// Lays the window out on every turn, so registration never waits for a
    /// display cycle, and counts turns rather than wall time: a full run can
    /// hold the main actor for most of a minute between two turns.
    private func settle(_ window: NSWindow, until ready: () -> Bool = { true }, turns: Int = 200) async throws {
        for turn in 1...turns {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            if turn >= 2, ready() { return }
        }
        Issue.record("registration did not settle in \(turns) turns: controls=\(ControlRegistry.shared.entries().map { "\($0.entry.id) \($0.entry.frame) w=\($0.entry.window?.windowNumber ?? -1)" }) hovers=\(HoverRegistry.shared.all.map { "\($0.frame) w=\($0.window?.windowNumber ?? -1)" })")
    }
}
