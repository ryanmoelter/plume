import Foundation
import IOKit
import os
import Synchronization
import Testing
@testable import Plume

/// The root helper's lease against a fake Mac, so nothing here changes a
/// power setting.
@Suite(.hangGuard)
struct SleepHelperLeaseTests {
    private let mac = FakeSleepSystem()
    private let scheduler = ManualTimeoutScheduler()
    private let lease: SleepHelperLease
    private let app = NSObject()
    private let otherApp = NSObject()

    init() {
        lease = SleepHelperLease(system: mac, scheduler: scheduler, log: Logger(.disabled))
    }

    @Test func aCrashedHolderReleasesTheOverrideWithItsConnection() async {
        await engage(app)
        lease.release(for: ObjectIdentifier(app), reason: "connection invalidated")
        #expect(await heartbeat(app) == false)
        #expect(!mac.isSleepDisabled)
        #expect(await engage(otherApp) == Reply(engaged: true))
    }

    @Test func aHolderThatStopsRenewingLosesTheOverride() async {
        await engage(app)
        scheduler.advance(by: .seconds(sleepHelperLeaseTimeout) - .milliseconds(1))
        #expect(await heartbeat(otherApp) == false)
        #expect(mac.isSleepDisabled)
        scheduler.advance(by: .milliseconds(1))
        #expect(await heartbeat(app) == false)
        #expect(!mac.isSleepDisabled)
        #expect(await engage(otherApp) == Reply(engaged: true))
    }

    @Test func engagingWaitsForTheSettingToTakeEffect() async {
        mac.applyWrites(afterWaits: 3)
        #expect(await engage(app) == Reply(engaged: true))
        #expect(await heartbeat(app))
    }

    @Test func aSettingThatNeverTakesEffectIsAFailureAndLeavesNoLease() async {
        mac.applyWrites(afterWaits: nil)
        #expect(await engage(app) == Reply(engaged: false, error: "macOS accepted the setting but did not apply it"))
        #expect(await heartbeat(app) == false)
        #expect(mac.lastWrite == false)
        #expect(scheduler.pendingCount == 0)
    }

    @Test func aRefusedWriteNamesTheCallAndLeavesNoLease() async {
        mac.refuseWrites(with: kIOReturnNotPrivileged)
        let reply = await engage(app)
        #expect(reply == Reply(engaged: false, error: "IOPMSetSystemPowerSetting returned \(kIOReturnNotPrivileged)"))
        #expect(await heartbeat(app) == false)
    }

    @Test func aReleaseThatCannotWriteIsTriedAgain() async {
        mac.closeLid(onBattery: true)
        await engage(app)
        mac.refuseWrites(with: kIOReturnNotReady)
        lease.release(for: ObjectIdentifier(app), reason: "connection invalidated")
        #expect(await mustKeepRunning())
        #expect(mac.isSleepDisabled)
        mac.refuseWrites(with: KERN_SUCCESS)
        scheduler.advance(by: .seconds(sleepHelperLeaseTimeout))
        #expect(await mustKeepRunning(), "the sleep request is still to come")
        #expect(!mac.isSleepDisabled)
        scheduler.advance(by: .seconds(1))
        #expect(await mustKeepRunning() == false)
        #expect(mac.sleepRequests == 1)
    }

    @Test func aFailedReleaseStillLetsAnotherAppEngage() async {
        await engage(app)
        mac.refuseWrites(with: kIOReturnNotReady)
        lease.release(for: ObjectIdentifier(app), reason: "connection invalidated")
        #expect(await mustKeepRunning())
        mac.refuseWrites(with: KERN_SUCCESS)
        #expect(await engage(otherApp) == Reply(engaged: true))
        scheduler.advance(by: .seconds(sleepHelperLeaseTimeout) - .milliseconds(1))
        #expect(await heartbeat(otherApp), "the failed release is not tried again")
    }

    /// Exiting would drop the override its app still relies on.
    @Test func aLiveLeaseKeepsTheHelperRunning() async {
        #expect(await mustKeepRunning() == false)
        await engage(app)
        #expect(await mustKeepRunning())
        lease.release(for: ObjectIdentifier(app), reason: "client asked", sleepIfLidClosed: false)
        #expect(await mustKeepRunning() == false)
    }

