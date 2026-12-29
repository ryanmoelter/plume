import Foundation
import QuartzCore
import SwiftUI
import Testing
@testable import Plume

/// The wash host's plan for a target change: a layout change or first target
/// snaps, a new selection crossfades, and a selected row the lazy list
/// unloads hides at once rather than fading.
struct SidebarSelectionMotionTests {
    private let rowA = SidebarWashID(row: UUID())
    private let rowB = SidebarWashID(row: UUID())

    private func plan(
        shown: SidebarWashID?,
        isShown: Bool = true,
        isFirst: Bool = false,
        target: SidebarWashID?,
        selectionPresent: Bool = true
    ) -> SidebarWashChange {
        SidebarWashChange.plan(
            shown: shown, isShown: isShown, isFirst: isFirst, target: target,
            selectionPresent: selectionPresent
        )
    }

    @Test func firstTargetSnaps() {
        #expect(plan(shown: nil, isShown: false, isFirst: true, target: rowA) == .snap)
    }

    @Test func sameTargetFollowsLayout() {
        #expect(plan(shown: rowA, target: rowA) == .snap)
    }

    @Test func newTargetMoves() {
        var group = rowA
        group.group = 3
        #expect(plan(shown: rowA, target: rowB) == .move)
        #expect(plan(shown: rowA, target: group) == .move)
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

/// While an agent is selected, the row's light wash (a third of the full
/// wash, or 0.45 while the window is inactive) and the agent's layer above it
/// compose, by alpha compositing, to the full wash under the agent in every
/// mode, and the row changes strength in step with the agent layer's own fade.
@MainActor
struct SidebarPartialWashTests {
    private func composed(_ row: Double, _ part: Double) -> Double {
        1 - (1 - row) * (1 - part)
    }

    @Test(arguments: [0.10, 0.15, 0.20], [true, false])
    func rowAndPartComposeToTheFullWash(full: Double, isActive: Bool) {
        let row = SidebarPartialWash.rowAlpha(full: full, isActive: isActive)
        let part = SidebarPartialWash.partAlpha(full: full, row: row)
        #expect(abs(row - full * (isActive ? 1.0 / 3 : 0.45)) < 1e-9)
        #expect(abs(composed(row, part) - full) < 1e-9)
        #expect(part < full)
    }

    /// Each mode's single wash, as `SidebarSelectionFill.wash` sets it: the
    /// accent at divider strength when active, the foreground at background
    /// tint strength when not.
    @Test(arguments: [(ColorScheme.light, true), (.dark, true), (.light, false), (.dark, false)])
    func everyModeComposesToItsOwnWash(colorScheme: ColorScheme, isActive: Bool) {
        let full = (isActive ? Emphasis.divider : Emphasis.backgroundTint).fillOpacity(for: colorScheme)
        let row = SidebarPartialWash.rowAlpha(full: full, isActive: isActive)
        let part = SidebarPartialWash.partAlpha(full: full, row: row)
        #expect(part > 0, "the clamp at 0 must not cut the part")
        #expect(abs(composed(row, part) - full) < 1e-12)
    }

    /// 0.15 over 0.05: 1 − 0.85 / 0.95.
    @Test func partAlphaForTheLightAccentWash() {
        #expect(abs(SidebarPartialWash.partAlpha(full: 0.15, row: 0.05) - 0.105263) < 1e-6)
    }

    @Test func partOverAnOpaqueRowAddsNothing() {
        #expect(SidebarPartialWash.partAlpha(full: 0.5, row: 1) == 0)
        #expect(SidebarPartialWash.partAlpha(full: 0.1, row: 0.2) == 0)
    }

    @Test func rowToneFollowsThePartsFade() {
        let fadeIn = SidebarWashTiming.fadeIn(reducesMotion: false)
        let fadeOut = SidebarWashTiming.fadeOut(reducesMotion: false)
        #expect(SidebarPartialWash.rowToneFade(wasDimmed: false, isDimmed: true, sameRow: true, reducesMotion: false) == fadeIn)
        #expect(SidebarPartialWash.rowToneFade(wasDimmed: true, isDimmed: false, sameRow: true, reducesMotion: false) == fadeOut)
    }

    @Test func rowToneHoldsWithoutAStrengthChangeOnTheSameRow() {
        #expect(SidebarPartialWash.rowToneFade(wasDimmed: true, isDimmed: true, sameRow: true, reducesMotion: false) == nil)
        #expect(SidebarPartialWash.rowToneFade(wasDimmed: false, isDimmed: true, sameRow: false, reducesMotion: false) == nil)
    }

    @Test func reducedMotionShortensTheToneFade() {
        let fade = SidebarPartialWash.rowToneFade(wasDimmed: true, isDimmed: false, sameRow: true, reducesMotion: true)
        #expect(fade == SidebarWashTiming.fadeOut(reducesMotion: true))
    }
}

/// A frame drawn before a wash animation begins shows where it starts. The
/// layer's own values are the final ones, and would flash for that frame.
@MainActor
struct SidebarWashAnimationTests {
    private let color = CGColor(gray: 0.5, alpha: 0.5)
    private let row = UUID()

    /// Each wash layer's animations.
    private func animations(in view: SidebarWashView) -> [[CAAnimation]] {
        (view.layer?.sublayers ?? []).map { layer in
            (layer.animationKeys() ?? []).compactMap(layer.animation(forKey:))
        }
    }

    @Test func movingWashHoldsBothLayersAtTheirStart() {
        let view = SidebarWashView()
        for group in [1, 2] {
            view.show(
                (SidebarWashID(row: row, group: group), CGRect(x: 0, y: group * 20, width: 100, height: 20)),
                color: color, holdsSelection: true
            )
        }
        let animations = animations(in: view)
        #expect(animations.count == 2)
        #expect(animations.allSatisfy { !$0.isEmpty })
        #expect(animations.joined().allSatisfy { $0.fillMode == .backwards })
    }

    @Test func changingToneHoldsItsStart() {
        let view = SidebarWashView()
        for alpha in [0.5, 0.2] {
            view.show(
                (SidebarWashID(row: row), CGRect(x: 0, y: 0, width: 100, height: 20)),
                color: color.copy(alpha: alpha), holdsSelection: true, colorFade: 0.1
            )
        }
        let animations = animations(in: view)
        #expect(animations.map(\.count) == [1])
        #expect(animations.joined().allSatisfy { $0.fillMode == .backwards })
    }
}
