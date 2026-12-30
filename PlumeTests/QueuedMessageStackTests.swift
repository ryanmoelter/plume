import AppKit
import SwiftUI
import Testing
@testable import Plume

/// The chips above the composer take only the height they need, up to a cap.
/// A long message is cut off until its chip is invoked. The stack's height,
/// which sets the chat's bottom inset, changes once per change of the chips.
/// The last chip stays in view until the user scrolls away from it or queues
/// a prompt, which then stays in view instead.
@MainActor
struct QueuedMessageStackTests {
    @Observable
    final class Model {
        var items: [QueuedMessageItem] = []
        var maxHeight: CGFloat = 200
        var reduceMotion = false
        var composerHeight: CGFloat = 0
        /// Sets the cap from the measured heights, as the chat tab does.
        var capFollowsWindow = false
        @ObservationIgnored var heights: [CGFloat] = []
    }

    private struct Root: View {
        let model: Model
        @State private var chatHeight: CGFloat = 0
        @State private var measuredComposerHeight: CGFloat = 0

        private var cap: CGFloat? {
            QueuedMessageStack.maxHeight(inChatOfHeight: chatHeight, composerHeight: measuredComposerHeight)
        }

        var body: some View {
            // Stands for the chat behind the chips.
            ScrollView { Color.gray.frame(height: 2000) }.overlay(alignment: .bottom) {
                VStack(spacing: 0) {
                    QueuedMessageStack(items: model.items, maxHeight: model.maxHeight, bottomSpacing: 8)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.heights.append($0) }
                    Color.gray.frame(height: model.composerHeight)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredComposerHeight = $0 }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { chatHeight = $0 }
            .onChange(of: cap) { _, cap in
                if model.capFollowsWindow, let cap { model.maxHeight = cap }
            }
            .environment(\.theme, Snapshot.fixedTheme(.light))
            .environment(\._accessibilityReduceMotion, model.reduceMotion)
        }
    }

    private let model = Model()
    private let window: NSWindow
    private var maxHeight: CGFloat { model.maxHeight }

