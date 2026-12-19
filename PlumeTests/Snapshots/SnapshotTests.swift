import AppKit
import SwiftUI
import Testing
@testable import Plume

/// The snapshot helper itself: it renders the same pixels twice, pins the
/// scale and appearance, and its default tolerance still catches a small
/// glyph moving by one point.
@MainActor
struct SnapshotTests {
    private func glyph(offset: CGFloat) -> some View {
        Image(systemName: "circle.fill")
            .font(.system(size: 10))
            .offset(x: offset)
            .frame(width: 200, height: 40)
    }

    private func pixels(_ view: some View, _ appearance: SnapshotAppearance = .light) throws -> RGBAImage {
        let image = try #require(Snapshot.render(view, width: nil, appearance: appearance))
        return try #require(RGBAImage(image))
    }

    @Test func renderingIsRepeatable() throws {
        let first = try pixels(glyph(offset: 0))
        let second = try pixels(glyph(offset: 0))
        #expect(first.compare(to: second, perChannel: 0)?.differing == 0)
    }

    @Test func rendersAtTwiceThePointSize() throws {
        let image = try pixels(glyph(offset: 0))
        #expect(image.width == 400)
        #expect(image.height == 80)
    }

    @Test func aOnePointShiftExceedsTheDefaultTolerance() throws {
        let still = try pixels(glyph(offset: 0))
        let moved = try pixels(glyph(offset: 1))
        let differing = try #require(still.compare(to: moved, perChannel: SnapshotTolerance.default.perChannel)?.differing)
        let allowed = Double(still.width * still.height) * SnapshotTolerance.default.fraction
        #expect(Double(differing) > allowed, "\(differing) px differ, \(allowed) allowed")
    }

    @Test func appearanceIsPinnedNotInherited() throws {
        let label = Text("Plume").foregroundStyle(.primary).padding(4)
        let light = try pixels(label, .light)
        let dark = try pixels(label, .dark)
        #expect(light.pixels[0..<4] == [255, 255, 255, 255])
        #expect(dark.pixels[0] < 64)
        #expect((light.compare(to: dark, perChannel: 0)?.differing ?? 0) > 0)
    }

    @Test func theThemeComesFromTheBundleNotTheSystemAccent() throws {
        _ = try #require(Snapshot.themeDefinitions)
        let accent = SidebarTint.extended(.blueberry, bright: false)
        let unbundled = Palette(colorScheme: .light, definitions: nil, accent: accent).selection
        #expect(unbundled == .accentColor, "without definitions the accent falls back to the system's")
        #expect(Snapshot.fixedTheme(.light).colors.selection != unbundled)
    }

    @Test func theHostedPathRendersAtTwiceThePointSize() throws {
        let (host, size) = Snapshot.hostingView(Color.red.frame(height: 30), width: 120, appearance: .light)
        let rendered = try #require(Snapshot.render(host, size: size, appearance: .light))
        let image = try #require(RGBAImage(rendered))
        #expect(image.width == 240)
        #expect(image.height == 60)
        let center = (image.height / 2 * image.width + image.width / 2) * 4
        #expect(image.pixels[center] > 200 && image.pixels[center + 1] < 60, "the hosted SwiftUI content drew")
    }
}