    @Test func aReleaseWaitsForTheSettingToTakeEffect() async {
        await engage(app)
        mac.applyWrites(afterWaits: 3)
        #expect(await release(app) == Reply(engaged: false))
        #expect(!mac.isSleepDisabled)
        #expect(await mustKeepRunning() == false)
    }

    @Test func aReleaseThatNeverTakesEffectIsTriedAgain() async {
        await engage(app)
        mac.applyWrites(afterWaits: nil)
        #expect(await release(app) == Reply(engaged: true, error: "macOS accepted the setting but did not apply it"))
        #expect(await mustKeepRunning())
        mac.applyWrites(afterWaits: 0)
        scheduler.advance(by: .seconds(sleepHelperLeaseTimeout))
        #expect(await mustKeepRunning() == false)
        #expect(!mac.isSleepDisabled)
    }

    @Test func aHeartbeatExtendsTheLease() async {
        await engage(app)
        for _ in 0..<4 {
            scheduler.advance(by: .seconds(sleepHelperHeartbeatInterval))
            #expect(await heartbeat(app))
        }
        #expect(mac.isSleepDisabled)
    }

    @Test func anotherClientCannotReleaseTheOverride() async {
        await engage(app)
        lease.release(for: ObjectIdentifier(otherApp), reason: "connection invalidated")
        #expect(await heartbeat(app))
        #expect(mac.isSleepDisabled)
    }

    @Test(arguments: [(nil, true, 1), (nil, false, 0), (true, false, 1), (false, true, 0)] as [(Bool?, Bool, Int)])
    func aReleaseWithTheLidShutSleepsAMacThatWasPutAway(clientSays: Bool?, onBattery: Bool, sleeps: Int) async {
        mac.closeLid(onBattery: onBattery)
        await engage(app)
        lease.release(for: ObjectIdentifier(app), reason: "client asked", sleepIfLidClosed: clientSays)
        _ = await heartbeat(app)
        scheduler.advance(by: .seconds(1))
        _ = await heartbeat(app)
        #expect(mac.sleepRequests == sleeps)
    }

    /// The app's connection drops before its failed release is tried again.
    @Test func aFailedReleaseKeepsItsSleepRequestWhenTheConnectionDrops() async {
        mac.closeLid(onBattery: false)
        await engage(app)
        mac.refuseWrites(with: kIOReturnNotReady)
        await release(app)
        mac.refuseWrites(with: KERN_SUCCESS)
        lease.release(for: ObjectIdentifier(app), reason: "connection invalidated")
        #expect(await mustKeepRunning())
        scheduler.advance(by: .seconds(1))
        #expect(await mustKeepRunning() == false)
        #expect(mac.sleepRequests == 1)
    }

    /// The release that finishes the job has no word from the app, so the
    /// helper goes by the battery.
    @Test(arguments: [true, false])
    func aFailedReleaseThatAskedForNoSleepStillSleepsOnBattery(connectionDrops: Bool) async {
        mac.closeLid(onBattery: true)
        await engage(app)
        mac.refuseWrites(with: kIOReturnNotReady)
        await release(app, sleepIfLidClosed: false)
        mac.refuseWrites(with: KERN_SUCCESS)
        if connectionDrops {
            lease.release(for: ObjectIdentifier(app), reason: "connection invalidated")
        } else {
            scheduler.advance(by: .seconds(sleepHelperLeaseTimeout))
        }
        #expect(await mustKeepRunning())
        scheduler.advance(by: .seconds(1))
        #expect(await mustKeepRunning() == false)
        #expect(mac.sleepRequests == 1)
    }

    /// Repair and Uninstall release with no word on displays, so they never
    /// ask for the sleep.
    @Test(arguments: [true, false])
    func aFailedReleasesSleepRequestOutlivesOneThatAsksForNone(secondFails: Bool) async {
        mac.closeLid(onBattery: false)
        await engage(app)
        mac.refuseWrites(with: kIOReturnNotReady)
        await release(app)
        if secondFails { await release(app, sleepIfLidClosed: false) }
        mac.refuseWrites(with: KERN_SUCCESS)
        await release(app, sleepIfLidClosed: secondFails ? nil : false)
        scheduler.advance(by: .seconds(1))
        #expect(await mustKeepRunning() == false)
        #expect(mac.sleepRequests == 1)
    }

