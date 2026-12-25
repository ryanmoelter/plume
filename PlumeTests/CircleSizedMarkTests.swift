import SwiftUI
import Testing
@testable import Plume

/// The circular logos and Linear's progress pie draw the diameter of a circle
/// SF Symbol, whatever the font and image scale.
@MainActor
struct CircleSizedMarkTests {
    nonisolated struct Look: Sendable, CustomTestStringConvertible {
        let pointSize: CGFloat
        let scale: Image.Scale

        var testDescription: String { "\(pointSize) pt \(scale)" }
    }

    private static let sampling: CGFloat = 16

    /// The width of what `view` draws, from its opaque pixels.
    private func inkWidth(_ view: some View, _ look: Look) throws -> CGFloat {
        let renderer = ImageRenderer(
            content: view.font(.system(size: look.pointSize)).imageScale(look.scale).padding(2)
        )
        renderer.scale = Self.sampling
        let image = try #require(renderer.cgImage)
        var alpha = [UInt8](repeating: 0, count: image.width * image.height)
        let context = try #require(CGContext(
            data: &alpha, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let columns = alpha.indices.filter { alpha[$0] > 127 }.map { $0 % image.width }
        let first = try #require(columns.min())
        let last = try #require(columns.max())
        return CGFloat(last - first + 1) / Self.sampling
    }

    @Test(arguments: [
        Look(pointSize: 10, scale: .small), Look(pointSize: 10, scale: .medium),
        Look(pointSize: 13, scale: .small), Look(pointSize: 13, scale: .medium),
    ])
    func circularMarksMatchACircleSymbol(_ look: Look) throws {
        let circle = try inkWidth(Image(systemName: "circle"), look)
        let filled = try inkWidth(Image(systemName: "checkmark.circle.fill"), look)
        #expect(circle == filled)
        #expect(abs(try inkWidth(LinearLogo(), look) - circle) < 0.25)
        #expect(abs(try inkWidth(ForgeMarkCell(forge: .github), look) - circle) < 0.25)
        #expect(abs(try inkWidth(LinearProgressGlyph(progress: .half), look) - circle) < 0.25)
    }

    @Test func marksShrinkWithTheImageScale() throws {
        let small = try inkWidth(LinearLogo(), Look(pointSize: 13, scale: .small))
        let medium = try inkWidth(LinearLogo(), Look(pointSize: 13, scale: .medium))
        #expect(small < medium * 0.85)
    }
}
