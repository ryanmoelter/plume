import AppKit
import SwiftUI
import Testing
@testable import Plume

/// Hosts the wheel away from its window's origin and moves the synthetic
/// pointer over a few pieces: only the piece under the pointer is hovered.
@MainActor
@Suite(.serialized)
struct PaletteWheelHoverTests {
    @Test(arguments: [(true, 1.0), (true, 22.0 / 18), (false, 1.0)])
    func thePieceUnderThePointerIsHovered(extended: Bool, scale: Double) async throws {
        let id = "wheel-hover-probe"
        let host = NSHostingView(rootView:
            PaletteWheel(
                color: { _ in .red }, ringColor: .black, selection: nil, extended: extended,
                scale: scale, plumeID: id, plumeLabel: "Probe", onSelect: { _ in }
            )
            .padding(EdgeInsets(top: 70, leading: 130, bottom: 20, trailing: 20))
        )
        host.frame = CGRect(x: 0, y: 0, width: 320, height: 260)
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // Never ordered front, so the real pointer can't hover it.
        window.contentView = host
        defer { window.close() }

        func entries() -> [ControlEntry] {
            ControlRegistry.shared.entries(id: id, windowNumber: window.windowNumber).map(\.entry)
        }
        func settle(until ready: () -> Bool) async throws {
            for _ in 0..<200 where !ready() {
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        let count = PaletteWheelLayout.layout(extended: extended).pieces.count
        try await settle {
            entries().filter { $0.frame.width > 0 }.count == count
                && HoverRegistry.shared.all.contains { $0.window === window && $0.frame.width > 0 }
        }
        try #require(entries().count == count)

        for (index, entry) in entries().enumerated() where index.isMultiple(of: 6) {
            let label = try #require(entry.label)
            // Read again on every turn, because layout can still be settling.
            func center() -> CGPoint? {
                entries().first { $0.label == label }.map { CGPoint(x: $0.frame.midX, y: $0.frame.midY) }
            }
            func hovered() -> [String?] { entries().filter { $0.currentValue == "hovered" }.map(\.label) }
            // Tests running in parallel share the synthetic pointer and can move it away.
            try await settle {
                guard let point = center() else { return false }
                HoverRegistry.shared.pointerMoved(to: point, in: window)
                return hovered() == [label]
            }
            try #require(hovered() == [label])
        }

        HoverRegistry.shared.pointerLeft(window)
        try await settle { entries().allSatisfy { $0.currentValue == nil } }
        #expect(entries().allSatisfy { $0.currentValue == nil })
    }
}