    init() {
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 500, height: 600), styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Root(model: model))
    }

    private func item(_ text: String) -> QueuedMessageItem {
        QueuedMessageItem(
            WaitingAgentMessage(id: UUID(), kind: .message(sender: .init(name: "fix-login")), text: text, timing: .whenAgentIsFree),
            awaitingPlanAnswer: false
        ) {}
    }

    private func ownItem(_ text: String) -> QueuedMessageItem {
        QueuedMessageItem(
            id: UUID().uuidString, text: text, state: .queued,
            control: .init(id: AccessibilityID.waitingAgentMessage, label: text, value: "queued")
        ) {}
    }

    /// Everything these tests read that a layout pass or an animation moves.
    private struct Layout: Equatable {
        /// Sorted, because a chip scrolled out of view keeps an old frame.
        var chips: [String]
        var frames: [CGRect]
        var heights: [CGFloat]
        var document: CGRect?
        var visible: CGRect?
        var fade: String?
    }

    private var layout: Layout {
        let scrollView = stackScrollView
        let fade = ControlRegistry.shared.entries(id: AccessibilityID.waitingMessagesFade).map(\.entry).first { $0.window === window }
        return Layout(
            chips: chips.compactMap(\.label).sorted(), frames: chips.map(\.frame), heights: model.heights,
            document: scrollView?.documentView?.frame, visible: scrollView?.documentVisibleRect, fade: fade?.currentValue
        )
    }

    /// Waits until the model's chips are the ones on screen and nothing has
    /// moved for `stillPasses` layout passes.
    private func settle(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let stillPasses = 6
        var last: Layout?
        var still = 0
        for _ in 0..<1000 {
            window.contentView?.layoutSubtreeIfNeeded()
            let current = layout
            still = current == last && current.chips == model.items.map(\.control.label).sorted() ? still + 1 : 0
            if still == stillPasses { return }
            last = current
            // Animations and scrolls move on the run loop, which a busy main
            // actor can keep from turning between two passes.
            await withCheckedContinuation { continuation in AfterCommit.perform { continuation.resume() } }
            try await Task.sleep(for: .milliseconds(16))
        }
        Issue.record("The stack never settled", sourceLocation: sourceLocation)
    }

    /// The heights the stack took while `change` settled.
    private func heights(after change: () -> Void) async throws -> [CGFloat] {
        model.heights = []
        change()
        try await settle()
        return model.heights
    }

    /// Top to bottom.
    private var chips: [ControlEntry] {
        ControlRegistry.shared.entries(id: AccessibilityID.waitingAgentMessage).map(\.entry).filter { $0.window === window }
    }

    private func invoke(_ chip: ControlEntry?) throws {
        let action = try #require(chip?.invoke)
        action()
    }

    private var toggle: (() -> Void)? { chips.first?.invoke }

    /// Where the chips show, in the same coordinates as a chip's frame.
    private var viewport: CGRect {
        let bounds = window.contentView?.bounds ?? .zero
        return CGRect(x: 0, y: bounds.maxY - model.composerHeight - maxHeight, width: bounds.width, height: maxHeight)
    }

    private func scrollView(at point: CGPoint) -> NSScrollView? {
        guard let content = window.contentView, let frame = content.superview else { return nil }
        let y = content.isFlipped ? point.y : content.bounds.height - point.y
        let hit = content.hitTest(content.convert(CGPoint(x: point.x, y: y), to: frame))
        return sequence(first: hit, next: { $0?.superview }).lazy.compactMap { $0 as? NSScrollView }.first { _ in true }
    }

    private var stackScrollView: NSScrollView? {
        func find(_ view: NSView) -> [NSScrollView] {
            ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(find)
        }
        return window.contentView.map(find)?.first { abs($0.frame.height - maxHeight) < 0.5 }
    }

    private func scrollToTop() throws { try scroll(to: 0) }

    private func scroll(to y: CGFloat) throws {
        let scrollView = try #require(stackScrollView)
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private var longChip: ControlEntry? { chips.first { $0.label?.hasPrefix("Line 1") == true } }

    private func expectNewestInView(sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(try #require(chips.last).frame.maxY == viewport.maxY - 8, sourceLocation: sourceLocation)
        try expectScrolledToBottom(sourceLocation: sourceLocation)
    }

    /// Read from AppKit, because SwiftUI can report frames for an offset the
    /// scroll view never took, and keeps a chip's old frame when a window
    /// resize moves it without moving it in its superview.
    private func expectScrolledToBottom(sourceLocation: SourceLocation = #_sourceLocation) throws {
        try expectAtBottom(#require(stackScrollView), sourceLocation: sourceLocation)
    }

    private func expectAtBottom(_ scrollView: NSScrollView, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let document = try #require(scrollView.documentView)
        #expect(abs(scrollView.documentVisibleRect.maxY - document.frame.height) < 1, sourceLocation: sourceLocation)
    }

    private func expectLongChipAtItsStart(sourceLocation: SourceLocation = #_sourceLocation) throws {
        let chip = try #require(longChip)
        // Clear of the fade over the chips above it, and with nothing above, at the edge.
        let start = chips.first?.label == chip.label ? 0 : ScrollEdgeFade.height(inViewportOf: maxHeight)
        #expect((start...start + 6).contains(chip.frame.minY - viewport.minY), sourceLocation: sourceLocation)
        let above = chips.prefix { $0.label != chip.label }.map { $0.frame.height + Spacing.xs }.reduce(0, +)
        let offset = try #require(stackScrollView).documentVisibleRect.minY
        #expect((start...start + 6).contains(above - offset), sourceLocation: sourceLocation)
    }

    private var longText: String { (1...40).map { "Line \($0)" }.joined(separator: "\n") }

    @Test func eachChangeMovesTheChatOnce() async throws {
        defer { window.contentView = nil }
        try await settle()
        let (first, second) = (item("Schema is final"), item("Tests pass"))

        let one = try await heights { model.items = [first] }
        let two = try await heights { model.items = [first, second] }
        #expect(one.count == 1 && two.count == 1)
        #expect(try #require(two.last) > #require(one.last))
        #expect(try await heights { model.items = [second] } == one)
        #expect(try await heights { model.items = [] } == [0])
    }

    @Test func aLongMessageOpensWithinTheCap() async throws {
        defer { window.contentView = nil }
        try await settle()
        let short = try #require(try await heights { model.items = [item("One line")] }.last)
        #expect(toggle == nil)
        let collapsed = try #require(try await heights { model.items = [item(longText)] }.last)
        #expect(collapsed > short && collapsed < maxHeight)

        let expand = try #require(toggle)
        expand()
        try await settle()
        #expect(model.heights.last == maxHeight)
        let collapse = try #require(toggle)
        collapse()
        try await settle()
        #expect(model.heights.last == collapsed)
    }

    @Test func manyChipsStopAtTheCap() async throws {
        defer { window.contentView = nil }
        try await settle()
        #expect(try await heights { model.items = (1...8).map { item("Message \($0)") } }.last == maxHeight)
    }

    // MARK: - What stays in view

    @Test func theNewestStaysInViewAsTheCapShrinks() async throws {
        defer { window.contentView = nil }
        model.maxHeight = 400
        model.items = [item("One"), item("Two"), item(longText)]
        try await settle()
        try expectScrolledToBottom()

        model.maxHeight = 120
        try await settle()
        try expectScrolledToBottom()

        window.setContentSize(CGSize(width: 260, height: 500))
        try await settle()
        try expectScrolledToBottom()
    }

    @Test func theNewestStaysInViewAsTheDraftGrows() async throws {
        defer { window.contentView = nil }
        model.capFollowsWindow = true
        model.composerHeight = 100
        window.setContentSize(CGSize(width: 500, height: 610))
        model.items = (1...12).map { item("Message \($0)") }
        try await settle()
        #expect(maxHeight == 255)
        try expectNewestInView()

        for height in stride(from: CGFloat(120), through: 260, by: 20) {
            model.composerHeight = height
            try await settle()
            #expect(maxHeight == (610 - height) / 2)
            try expectNewestInView()
        }
        model.composerHeight = 100
        try await settle()
        try expectNewestInView()
    }

    @Test(arguments: [1, 12])
    func theNewestStaysInViewAsTheWindowShrinks(steps: Int) async throws {
        defer { window.contentView = nil }
        model.capFollowsWindow = true
        window.setContentSize(CGSize(width: 900, height: 700))
        let paragraph = String(repeating: "The schema change is final and the tests pass. ", count: 12)
        model.items = [item("One"), item("Two"), item(paragraph)]
        try await settle()
        try expectNewestInView()

        let scrollView = try #require(stackScrollView)
        for step in 1...steps {
            let progress = CGFloat(step) / CGFloat(steps)
            window.setContentSize(CGSize(width: 900 - 600 * progress, height: 700 - 380 * progress))
            window.contentView?.layoutSubtreeIfNeeded()
            try expectAtBottom(scrollView)
            try await Task.sleep(for: .milliseconds(16))
            try expectAtBottom(scrollView)
        }
        try await settle()
        try expectScrolledToBottom()
    }

    /// No run loop turn passes before the check, so a correction that comes
    /// after the resize fails it.
    @Test func theNewestIsInViewInTheFrameOfAResize() async throws {
        defer { window.contentView = nil }
        model.items = (1...8).map { item("Message \($0)") }
        try await settle()
        let scrollView = try #require(stackScrollView)

        for height in stride(from: CGFloat(190), through: 100, by: -10) {
            model.maxHeight = height
            window.contentView?.layoutSubtreeIfNeeded()
            #expect(scrollView.frame.height == height)
            try expectAtBottom(scrollView)
        }
    }

    @Test func aScrollRightAfterAResizeStays() async throws {
        defer { window.contentView = nil }
        model.items = (1...8).map { item("Message \($0)") }
        try await settle()

        model.maxHeight = 150
        window.contentView?.layoutSubtreeIfNeeded()
        try scroll(to: 20)
        try await settle()
        #expect(try #require(stackScrollView).documentVisibleRect.minY == 20)
    }

    @Test func aResizeLeavesAStackTheUserScrolledUp() async throws {
        defer { window.contentView = nil }
        model.items = (1...8).map { item("Message \($0)") }
        try await settle()
        try scrollToTop()
        try await settle()
        #expect(try #require(chips.first).frame.minY == viewport.minY)

        model.maxHeight = 150
        try await settle()
        #expect(try #require(chips.first).frame.minY == viewport.minY)
    }

    @Test(arguments: [false, true], [0, 2])
    func anOpenedMessageShowsFromItsStart(reduceMotion: Bool, chipsAbove: Int) async throws {
        defer { window.contentView = nil }
        model.reduceMotion = reduceMotion
        model.items = (0..<chipsAbove).map { item("Above \($0)") } + [item(longText)]
        try await settle()
        try invoke(longChip)
        try await settle()
        try expectLongChipAtItsStart()

        try invoke(longChip)
        try await settle()
        try expectNewestInView()
    }

    @Test(arguments: [false, true])
    func aClosedMessageStaysInViewAboveOthers(reduceMotion: Bool) async throws {
        defer { window.contentView = nil }
        model.reduceMotion = reduceMotion
        model.items = [item(longText)] + (1...8).map { item("Message \($0)") }
        try await settle()
        try invoke(longChip)
        try await settle()
        try expectLongChipAtItsStart()
        try invoke(longChip)
        try await settle()
        #expect(viewport.contains(try #require(longChip).frame))
    }

    @Test(arguments: [false, true], [0, 2])
    func laterChangesLeaveAnOpenedMessageInPlace(reduceMotion: Bool, chipsAbove: Int) async throws {
        defer { window.contentView = nil }
        model.reduceMotion = reduceMotion
        model.items = (0..<chipsAbove).map { item("Above \($0)") } + [item(longText)]
        try await settle()
        try invoke(longChip)
        try await settle()

        model.items.append(item("Below"))
        try await settle()
        try expectLongChipAtItsStart()

        model.maxHeight = 150
        try await settle()
        try expectLongChipAtItsStart()
    }

    @Test(arguments: [false, true], [0, 2])
    func aResizeLeavesAnOpenedMessageInPlace(reduceMotion: Bool, chipsAbove: Int) async throws {
        defer { window.contentView = nil }
        model.reduceMotion = reduceMotion
        model.items = (0..<chipsAbove).map { item("Above \($0)") } + [item(longText)]
        try await settle()
        try invoke(longChip)
        try await settle()

        model.maxHeight = 150
        try await settle()
        try expectLongChipAtItsStart()
    }

    @Test(arguments: [false, true], [0, 100, 200])
    func aMessageArrivingAsAnotherOpensLeavesItInPlace(reduceMotion: Bool, milliseconds: Int) async throws {
        defer { window.contentView = nil }
        model.reduceMotion = reduceMotion
        model.items = [item("One"), item("Two"), item(longText)]
        try await settle()
        try invoke(longChip)
        try await Task.sleep(for: .milliseconds(milliseconds))
        model.items.append(item("Below"))
        try await settle()
        try expectLongChipAtItsStart()

        model.maxHeight = 150
        try await settle()
        try expectLongChipAtItsStart()
    }

    // MARK: - Following the newest again

    @Test(arguments: [0, 1])
    func theNewestStaysInViewAfterAScrolledStackDrains(remaining: Int) async throws {
        defer { window.contentView = nil }
        model.items = (1...8).map { item("Message \($0)") }
        try await settle()
        try scrollToTop()
        try await settle()

        model.items = Array(model.items.prefix(remaining))
        try await settle()
        for number in 1...8 {
            model.items.append(item("Later \(number)"))
            try await settle()
        }
        try expectNewestInView()
    }

    @Test(arguments: [false, true], [0, 8])
    func theNewestStaysInViewAfterAMessageCloses(reduceMotion: Bool, chipsAbove: Int) async throws {
        defer { window.contentView = nil }
        model.reduceMotion = reduceMotion
        model.items = (0..<chipsAbove).map { item("Above \($0)") } + [item(longText)]
        try await settle()
        try invoke(longChip)
        try await settle()
        try invoke(longChip)
        try await settle()

        model.items += (1...8).map { item("Message \($0)") }
        try await settle()
        try expectNewestInView()
    }

    /// Nothing scrolls while the chips fit, so nothing reports the change.
    @Test(arguments: [false, true])
    func theNewestStaysInViewAfterAMessageOpensWithRoomToSpare(reduceMotion: Bool) async throws {
        defer { window.contentView = nil }
        model.reduceMotion = reduceMotion
        model.maxHeight = 500
        model.items = [item((1...8).map { "Line \($0)" }.joined(separator: "\n"))]
        try await settle()
        try invoke(longChip)
        try await settle()

        model.items += (1...12).map { item("Message \($0)") }
        try await settle()
        try expectNewestInView()
    }

    // MARK: - Showing the prompt the user just queued

    /// Clear of the fades, or from its start when the viewport is too short.
    private func expectInView(_ label: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let height = try #require(chips.first { $0.label == label }).frame.height
        let index = try #require(model.items.firstIndex { $0.control.label == label })
        let above = chips.prefix(index).map { $0.frame.height + Spacing.xs }.reduce(0, +)
        let visible = try #require(stackScrollView).documentVisibleRect
        let content = try #require(stackScrollView?.documentView).frame.height
        let fade = ScrollEdgeFade(
            hiddenAbove: visible.minY, hiddenBelow: content - visible.maxY, viewportHeight: visible.height
        )
        #expect(above >= visible.minY + fade.top - 1, sourceLocation: sourceLocation)
        if height <= visible.height - 2 * ScrollEdgeFade.height(inViewportOf: visible.height) {
            #expect(above + height <= visible.maxY - fade.bottom + 1, sourceLocation: sourceLocation)
        }
    }

    /// The user's prompts go first, so agents' messages end up below them.
    private func queue(_ text: String) {
        let index = model.items.firstIndex { $0.voice != .user } ?? model.items.endIndex
        model.items.insert(ownItem(text), at: index)
    }

    @Test(arguments: [false, true], [0, 2])
    func aQueuedPromptShowsAboveOverflowingMessages(reduceMotion: Bool, earlierPrompts: Int) async throws {
        defer { window.contentView = nil }
        model.reduceMotion = reduceMotion
        model.items = (0..<earlierPrompts).map { ownItem("Earlier \($0)") } + (1...8).map { item("Message \($0)") }
        try await settle()
        try expectScrolledToBottom()

        queue("Mine")
        try await settle()
        try expectInView("Mine")
        queue("Mine too")
        try await settle()
        try expectInView("Mine too")
    }

    @Test(arguments: [false, true], [1, 8])
    func anArrivingMessageLeavesTheQueuedPromptInView(reduceMotion: Bool, messages: Int) async throws {
        defer { window.contentView = nil }
        model.reduceMotion = reduceMotion
        model.items = (1...messages).map { item("Message \($0)") }
        try await settle()
        queue("Mine")
        try await settle()
        for number in 1...4 {
            model.items.append(item("Later \(number)"))
            try await settle()
            try expectInView("Mine")
        }
    }

    @Test func aResizeKeepsTheQueuedPromptInView() async throws {
        defer { window.contentView = nil }
        model.items = [ownItem("Earlier"), ownItem("Earlier too")] + (1...8).map { item("Message \($0)") }
        try await settle()
        queue("Mine")
        try await settle()
        for height in [150, 100, 260, 80, 200] as [CGFloat] {
            model.maxHeight = height
            try await settle()
            try expectInView("Mine")
        }
        window.setContentSize(CGSize(width: 260, height: 500))
        try await settle()
        try expectInView("Mine")
    }

    @Test func theListStaysWhereThePromptLeftIt() async throws {
        defer { window.contentView = nil }
        model.items = (1...8).map { item("Message \($0)") }
        try await settle()
        queue("Mine")
        try await settle()
        model.items.removeFirst()
        try await settle()
        #expect(try #require(stackScrollView).documentVisibleRect.minY < 1)
        model.items.append(item("Later"))
        try await settle()
        #expect(try #require(stackScrollView).documentVisibleRect.minY < 1)
    }

    @Test func scrollingAwayLetsGoOfTheQueuedPrompt() async throws {
        defer { window.contentView = nil }
        model.items = (1...8).map { item("Message \($0)") }
        try await settle()
        queue("Mine")
        try await settle()
        try scroll(to: 200)
        try await settle()
        model.items.append(item("Later"))
        try await settle()
        #expect(try #require(stackScrollView).documentVisibleRect.minY == 200)

        let document = try #require(stackScrollView?.documentView)
        try scroll(to: document.frame.height - maxHeight)
        try await settle()
        model.items.append(item("Last"))
        try await settle()
        try expectNewestInView()
    }

    /// Its ID changes as it goes from the queue into the running turn.
    @Test func aSentPromptStaysInView() async throws {
        defer { window.contentView = nil }
        model.items = [ownItem("Earlier"), ownItem("Earlier too")] + (1...8).map { item("Message \($0)") }
        try await settle()
        queue("Mine")
        try await settle()
        model.items[2] = ownItem("Mine")
        try await settle()
        model.items.append(item("Later"))
        try await settle()
        try expectInView("Mine")
    }

    @Test func aSentPromptLeavesTheListTheUserScrolled() async throws {
        defer { window.contentView = nil }
        model.items = [ownItem("Mine")] + (1...8).map { item("Message \($0)") }
        try await settle()
        try scroll(to: 100)
        try await settle()
        model.items[0] = ownItem("Mine")
        try await settle()
        #expect(try #require(stackScrollView).documentVisibleRect.minY == 100)
    }

    // MARK: - Fading at the edges

    /// The unfaded part of the viewport, and the edges that fade.
    private func expectFade(_ edges: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let entry = try #require(
            ControlRegistry.shared.entries(id: AccessibilityID.waitingMessagesFade).map(\.entry).first { $0.window === window }
        )
        let height = ScrollEdgeFade.height(inViewportOf: maxHeight)
        #expect(entry.value == edges, sourceLocation: sourceLocation)
        #expect(entry.frame.minY == viewport.minY + (edges.contains("top") ? height : 0), sourceLocation: sourceLocation)
        #expect(entry.frame.maxY == viewport.maxY - (edges.contains("bottom") ? height : 0), sourceLocation: sourceLocation)
    }

    @Test func onlyAnEdgeThatHidesChipsFades() async throws {
        defer { window.contentView = nil }
        model.items = [item("One")]
        try await settle()
        try expectFade("none")

        model.items = (1...8).map { item("Message \($0)") }
        try await settle()
        try expectFade("top")
        try scroll(to: 60)
        try await settle()
        try expectFade("top and bottom")
        try scroll(to: 0)
        try await settle()
        try expectFade("bottom")
    }

    @Test func aFadeGrowsWithWhatItsEdgeHides() {
        func fade(_ above: CGFloat, _ below: CGFloat, in height: CGFloat = 200) -> [CGFloat] {
            let fade = ScrollEdgeFade(hiddenAbove: above, hiddenBelow: below, viewportHeight: height)
            return [fade.top, fade.bottom]
        }
        #expect(fade(0, 0) == [0, 0])
        #expect(fade(5, 300) == [5, 24])
        #expect(fade(300, 5) == [24, 5])
        // Past the end while the scroll view bounces.
        #expect(fade(-30, 300) == [0, 24])
        // A short viewport keeps half of itself clear.
        #expect(fade(300, 300, in: 80) == [20, 20])
    }

    private func remove(_ label: String) throws -> ControlEntry {
        try #require(ControlRegistry.shared.entries(id: AccessibilityID.queuedMessageRemoveButton).map(\.entry).first {
            $0.window === window && $0.label == label
        })
    }

    // MARK: - A stack too short to scroll

    /// 324.8 is a cap between two pixels, which the scroll view rounds.
    private nonisolated static let caps: [CGFloat] = [100, 200, 324.8, 340]

    private func expectOnTheComposer(_ chip: ControlEntry?, sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(abs(try #require(chip).frame.maxY - (viewport.maxY - 8)) < 0.5, sourceLocation: sourceLocation)
    }

    @Test(arguments: caps) func aLoneChipSitsOnTheComposerAndTakesItsClicks(maxHeight: CGFloat) async throws {
        defer { window.contentView = nil }
        model.maxHeight = maxHeight
        model.items = [item("One")]
        try await settle()
        try expectOnTheComposer(chips.last)
        let chip = try #require(chips.last).frame
        let button = try remove("One").frame
        let stack = try #require(stackScrollView)
        for point in [CGPoint(x: chip.midX, y: chip.midY), CGPoint(x: button.midX, y: button.midY)] {
            #expect(scrollView(at: point) === stack)
        }
    }

    @Test(arguments: caps) func theChipThatRemainsStaysByTheComposer(maxHeight: CGFloat) async throws {
        defer { window.contentView = nil }
        model.maxHeight = maxHeight
        let (one, two) = (item("One"), item("Two"))
        model.items = [one, two]
        try await settle()
        try expectOnTheComposer(chips.last)

        model.items = [one]
        var bottom = try #require(chips.first).frame.maxY
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(16))
            let next = try #require(chips.first { $0.label == "One" }).frame.maxY
            #expect(next >= bottom - 0.5 && next <= viewport.maxY - 7.5)
            bottom = next
        }
        try expectOnTheComposer(chips.last)

        model.items = [one, two]
        try await settle()
        model.items = [two]
        for _ in 0..<20 {
            try expectOnTheComposer(chips.first { $0.label == "Two" })
            try await Task.sleep(for: .milliseconds(16))
        }
    }

    @Test(arguments: [324.8, 340] as [CGFloat]) func aChipOpensUpwards(maxHeight: CGFloat) async throws {
        defer { window.contentView = nil }
        model.maxHeight = maxHeight
        model.items = [item((1...8).map { "Line \($0)" }.joined(separator: "\n"))]
        try await settle()
        let closed = try #require(longChip).frame
        for opens in [true, false] {
            try invoke(longChip)
            for _ in 0..<20 {
                try expectOnTheComposer(longChip)
                try await Task.sleep(for: .milliseconds(16))
            }
            let top = try #require(longChip).frame.minY
            #expect(opens ? top < closed.minY - 20 : abs(top - closed.minY) < 0.5)
        }
    }

    @Test func theChatKeepsItsClicksAroundTheChips() async throws {
        defer { window.contentView = nil }
        model.items = [item("One")]
        try await settle()
        let chip = try #require(chips.first).frame
        let stack = try #require(stackScrollView)
        #expect(scrollView(at: CGPoint(x: chip.midX, y: chip.midY)) === stack)
        for point in [CGPoint(x: chip.maxX + 20, y: chip.midY), CGPoint(x: chip.midX, y: chip.minY - 20)] {
            let hit = try #require(scrollView(at: point))
            #expect(hit !== stack)
        }
        model.items = []
        try await settle()
        #expect(try #require(scrollView(at: CGPoint(x: chip.midX, y: chip.midY))) !== stack)
    }

    /// Each chip takes only its own room, whatever the width of the others.
    @Test func theChatKeepsItsClicksBesideEachChip() async throws {
        defer { window.contentView = nil }
        window.setContentSize(CGSize(width: 900, height: 600))
        model.items = [item("One"), ownItem("Mine"), item("A message about twice as wide")]
        try await settle()
        let stack = try #require(stackScrollView)
        let (agent, own) = (chips[0].frame, chips[1].frame)
        for frame in chips.map(\.frame) {
            #expect(scrollView(at: CGPoint(x: frame.midX, y: frame.midY)) === stack)
        }
        for point in [
            CGPoint(x: agent.maxX + 20, y: agent.midY), CGPoint(x: own.midX, y: agent.midY),
            CGPoint(x: own.minX - 20, y: own.midY), CGPoint(x: own.maxX + 20, y: own.midY), CGPoint(x: agent.midX, y: own.midY)
        ] {
            #expect(try #require(scrollView(at: point)) !== stack)
        }
    }

    @Test func aScrolledStackTakesClicksWhereItsChipsShow() async throws {
        defer { window.contentView = nil }
        model.items = (1...8).map { item("Message \($0)") } + [ownItem("Mine")]
        try await settle()
        let newest = try #require(chips.last).frame
        try scrollToTop()
        try await settle()
        let stack = try #require(stackScrollView)
        #expect(scrollView(at: CGPoint(x: newest.midX, y: newest.midY)) !== stack)
        let first = try #require(chips.first).frame
        #expect(scrollView(at: CGPoint(x: first.midX, y: first.midY)) === stack)
    }

    // MARK: - Which edge a chip takes

    /// The user's own end where the composer does, inside the wider column.
    @Test(arguments: [400.0, 900.0])
    func onlyTheUsersOwnChipsTrail(width: CGFloat) async throws {
        defer { window.contentView = nil }
        window.setContentSize(CGSize(width: width, height: 600))
        model.items = [item("From an agent"), ownItem("Mine")]
        try await settle()
        let panelWidth = Snapshot.fixedTheme(.light).dimensions.composerPanelWidth
        #expect(try #require(chips.first).frame.minX == 0)
        #expect(try #require(chips.last).frame.maxX == width - max(0, width - panelWidth) / 2)
    }
}
