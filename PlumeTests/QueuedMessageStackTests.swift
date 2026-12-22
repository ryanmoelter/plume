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
            .environment(\.theme, Snapshot.fixedTheme(.light))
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

    @Test func aResizeLeavesAStackTheUserScrolledUp() async throws {
        defer { window.contentView = nil }
        model.items = (1...8).map { item("Message \($0)") }
        try await settle()
        let scrollView = try #require(stackScrollView)
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        try await settle()
        #expect(try #require(chips.first).frame.minY == viewport.minY)

        model.maxHeight = 150
        try await settle()
        #expect(try #require(chips.first).frame.minY == viewport.minY)
    }

    @Test func anOpenedMessageShowsFromItsStart() async throws {
        defer { window.contentView = nil }
        model.items = [item("One"), item("Two"), item(longText)]
        try await settle()
        try invoke(chips.last)
        try await settle()
        #expect((0...6).contains(try #require(chips.last).frame.minY - viewport.minY))

        try invoke(chips.last)
        try await settle()
        #expect(try #require(chips.last).frame.maxY == viewport.maxY - 8)
    }

    @Test func aClosedMessageStaysInViewAboveOthers() async throws {
        defer { window.contentView = nil }
        model.items = [item(longText)] + (1...8).map { item("Message \($0)") }
        try await settle()
        let long = { [self] in chips.first { $0.label?.hasPrefix("Line 1") == true } }
        try invoke(long())
        try await settle()
        try invoke(long())
        try await settle()
        #expect(viewport.contains(try #require(long()).frame))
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
