import AppKit
import SwiftUI
import Testing
@testable import Plume

/// The chips above the composer take only the height they need, up to a cap.
/// A long message is cut off until its chip is invoked. The stack's height,
/// which sets the chat's bottom inset, changes once per change of the chips.
@MainActor
struct QueuedMessageStackTests {
    @Observable
    final class Model {
        var items: [QueuedMessageItem] = []
        @ObservationIgnored var heights: [CGFloat] = []
    }

    private struct Root: View {
        let model: Model
        let maxHeight: CGFloat

        var body: some View {
            Color.clear.overlay(alignment: .bottom) {
                QueuedMessageStack(items: model.items, maxHeight: maxHeight, bottomSpacing: 8)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.heights.append($0) }
            }
            .environment(\.theme, Snapshot.fixedTheme(.light))
        }
    }

    private let model = Model()
    private let window: NSWindow
    private let maxHeight: CGFloat = 200

    init() {
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 500, height: 600), styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: Root(model: model, maxHeight: maxHeight))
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

    private var toggle: (() -> Void)? {
        ControlRegistry.shared.entries(id: AccessibilityID.waitingAgentMessage)
            .first { $0.entry.window === window }?.entry.invoke
    }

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
        let lines = (1...40).map { "Line \($0)" }.joined(separator: "\n")

        let short = try #require(try await heights { model.items = [item("One line")] }.last)
        #expect(toggle == nil)
        let collapsed = try #require(try await heights { model.items = [item(lines)] }.last)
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
}
