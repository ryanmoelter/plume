import Foundation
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

    @discardableResult
    private func engage(_ client: NSObject) async -> Reply {
        await withCheckedContinuation { continuation in
            lease.engage(for: ObjectIdentifier(client)) { continuation.resume(returning: Reply(engaged: $0, error: $1)) }
        }
    }

    /// The lease answers in order, so this also waits out whatever was asked before it.
    private func heartbeat(_ client: NSObject) async -> Bool {
        await withCheckedContinuation { continuation in
            lease.heartbeat(from: ObjectIdentifier(client)) { continuation.resume(returning: $0) }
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
        var isLidClosed = false
        var isOnBattery = false
        var sleepRequests = 0
    }

    private let state = Mutex(State())

    var isSleepDisabled: Bool { state.withLock { $0.isSleepDisabled } }
    var sleepRequests: Int { state.withLock { $0.sleepRequests } }

    func closeLid(onBattery: Bool) {
        state.withLock {
            $0.isLidClosed = true
            $0.isOnBattery = onBattery
        }
    }

    func readSleepDisabled() -> Bool? { isSleepDisabled }

    func writeSleepDisabled(_ disabled: Bool) -> kern_return_t {
        state.withLock { $0.isSleepDisabled = disabled }
        return KERN_SUCCESS
    }

    var isLidClosed: Bool { state.withLock { $0.isLidClosed } }
    var isOnBattery: Bool { state.withLock { $0.isOnBattery } }

    func requestSleep() -> kern_return_t {
        state.withLock { $0.sleepRequests += 1 }
        return KERN_SUCCESS
    }
}
