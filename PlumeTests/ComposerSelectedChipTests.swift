import AppKit
import SwiftUI
import Testing
@testable import Plume

/// A chip the selection covers still shows its icon, title and wash, and the
/// selection with them. An inactive app paints an opaque selection.
@MainActor
struct ComposerSelectedChipTests {
    private typealias Harness = ComposerField.Harness

    private static let link = "https://github.com/o/r/pull/7"
    private static let text = "See \(link) and\n\(link) then plain"

    private func harness(dark: Bool = false) async throws -> Harness {
        let harness = try await Harness(Self.text, resolver: ComposerReferenceResolver(tabID: UUID(), directory: nil), windowKind: .key)
        harness.window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        harness.host.chipTransition.finish()
        try #require(harness.view.visibleReferenceChips.count == 2)
        return harness
    }

    private func render(_ harness: Harness) throws -> NSBitmapImageRep {
        let view = harness.view
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    private func colors(_ rep: NSBitmapImageRep, in rect: CGRect, of view: NSView) -> [NSColor] {
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        return (Int(rect.minY * scale)..<Int(rect.maxY * scale)).flatMap { y in
            (Int(rect.minX * scale)..<Int(rect.maxX * scale)).compactMap { rep.colorAt(x: $0, y: y)?.usingColorSpace(.deviceRGB) }
        }
    }

    private func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
        max(
            abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent),
            abs(a.blueComponent - b.blueComponent), abs(a.alphaComponent - b.alphaComponent)
        )
    }

    private enum Covered: CaseIterable { case oneChip, bothChips, chipAndText }

    @Test(arguments: Covered.allCases, [false, true])
    private func aSelectedChipShowsOnTheSelection(_ covered: Covered, isDark: Bool) async throws {
        let harness = try await harness(dark: isDark)
        defer { harness.close() }
        let view = harness.view
        let first = view.referenceChips[0].range
        let length = (Self.text as NSString).length
        let selection = switch covered {
        case .oneChip: first
        case .bothChips: NSRange(location: 0, length: length)
        case .chipAndText: NSRange(location: 0, length: NSMaxRange(first) + 3)
        }
        let unselected = try render(harness)

        view.setSelectedRange(selection)

        let selected = try render(harness)
        for chip in view.visibleReferenceChips {
            let isCovered = NSIntersectionRange(chip.range, selection).length > 0
            let rect = try #require(chip.rects.first)
            let was = colors(unselected, in: rect, of: view)
            let now = colors(selected, in: rect, of: view)
            guard isCovered else {
                #expect(zip(was, now).allSatisfy { distance($0, $1) < 0.01 })
                continue
            }
            for part in [chip.iconRect, CGRect(x: chip.iconRect.maxX + 6, y: rect.minY, width: 60, height: rect.height)] {
                let colors = colors(selected, in: part, of: view)
                let wash = try #require(colors.first)
                #expect(colors.contains { distance($0, wash) > 0.15 })
            }
            let gap = CGRect(x: chip.iconRect.maxX + 1, y: rect.midY, width: 1, height: 1)
            let wash = try #require(colors(selected, in: gap, of: view).first)
            let unselectedWash = try #require(colors(unselected, in: gap, of: view).first)
            #expect(distance(wash, unselectedWash) > 0.05)
            let plain = try #require(view.subviews.first?.subviews.first?.layer?.backgroundColor.flatMap { NSColor(cgColor: $0) }?.usingColorSpace(.deviceRGB))
            #expect(distance(wash, plain) > 0.03)
        }
    }

    @Test func aChipLooksAsItDidOnceTheSelectionGoes() async throws {
        let harness = try await harness()
        defer { harness.close() }
        let view = harness.view
        let end = NSRange(location: (Self.text as NSString).length, length: 0)
        view.setSelectedRange(end)
        let before = try render(harness)

        view.setSelectedRange(NSRange(location: 0, length: end.location))
        _ = try render(harness)
        view.setSelectedRange(end)

        let after = try render(harness)
        #expect(zip(colors(before, in: view.bounds, of: view), colors(after, in: view.bounds, of: view)).allSatisfy { distance($0, $1) < 0.01 })
        #expect(view.textLayoutManager != nil)
    }
}
