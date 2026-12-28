import AppKit
import SwiftUI
import Testing
@testable import Plume

/// Where the icon name field and its suggestion list draw: the current icon
/// sits over the suggested ones, and the typed text over the suggested names.
@MainActor
struct SymbolFieldAlignmentTests {
    private let scale: CGFloat = 2

    /// An ordinary name, a narrow one, and one as wide as the icon column.
    @Test(arguments: ["star", "exclamationmark", "person.3.sequence.fill"])
    func iconsAndNamesLineUp(_ name: String) async throws {
        let label = "alignment \(name)"
        let picker = SidebarIconPicker(
            iconName: .constant(nil), tint: nil, weight: .regular, plumeLabel: label, isLive: { false }
        )
        .padding(14)
        .frame(width: 290, height: 360, alignment: .top)
        .background(.white)
        .environment(\.theme, Snapshot.fixedTheme(.light))
        .environment(\.colorScheme, .light)
        .transaction { $0.disablesAnimations = true }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 290, height: 360),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: picker)
        window.contentView = view
        defer { window.close() }

        func entries(_ id: String) -> [ControlEntry] {
            view.layoutSubtreeIfNeeded()
            return ControlRegistry.shared.entries(id: id, windowNumber: window.windowNumber)
                .map(\.entry).filter { $0.label?.hasPrefix(label) == true }
        }
        func settled(_ isReady: () -> Bool) async throws {
            for _ in 0..<200 where !isReady() { try await Task.sleep(for: .milliseconds(20)) }
            try #require(isReady())
        }

        try await settled { !entries(AccessibilityID.sidebarIconNameField).isEmpty }
        let type = try #require(entries(AccessibilityID.sidebarIconNameField).first?.setValue)
        type(name)
        try await settled { !entries(AccessibilityID.sidebarIconSuggestionRow).isEmpty }

        let field = try #require(entries(AccessibilityID.sidebarIconNameField).first?.frame)
        let row = try #require(entries(AccessibilityID.sidebarIconSuggestionRow).first)
        #expect(row.label == "\(label) \(name)")

        let iconColumn = (row.frame.minX - 3)...(row.frame.minX + SymbolFieldMetrics.iconWidth + 3)
        var bitmap = try render(view, to: row.frame.maxY)
        try await settled {
            bitmap = (try? render(view, to: row.frame.maxY)) ?? bitmap
            return ink(in: bitmap, x: iconColumn, y: row.frame.midY) != nil
        }
        let currentIcon = try #require(ink(in: bitmap, x: iconColumn, y: field.midY))
        let suggestedIcon = try #require(ink(in: bitmap, x: iconColumn, y: row.frame.midY))
        #expect(abs(middle(currentIcon) - middle(suggestedIcon)) <= 0.5, "\(currentIcon) \(suggestedIcon)")

        let typed = try #require(ink(in: bitmap, x: (field.minX + 3)...(field.maxX - 12), y: field.midY))
        let suggested = try #require(ink(in: bitmap, x: (field.minX + 3)...(field.maxX - 12), y: row.frame.midY))
        #expect(abs(typed.lowerBound - suggested.lowerBound) <= 0.5, "\(typed) \(suggested)")
    }

    /// Draws from the top to `maxY`. The whole list takes over a second.
    private func render(_ view: NSView, to maxY: CGFloat) throws -> NSBitmapImageRep {
        let rect = NSRect(x: 0, y: 0, width: view.bounds.width, height: maxY.rounded(.up))
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(rect.width * scale), pixelsHigh: Int(rect.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        bitmap.size = rect.size
        view.cacheDisplay(in: rect, to: bitmap)
        return bitmap
    }

    private func middle(_ range: ClosedRange<CGFloat>) -> CGFloat {
        (range.lowerBound + range.upperBound) / 2
    }

    /// The horizontal span, in points, of what is drawn in a strip around `y`,
    /// against the color at the strip's left end.
    private func ink(in bitmap: NSBitmapImageRep, x: ClosedRange<CGFloat>, y: CGFloat) -> ClosedRange<CGFloat>? {
        let columns = Int(x.lowerBound * scale)...Int(x.upperBound * scale)
        let rows = Int((y - 6) * scale)...Int((y + 6) * scale)
        guard let pixels = bitmap.bitmapData else { return nil }
        func brightness(_ column: Int, _ row: Int) -> CGFloat {
            let pixel = pixels + row * bitmap.bytesPerRow + column * bitmap.samplesPerPixel
            return CGFloat(max(pixel[0], pixel[1], pixel[2])) / 255
        }
        let background = brightness(columns.lowerBound, rows.lowerBound)
        let inked = columns.filter { column in rows.contains { abs(brightness(column, $0) - background) > 0.25 } }
        guard let first = inked.first, let last = inked.last else { return nil }
        return CGFloat(first) / scale...CGFloat(last + 1) / scale
    }
}
