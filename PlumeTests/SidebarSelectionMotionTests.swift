import Foundation
import Testing
@testable import Plume

/// The wash host's plan for a target change: a layout change or first target
/// snaps, a new selection animates by style, and a selected row the lazy list
/// unloads hides at once rather than fading.
struct SidebarSelectionMotionTests {
    private let rowA = SidebarWashID(row: UUID())
    private let rowB = SidebarWashID(row: UUID())

    private func plan(
        shown: SidebarWashID?,
        isShown: Bool = true,
        isFirst: Bool = false,
        target: SidebarWashID?,
        selectionPresent: Bool = true,
        oldIsVisible: Bool = true,
        style: SidebarSelectionStyle = .slide,
        reducesMotion: Bool = false
    ) -> SidebarWashChange {
        SidebarWashChange.plan(
            shown: shown, isShown: isShown, isFirst: isFirst, target: target,
            selectionPresent: selectionPresent, oldIsVisible: oldIsVisible,
            style: style, reducesMotion: reducesMotion
        )
    }

    @Test func firstTargetSnaps() {
        #expect(plan(shown: nil, isShown: false, isFirst: true, target: rowA) == .snap)
    }

    @Test func sameTargetFollowsLayout() {
        #expect(plan(shown: rowA, target: rowA) == .snap)
    }

    @Test func slideMovesBetweenRows() {
        #expect(plan(shown: rowA, target: rowB) == .move(slides: true))
    }

    @Test func slideFromOffScreenCrossfades() {
        #expect(plan(shown: rowA, target: rowB, oldIsVisible: false) == .move(slides: false))
    }

    @Test func reduceMotionNeverSlides() {
        #expect(plan(shown: rowA, target: rowB, reducesMotion: true) == .move(slides: false))
        var group = rowA
        group.group = 3
        #expect(plan(shown: rowA, target: group, style: .hybrid, reducesMotion: true) == .move(slides: false))
    }

    @Test func hybridSlidesOnlyWithinARow() {
        var group = rowA
        group.group = 3
        #expect(plan(shown: rowA, target: group, style: .hybrid) == .move(slides: true))
        #expect(plan(shown: rowA, target: rowB, style: .hybrid) == .move(slides: false))
    }

    @Test func crossfadeAndSettleNeverSlide() {
        var group = rowA
        group.group = 3
        for style in [SidebarSelectionStyle.crossfade, .settle] {
            #expect(plan(shown: rowA, target: group, style: style) == .move(slides: false))
        }
    }

    @Test func selectionLeavingTheContainerFades() {
        #expect(plan(shown: rowA, target: nil, selectionPresent: false) == .disappear)
    }

    @Test func unloadedSelectedRowHidesAndComesBackWithoutAFade() {
        #expect(plan(shown: rowA, target: nil, selectionPresent: true) == .hide)
        #expect(plan(shown: rowA, isShown: false, target: rowA) == .snap)
    }

    @Test func newSelectionAfterNoneFadesIn() {
        #expect(plan(shown: nil, isShown: false, target: rowB) == .appear)
        #expect(plan(shown: rowA, isShown: false, target: rowB) == .appear)
    }

    @Test func nothingShownAndNoTargetDoesNothing() {
        #expect(plan(shown: nil, isShown: false, target: nil, selectionPresent: false) == .none)
    }
}