    @Test func anEngageForgetsAnEarlierFailedReleasesSleepRequest() async {
        mac.closeLid(onBattery: false)
        await engage(app)
        mac.refuseWrites(with: kIOReturnNotReady)
        await release(app)
        mac.refuseWrites(with: KERN_SUCCESS)
        await engage(otherApp)
        lease.release(for: ObjectIdentifier(otherApp), reason: "connection invalidated")
        scheduler.advance(by: .seconds(1))
        #expect(await mustKeepRunning() == false)
        #expect(mac.sleepRequests == 0)
    }

    @discardableResult
    private func engage(_ client: NSObject) async -> Reply {
        await withCheckedContinuation { continuation in
            lease.engage(for: ObjectIdentifier(client)) { continuation.resume(returning: Reply(engaged: $0, error: $1)) }
        }
    }

    @discardableResult
    private func release(_ client: NSObject, sleepIfLidClosed: Bool? = true) async -> Reply {
        let reply = await withCheckedContinuation { continuation in
            lease.release(for: ObjectIdentifier(client), reason: "client asked", sleepIfLidClosed: sleepIfLidClosed) {
                continuation.resume(returning: Reply(engaged: $0, error: $1))
            }
        }
        // The lease schedules its sleep request after it replies.
        _ = await mustKeepRunning()
        return reply
    }

    /// The lease answers in order, so this also waits out whatever was asked before it.
    private func heartbeat(_ client: NSObject) async -> Bool {
        await withCheckedContinuation { continuation in
            lease.heartbeat(from: ObjectIdentifier(client)) { continuation.resume(returning: $0) }
        }
    }

    private func mustKeepRunning() async -> Bool {
        await withCheckedContinuation { continuation in
            lease.checkMustKeepRunning { continuation.resume(returning: $0) }
        }
    }

    private struct Reply: Equatable {
        var engaged: Bool
        var error: String?
    }
}

private nonisolated final class FakeSleepSystem: SleepHelperSystem {
    private struct State {
        var isSleepDisabled = false
        var lastWrite: Bool?
        var writeResult = KERN_SUCCESS
        /// Nil never applies a write.
        var waitsBeforeApplying: Int? = 0
        var waitsLeft: Int?
        var isLidClosed = false
        var isOnBattery = false
        var sleepRequests = 0
    }

    private let state = Mutex(State())

    var isSleepDisabled: Bool { state.withLock { $0.isSleepDisabled } }
    var lastWrite: Bool? { state.withLock { $0.lastWrite } }
    var sleepRequests: Int { state.withLock { $0.sleepRequests } }

    func applyWrites(afterWaits waits: Int?) { state.withLock { $0.waitsBeforeApplying = waits } }

    func refuseWrites(with result: kern_return_t) { state.withLock { $0.writeResult = result } }

    func closeLid(onBattery: Bool) {
        state.withLock {
            $0.isLidClosed = true
            $0.isOnBattery = onBattery
        }
    }

    func readSleepDisabled() -> Bool? { isSleepDisabled }

    func writeSleepDisabled(_ disabled: Bool) -> kern_return_t {
        state.withLock {
            guard $0.writeResult == KERN_SUCCESS else { return $0.writeResult }
            $0.lastWrite = disabled
            $0.waitsLeft = $0.waitsBeforeApplying
            if $0.waitsLeft == 0 { $0.isSleepDisabled = disabled }
            return KERN_SUCCESS
        }
    }

    func wait(_ seconds: TimeInterval) {
        state.withLock {
            guard let waitsLeft = $0.waitsLeft, waitsLeft > 0 else { return }
            $0.waitsLeft = waitsLeft - 1
            if waitsLeft == 1, let lastWrite = $0.lastWrite { $0.isSleepDisabled = lastWrite }
        }
    }

    var isLidClosed: Bool { state.withLock { $0.isLidClosed } }
    var isOnBattery: Bool { state.withLock { $0.isOnBattery } }

    func requestSleep() -> kern_return_t {
        state.withLock { $0.sleepRequests += 1 }
        return KERN_SUCCESS
    }
}
