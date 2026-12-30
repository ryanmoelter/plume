import Testing
@testable import Plume

/// Clicking Uninstall and then Repair against each scenario of the fake
/// sleep helper.
@MainActor
@Suite(.hangGuard)
struct FakeSleepHelperTests {
    @Test(arguments: [
        (.working, .notRegistered, nil),
        (.heldByAnotherApp, .kept(heldByAnotherApp: true), .ready),
        (.stuck, .kept(heldByAnotherApp: false), .ready),
        (.registerRefused, .kept(heldByAnotherApp: false), .sleepLeftDisabled(.noHelper)),
        (.needsApproval, .kept(heldByAnotherApp: false), .sleepLeftDisabled(.needsApproval)),
        (.repairNotLoaded, .kept(heldByAnotherApp: false), .sleepLeftDisabled(.helperNotWorking)),
        (.repairStaysStuck, .kept(heldByAnotherApp: false), .sleepLeftDisabled(.helperNotWorking)),
        (.takenOver, .kept(heldByAnotherApp: false), .sleepLeftDisabled(.heldByAnotherApp)),
    ] as [(FakeSleepHelper.Scenario, LidSleepOverrideStatus, LidSleepOverrideStatus?)])
    func aRemovalEndsTheWayTheScenarioSays(
        scenario: FakeSleepHelper.Scenario, uninstalled: LidSleepOverrideStatus, repaired: LidSleepOverrideStatus?
    ) async {
        // In real time, a busy main queue can end the release timeout before the fake's reply arrives.
        let override = FakeSleepHelper(scenario: scenario).makeOverride(scheduler: ManualTimeoutScheduler())
        #expect(override.status == .ready)
        override.unregister()
        await waitForObservedCondition { override.status == uninstalled }
        guard let repaired else { return }
        override.reinstall()
        await waitForObservedCondition { override.status == repaired }
    }

    @Test func noFakeUnlessTheLaunchAsksForOne() {
        #expect(FakeSleepHelper.overrideFromEnvironment([:]) == nil)
        #expect(FakeSleepHelper.overrideFromEnvironment(["PLUME_FAKE_SLEEP_HELPER": "nonsense"]) == nil)
    }
}
