import SwiftUI
import Testing
@testable import Plume

struct PaletteWheelLayoutTests {
    private let extended = PaletteWheelLayout.extended
    private let sixteen = PaletteWheelLayout.sixteenSlots

    private func slots(_ layout: PaletteWheelLayout, _ ring: PaletteWheelLayout.Ring) -> [Int] {
        layout.pieces.filter { $0.ring == ring }.map { piece in
            guard case .palette(let slot) = piece.tint else { return -1 }
            return slot
        }
    }

    private func area(_ piece: PaletteWheelLayout.Piece) -> Double {
        let step = 0.5
        let bounds = piece.outline.boundingRect
        return stride(from: bounds.minX, to: bounds.maxX, by: step).reduce(0.0) { total, x in
            total + stride(from: bounds.minY, to: bounds.maxY, by: step).reduce(0.0) { column, y in
                column + (piece.outline.contains(CGPoint(x: x, y: y)) ? step * step : 0)
            }
        }
    }

    @Test func theSixteenSlotWheelRunsInHueOrder() {
        #expect(slots(sixteen, .slice) == [1, 3, 2, 6, 4, 5])
        #expect(slots(sixteen, .crust) == [9, 11, 10, 14, 12, 13])
        #expect(slots(sixteen, .center) == [0, 8, 7, 15])
    }

    @Test func theExtendedWheelOffersEveryPaletteColorOnce() {
        let slots = (0...15).map { SidebarTint.palette(slot: $0) }
        let hues = ExtendedHue.allCases.flatMap { [SidebarTint.extended($0, bright: false), .extended($0, bright: true)] }
        #expect(extended.pieces.count == 28)
        #expect(Set(extended.pieces.map(\.tint)) == Set(slots + hues))
    }

    @Test func theFirstHueIsAtTheTopAndTheRestRunClockwise() throws {
        let red = try #require(extended.piece(for: .palette(slot: 1)))
        let yellow = try #require(extended.piece(for: .palette(slot: 3)))
        let center = PaletteWheelLayout.diameter / 2
        #expect(abs(red.middle.x - center) < 0.01)
        #expect(red.middle.y < center)
        #expect(yellow.middle.x > center)
    }

    /// An 18 pt circle covers 254 square points.
    @Test func everyExtendedTargetIsAboutAsLargeAsACompactSwatch() {
        for piece in extended.pieces {
            let area = area(piece)
            #expect(area > 240 && area < 315, "\(piece.tint) covers \(area)")
        }
    }

    @Test(arguments: [true, false])
    func eachPieceIsHitAcrossItsInnerSquareAndNowhereElse(isExtended: Bool) {
        let layout = PaletteWheelLayout.layout(extended: isExtended)
        for piece in layout.pieces {
            let half = piece.innerSquare / 2
            for (dx, dy) in [(0, 0), (-half, -half), (half, -half), (-half, half), (half, half)] as [(CGFloat, CGFloat)] {
                let point = CGPoint(x: piece.middle.x + dx, y: piece.middle.y + dy)
                #expect(layout.pieces.filter { $0.outline.contains(point) }.map(\.tint) == [piece.tint])
                #expect(layout.piece(at: point, hovered: nil)?.tint == piece.tint)
            }
        }
    }

    @Test func gapsAndCornersHitNothing() {
        let center = PaletteWheelLayout.diameter / 2
        #expect(extended.piece(at: CGPoint(x: center, y: center), hovered: nil) == nil)
        #expect(extended.piece(at: CGPoint(x: center, y: center - 45.5), hovered: nil) == nil)
        #expect(extended.piece(at: CGPoint(x: 1, y: 1), hovered: nil) == nil)
    }

    @Test func theHoveredPieceKeepsThePointerAtItsGrownSize() {
        let red = SidebarTint.palette(slot: 1)
        let brightRed = SidebarTint.palette(slot: 9)
        let center = PaletteWheelLayout.diameter / 2
        let gap = CGPoint(x: center, y: center - 45.5)
        #expect(extended.piece(at: gap, hovered: red)?.tint == red)
        let crust = CGPoint(x: center, y: center - 52)
        #expect(extended.piece(at: crust, hovered: red)?.tint == brightRed)
    }

    @Test func leftAndRightWrapAroundARing() {
        let red = SidebarTint.palette(slot: 1)
        let eggplant = SidebarTint.extended(.eggplant, bright: false)
        #expect(extended.tint(.counterclockwise, from: red) { _ in true } == eggplant)
        #expect(extended.tint(.clockwise, from: eggplant) { _ in true } == red)
        #expect(extended.tint(.clockwise, from: .palette(slot: 15)) { _ in true } == .palette(slot: 0))
    }

    @Test func upAndDownKeepTheHueBetweenSliceAndCrust() {
        for hue in PaletteHue.wheel {
            let (regular, bright) = (SidebarTint.wheel(hue, bright: false), SidebarTint.wheel(hue, bright: true))
            #expect(extended.tint(.outward, from: regular) { _ in true } == bright)
            #expect(extended.tint(.inward, from: bright) { _ in true } == regular)
            #expect(extended.tint(.outward, from: bright) { _ in true } == bright)
        }
    }

    @Test func theCenterIsReachedAndLeftByTheNearestAngle() {
        // Tangerine points up and right, toward Black's wedge.
        #expect(extended.tint(.inward, from: .palette(slot: 3)) { _ in true } == .palette(slot: 0))
        // Black's wedge sits midway between two slices, and the first wins.
        #expect(extended.tint(.outward, from: .palette(slot: 0)) { _ in true } == .extended(.peach, bright: false))
        #expect(extended.tint(.inward, from: .palette(slot: 0)) { _ in true } == .palette(slot: 0))
    }

    @Test func movesSkipColorsTheThemeLacks() {
        let red = SidebarTint.palette(slot: 1)
        let peach = SidebarTint.extended(.peach, bright: false)
        #expect(extended.tint(.clockwise, from: red) { $0 != peach } == .palette(slot: 3))
        #expect(extended.tint(.clockwise, from: red) { $0 == red } == red)
    }
}
