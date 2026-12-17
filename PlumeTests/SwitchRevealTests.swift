import CoreGraphics
import Testing

@testable import Plume

/// A switch reveals its content on the first settle, ready or timed out,
/// whether or not the outgoing snapshot has finished leaving. The indicator
/// shows only while a load is still running when its delay passes.
@MainActor
struct SwitchRevealTests {
    @Test func aFastLoadWaitsOutTheExit() {
        #expect(abs(SwitchReveal.remainingExitWait(elapsed: 0.02, minimum: 0.12) - 0.10) < 1e-9)
    }

    @Test func aSlowLoadAddsNoWait() {
        #expect(SwitchReveal.remainingExitWait(elapsed: 0.5, minimum: 0.12) == 0)
        #expect(SwitchReveal.remainingExitWait(elapsed: 0.12, minimum: 0.12) == 0)
    }

    @Test func aTaskSwitchGrowsInThreeQuartersThroughItsExit() {
        #expect(abs(SwitchReveal.taskMinimumWait(exitDuration: 0.2) - 0.15) < 1e-9)
        #expect(SwitchReveal.taskMinimumWait(exitDuration: 0) == 0)
    }

    @Test func noMinimumAddsNoWait() {
        #expect(SwitchReveal.remainingExitWait(elapsed: 0, minimum: 0) == 0)
    }

    @Test func readyRevealsOnce() {
        var reveal = SwitchReveal()
        let first = reveal.contentSettled()
        let second = reveal.contentSettled()
        #expect(first && !second)
        #expect(reveal.phase == .revealing)
    }

    @Test func aTimeoutRevealsLikeReady() {
        var reveal = SwitchReveal()
        let showsIndicator = reveal.indicatorDelayElapsed()
        let reveals = reveal.contentSettled()
        reveal.revealFinished()
        #expect(showsIndicator && reveals)
        #expect(reveal.phase == .done)
    }

    @Test func aFastLoadNeverShowsTheIndicator() {
        var reveal = SwitchReveal()
        _ = reveal.contentSettled()
        let showsIndicator = reveal.indicatorDelayElapsed()
        #expect(!showsIndicator && !reveal.showsIndicator)
    }

    @Test func theIndicatorShowsOnce() {
        var reveal = SwitchReveal()
        let first = reveal.indicatorDelayElapsed()
        let second = reveal.indicatorDelayElapsed()
        #expect(first && !second)
        #expect(reveal.showsIndicator)
    }

    @Test func aRetargetWaitsForTheNewContentAndKeepsTheIndicator() {
        var reveal = SwitchReveal()
        _ = reveal.indicatorDelayElapsed()
        _ = reveal.contentSettled()
        reveal.retarget()
        #expect(reveal.phase == .loading)
        #expect(reveal.showsIndicator)
        let reveals = reveal.contentSettled()
        #expect(reveals)
    }

    @Test func aRevealFinishedAfterARetargetIsIgnored() {
        var reveal = SwitchReveal()
        _ = reveal.contentSettled()
        reveal.retarget()
        reveal.revealFinished()
        #expect(reveal.phase == .loading)
    }

    /// Readiness before the outgoing snapshot has left starts the reveal at
    /// once; the overlay outlives whichever ends last.
    @Test func theOverlayOutlivesTheLongerOfFadeOutAndReveal() {
        #expect(SwitchReveal.overlayLifetime(reveal: 0.18, remainingOut: 0.1) == 0.18)
        #expect(SwitchReveal.overlayLifetime(reveal: 0.18, remainingOut: 0.3) == 0.3)
        #expect(SwitchReveal.overlayLifetime(reveal: 0.18, remainingOut: -0.05) == 0.18)
    }
}

@MainActor
struct SwitchBandsTests {
    private let detail = CGRect(x: 200, y: 0, width: 800, height: 600)

    @Test func theStripAboveTheContentIsChrome() {
        let content = CGRect(x: 200, y: 40, width: 800, height: 560)
        #expect(SwitchBands.split(detail: detail, content: content) == [
            SwitchBand(rect: content, hasBackdrop: true),
            SwitchBand(rect: CGRect(x: 200, y: 0, width: 800, height: 40), hasBackdrop: false),
        ])
    }

    @Test func aPaneBesideTheContentIsChrome() {
        let content = CGRect(x: 200, y: 40, width: 500, height: 560)
        let bands = SwitchBands.split(detail: detail, content: content)
        #expect(bands.first == SwitchBand(rect: content, hasBackdrop: true))
        #expect(bands.dropFirst().map(\.rect) == [
            CGRect(x: 200, y: 0, width: 800, height: 40),
            CGRect(x: 700, y: 40, width: 300, height: 560),
        ])
        #expect(bands.dropFirst().allSatisfy { !$0.hasBackdrop })
    }

    @Test func withoutTabContentTheWholeColumnIsContent() {
        #expect(SwitchBands.split(detail: detail, content: nil) == [SwitchBand(rect: detail, hasBackdrop: true)])
        let elsewhere = CGRect(x: 0, y: 0, width: 100, height: 100)
        #expect(SwitchBands.split(detail: detail, content: elsewhere) == [SwitchBand(rect: detail, hasBackdrop: true)])
    }
}
