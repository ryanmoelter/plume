import Foundation
import Testing
@testable import Plume

/// The cap counts every booted device, evicts only idle ones Plume booted, oldest idle first, and
/// refuses when none is; a device shuts down once idle for its kind's grace, never before.
struct BootBudgetTests {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let emulator = DeviceBootKind(rawValue: "emulator")

    func idle(_ id: String, _ kind: DeviceBootKind = .simulator, since: TimeInterval) -> BootedDevice {
        BootedDevice(kind: kind, id: id, inUse: false, bootedByPlume: true, idleSince: now.addingTimeInterval(-since))
    }

    func leased(_ id: String, _ kind: DeviceBootKind = .simulator) -> BootedDevice {
        BootedDevice(kind: kind, id: id, inUse: true, bootedByPlume: true)
    }

    func byHand(_ id: String, _ kind: DeviceBootKind = .simulator) -> BootedDevice {
        BootedDevice(kind: kind, id: id, inUse: false, bootedByPlume: false)
    }

    func budget(cap: Int?, total: Int? = nil, grace: TimeInterval? = 300) -> BootBudget {
        BootBudget(policies: [.simulator: .init(cap: cap, grace: grace), emulator: .init(cap: 4, grace: nil)], totalCap: total)
    }

    @Test func bootsUnderTheCap() {
        #expect(budget(cap: 2).admit(.simulator, booted: [leased("a")]) == .boot)
        #expect(budget(cap: 2).admit(.simulator, booted: []) == .boot)
    }

    @Test func evictsTheOldestIdleAtTheCap() {
        let booted = [idle("newer", since: 60), idle("older", since: 600), leased("held")]
        #expect(budget(cap: 3).admit(.simulator, booted: booted) == .evictThenBoot([idle("older", since: 600)]))
    }

    @Test func evictsEnoughWhenAlreadyOverTheCap() {
        let booted = [idle("a", since: 10), idle("b", since: 20), byHand("c")]
        #expect(budget(cap: 2).admit(.simulator, booted: booted) == .evictThenBoot([idle("b", since: 20), idle("a", since: 10)]))
    }

    @Test func handBootedDevicesCountButAreNeverEvicted() {
        #expect(budget(cap: 2).admit(.simulator, booted: [byHand("a"), leased("b")]) == .refuse(.kindCap(.simulator, cap: 2)))
        #expect(budget(cap: 3).admit(.simulator, booted: [byHand("a"), byHand("b")]) == .boot)
    }

    @Test func otherKindsDontCountAgainstAKindCap() {
        #expect(budget(cap: 1).admit(.simulator, booted: [leased("e", emulator)]) == .boot)
    }

    @Test func theTotalCapCountsEveryKind() {
        let booted = [leased("s"), idle("e", emulator, since: 30)]
        #expect(budget(cap: 4, total: 2).admit(.simulator, booted: booted) == .evictThenBoot([idle("e", emulator, since: 30)]))
        #expect(budget(cap: 4, total: 2).admit(.simulator, booted: [leased("s"), leased("e", emulator)]) == .refuse(.totalCap(2)))
    }

    @Test func aKindEvictionAlsoMakesRoomUnderTheTotal() {
        let booted = [idle("s", since: 30), leased("e", emulator)]
        #expect(budget(cap: 1, total: 2).admit(.simulator, booted: booted) == .evictThenBoot([idle("s", since: 30)]))
    }

    @Test func totalCapCountsVMsAndChoosesOldestAcrossKinds() {
        let booted = [idle("s", since: 10), idle("e", .emulator, since: 20), leased("v", .vm)]
        #expect(budget(cap: 4, total: 3).admit(.simulator, booted: booted) == .evictThenBoot([idle("e", .emulator, since: 20)]))
        #expect(budget(cap: 4, total: 2).admit(.emulator, booted: [leased("v", .vm), byHand("s")]) == .refuse(.totalCap(2)))
    }

    @Test func kindAndTotalCapsCanRequireSeparateEvictions() {
        let booted = [idle("s", since: 10), idle("e", .emulator, since: 20), leased("v", .vm)]
        #expect(budget(cap: 1, total: 2).admit(.simulator, booted: booted) == .evictThenBoot([idle("s", since: 10), idle("e", .emulator, since: 20)]))
    }

    @Test func graceExpiresAtItsBoundary() {
        let booted = [idle("due", since: 300), idle("early", since: 299), leased("held"), byHand("hand")]
        #expect(budget(cap: 2).expired(booted, now: now) == [idle("due", since: 300)])
    }

    @Test func aKindWithoutGraceNeverExpires() {
        #expect(budget(cap: 2, grace: nil).expired([idle("a", since: 10_000)], now: now).isEmpty)
        #expect(budget(cap: 2).expired([idle("e", emulator, since: 10_000)], now: now).isEmpty)
    }
}
