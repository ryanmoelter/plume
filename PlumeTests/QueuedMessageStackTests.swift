import AppKit
import SwiftUI
import Testing
@testable import Plume

/// The chips above the composer take only the height they need, up to a cap.
/// A long message is cut off until its chip is invoked. The stack's height,
/// which sets the chat's bottom inset, changes once per change of the chips.
/// The newest chip stays in view until the user scrolls away from it.
@MainActor
struct QueuedMessageStackTests {
    @Observable
    final class Model {
        var items: [QueuedMessageItem] = []
        var maxHeight: CGFloat = 200
        var reduceMotion = false
        /// Sets the cap from the chat's measured height, as the chat tab does.
        @ObservationIgnored var capFollowsWindow = false
        @ObservationIgnored var heights: [CGFloat] = []
    }

    private struct Root: View {
        let model: Model

        var body: some View {
            // Stands for the chat behind the chips.
            ScrollView { Color.gray.frame(height: 2000) }.overlay(alignment: .bottom) {
                QueuedMessageStack(items: model.items, maxHeight: model.maxHeight, bottomSpacing: 8)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.heights.append($0) }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                guard model.capFollowsWindow, let cap = QueuedMessageStack.maxHeight(inChatOfHeight: height) else { return }
                model.maxHeight = cap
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

    private func settle() async throws {
        for _ in 0..<10 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
        }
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
        return CGRect(x: 0, y: bounds.maxY - maxHeight, width: bounds.width, height: maxHeight)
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
        return window.contentView.map(find)?.first { $0.frame.height == maxHeight }
    }

    private func scrollToTop() throws {
        let scrollView = try #require(stackScrollView)
        scrollView.contentView.scroll(to: .zero)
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
        let scrollView = try #require(stackScrollView)
        let document = try #require(scrollView.documentView)
        #expect(abs(scrollView.documentVisibleRect.maxY - document.frame.height) < 1, sourceLocation: sourceLocation)
    }

    private func expectLongChipAtItsStart(sourceLocation: SourceLocation = #_sourceLocation) throws {
        let chip = try #require(longChip)
        #expect((0...6).contains(chip.frame.minY - viewport.minY), sourceLocation: sourceLocation)
        let above = chips.prefix { $0.label != chip.label }.map { $0.frame.height + 6 }.reduce(0, +)
        let offset = try #require(stackScrollView).documentVisibleRect.minY
        #expect((0...6).contains(above - offset), sourceLocation: sourceLocation)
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
        #expect(try #require(chips.last).frame.maxY == viewport.maxY - 8)

        model.maxHeight = 120
        try await settle()
        #expect(try #require(chips.last).frame.maxY == viewport.maxY - 8)

        window.setContentSize(CGSize(width: 260, height: 500))
        try await settle()
        #expect(try #require(chips.last).frame.maxY == viewport.maxY - 8)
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

        for step in 1...steps {
            let progress = CGFloat(step) / CGFloat(steps)
            window.setContentSize(CGSize(width: 900 - 600 * progress, height: 700 - 380 * progress))
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(16))
        }
        try await settle()
        try expectNewestInView()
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

    @Test func theChatKeepsItsClicksAroundTheChips() async throws {
        defer { window.contentView = nil }
        model.items = [item("One")]
        try await settle()
        let chip = try #require(chips.first).frame
        let stack = try #require(stackScrollView)
        #expect(scrollView(at: CGPoint(x: chip.midX, y: chip.midY)) === stack)
        for point in [CGPoint(x: chip.minX - 20, y: chip.midY), CGPoint(x: chip.midX, y: chip.minY - 20)] {
            let hit = try #require(scrollView(at: point))
            #expect(hit !== stack)
        }
        model.items = []
        try await settle()
        #expect(try #require(scrollView(at: CGPoint(x: chip.midX, y: chip.midY))) !== stack)
    }
}
