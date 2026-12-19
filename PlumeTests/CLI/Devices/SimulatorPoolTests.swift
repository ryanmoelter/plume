import Foundation
import Testing
@testable import Plume

/// Leasing simulators under the cap: a booted free one Plume booted is reused, a boot past the cap
/// first shuts down the longest-idle simulator Plume booted, and one booted by hand is never picked
/// unless named, nor ever shut down.
struct SimulatorPoolTests {
    let env = FakeSimulatorEnvironment()
    let store: DeviceRegistryStore
    let alice = DeviceClaimant(owner: .label("alice"), worktree: "/repo/a", branch: "a")
    let bob = DeviceClaimant(owner: .label("bob"))

    init() throws {
        store = try makeDeviceStore()
    }

    func pool(cap: Int = 2, grace: TimeInterval = 300) -> SimulatorPool {
        SimulatorPool(store: store, environment: env, limits: DeviceLimits(maxSimulators: cap, maxBootedDevices: 16, simulatorGrace: grace), warn: { _ in }, log: { _ in })
    }

    func claim(_ claimant: DeviceClaimant, _ udid: String? = nil, filter: SimulatorFilter = .init(), cap: Int = 2) throws -> SimulatorPool.Claim {
        try pool(cap: cap).acquire(claimant: claimant, ttl: 3600, udid: udid, filter: filter)
    }

    func advance(_ seconds: TimeInterval) { env.clock = env.clock.addingTimeInterval(seconds) }

    @Test func reusesABootedFreeSimulatorPlumeBooted() throws {
        env.add(1)
        let booted = env.add(2)
        _ = try claim(bob, booted)
        _ = try pool().release(booted, owner: bob.owner, force: false)
        let claim = try claim(alice)
        #expect(claim.udid == booted)
        #expect(!claim.reused)
        #expect(env.booted == [booted])
        #expect(claim.lease.name == "iPhone 16")
        #expect(claim.lease.branch == "a")
        #expect(try store.loadBoots()[.simulator, booted]?.idleSince == nil)
    }

    @Test func failedGraceShutdownCannotAdmitAnotherSimulatorPastTotalCap() throws {
        let phone = env.add(1)
        _ = try claim(bob, phone)
        _ = try pool().release(phone, owner: bob.owner, force: false)
        advance(300)
        _ = env.add(2, name: "iPad Pro")
        env.shutdownFailure = "simctl shutdown failed"
        let capped = SimulatorPool(store: store, environment: env, limits: DeviceLimits(maxSimulators: 2, maxBootedDevices: 1), warn: { _ in }, log: { _ in })
        #expect(throws: CLIFailure.self) {
            _ = try capped.acquire(claimant: alice, ttl: 3600, udid: nil, filter: .init(form: .tablet))
        }
        #expect(env.booted == [phone])
        #expect(try store.loadSimulators().pending.isEmpty)
        #expect(try store.loadBoots()[.simulator, phone] != nil)
    }

    @Test func neverPicksAHandBootedSimulatorUnlessNamed() throws {
        let byHand = env.add(1, state: "Booted")
        let shut = env.add(2)
        #expect(try claim(alice).udid == shut)
        #expect(try claim(bob, byHand).udid == byHand)
        #expect(try store.loadBoots()[.simulator, byHand] == nil)
    }

    @Test func aCapFullOfHandBootedSimulatorsNamesThem() throws {
        let byHand = env.add(1, state: "Booted")
        env.add(2)
        #expect {
            try claim(alice, cap: 1)
        } throws: { error in
            guard let error = error as? BootCapReached, case .kindCap(.simulator, cap: 1) = error.refusal else { return false }
            let lines = error.lines
            return lines.count == 1 && lines[0].contains(byHand) && lines[0].contains("booted by hand")
        }
    }

    @Test func noFormMeansAPhone() throws {
        let watch = env.add(1, name: "Apple Watch Series 10", runtime: "watchOS 11.2")
        _ = try claim(bob, filter: .init(form: .watch))
        _ = try pool().release(watch, owner: bob.owner, force: false)
        let phone = env.add(2)
        #expect(try claim(alice).udid == phone)
        #expect(try claim(DeviceClaimant(owner: .label("c")), watch).udid == watch)
    }

    @Test func recordsTheBootBeforeBooting() throws {
        let udid = env.add(1)
        var during: BootRecord?
        env.duringBoot = { [self] in during = try? store.loadBoots()[.simulator, udid] }
        _ = try claim(alice)
        #expect(during == BootRecord(bootedAt: env.clock, idleSince: nil))
    }

    @Test func aClaimKilledMidBootIsShutDownAfterItsGrace() throws {
        let udid = env.add(1, state: "Booted")
        let started = env.clock
        try store.saveSimulators(SimulatorRegistry(leases: [:], pending: [
            udid: PendingSimulator(action: .boot, owner: alice.owner, startedAt: started, expiresAt: started.addingTimeInterval(SimulatorPool.pendingBootTTL)),
        ]))
        var boots = BootRegistry()
        boots[.simulator, udid] = BootRecord(bootedAt: started, idleSince: nil)
        try store.saveBoots(boots)

        advance(60)
        _ = try pool().sweep()
        #expect(try store.loadBoots()[.simulator, udid]?.idleSince == nil)
        advance(SimulatorPool.pendingBootTTL)
        _ = try pool().sweep()
        #expect(try store.loadBoots()[.simulator, udid]?.idleSince == env.clock)
        advance(300)
        _ = try pool().sweep()
        #expect(env.shutDown == [udid])
    }

    @Test func aFailedBootThatLeftTheDeviceUpKeepsItsRow() throws {
        let udid = env.add(1)
        env.bootFailure = "timed out"
        env.bootFailureLeavesBooted = true
        #expect(throws: CLIFailure.self) { try claim(alice) }
        #expect(try store.loadSimulators().pending.isEmpty)
        #expect(try store.loadBoots()[.simulator, udid] != nil)
        advance(1)
        _ = try pool().sweep()
        #expect(try store.loadBoots()[.simulator, udid]?.idleSince == env.clock)
    }

    @Test func aClaimWarmsSimctlThenDecidesOnTheLockedList() throws {
        env.add(1)
        _ = try claim(alice)
        #expect(env.listTimeouts == [LiveSimulatorEnvironment.listTimeout, LiveSimulatorEnvironment.lockedListTimeout])
        #expect(env.developerDirectoryLookups == 1)
    }

    @Test func aLeasedDeviceKeepsItsRowThroughARestart() throws {
        let udid = env.add(1)
        _ = try claim(alice)
        advance(1)
        env.setState(udid, "Shutdown")
        _ = try pool().sweep()
        #expect(try store.loadBoots()[.simulator, udid] != nil)
        _ = try pool().release(udid, owner: alice.owner, force: false)
        advance(1)
        _ = try pool().sweep()
        #expect(try store.loadBoots()[.simulator, udid] == nil)
    }

    @Test func theBootRowIsDatedWhenTheBootFinishes() throws {
        let udid = env.add(1)
        env.duringBoot = { [self] in advance(100) }
        _ = try claim(alice)
        #expect(try store.loadBoots()[.simulator, udid]?.bootedAt == env.clock)
    }

    @Test func aDeadClaimsBootIsReapedForEveryOwner() throws {
        let udid = env.add(1)
        let entry = PendingSimulator(
            action: .boot, owner: alice.owner, startedAt: env.clock, expiresAt: env.clock.addingTimeInterval(600), pid: 999
        )
        try store.saveSimulators(SimulatorRegistry(leases: [:], pending: [udid: entry]))
        #expect(throws: SimulatorPoolError.self) { try claim(bob, udid) }
        env.deadPIDs = [999]
        #expect(try claim(bob, udid).udid == udid)
    }

    @Test func aClaimThroughMyOwnLeaseSkipsMyLiveBoot() throws {
        let first = env.add(1)
        let second = env.add(2)
        _ = try claim(alice)
        env.setState(first, "Shutdown")
        var again: SimulatorPool.Claim?
        env.duringBoot = { [self] in
            env.duringBoot = {}
            again = try? self.claim(self.alice)
        }
        #expect(try claim(alice).udid == first)
        #expect(again?.udid == second)
    }

    @Test func aGraceShutdownDoesntBlockAClaimAtTheCap() throws {
        let leaving = env.add(1)
        _ = try claim(alice, cap: 1)
        _ = try pool(cap: 1).release(leaving, owner: alice.owner, force: false)
        advance(300)
        let shut = env.add(2)
        #expect(try claim(bob, shut, cap: 1).udid == shut)
        #expect(env.shutDown == [leaving])
        #expect(env.booted == [leaving, shut])
    }

    @Test func shutdownEntriesQueueBehindEachOther() {
        var state = SimulatorPool.State(registry: SimulatorRegistry(), boots: BootRegistry())
        let idleSince = env.clock
        let udids = (1...3).map { env.add($0, state: "Booted") }
        for udid in udids { state.boots[.simulator, udid] = BootRecord(bootedAt: idleSince, idleSince: idleSince) }
        let now = idleSince.addingTimeInterval(300)
        let swept = SimulatorPool.sweep(
            &state, live: env.devices, readAt: now, now: now, budget: DeviceLimits(maxSimulators: 8).budget
        )
        #expect(swept.shutdowns == udids)
        #expect(udids.map { state.registry.pending[$0]?.expiresAt } == [120, 180, 240].map { now.addingTimeInterval($0) })
    }

    @Test func aSimulatorATabShowsOutlivesItsGraceUntilTheTabStops() throws {
        let udid = env.add(1)
        _ = try claim(alice, udid)
        _ = try pool().release(udid, owner: alice.owner, force: false)
        advance(60)
        _ = try pool().sweep(showing: [udid])
        advance(240)
        _ = try pool().sweep(showing: [udid])
        #expect(env.shutDown.isEmpty)
        #expect(try store.loadBoots()[.simulator, udid]?.idleSince == nil)

        advance(DevicePool.shownHold)
        _ = try pool().sweep()
        advance(300)
        _ = try pool().sweep()
        #expect(env.shutDown == [udid])
    }

    @Test func anEmptyListingKeepsBootRows() throws {
        let udid = env.add(1)
        _ = try claim(alice)
        _ = try pool().release(udid, owner: alice.owner, force: false)
        let devices = env.devices
        env.devices = []
        advance(1)
        _ = try pool().sweep()
        #expect(try store.loadBoots()[.simulator, udid] != nil)
        env.devices = devices
    }

    @Test func concurrentClaimsBySameOwnerNeverShareABoot() throws {
        let first = env.add(1)
        let second = env.add(2)
        var unnamed: SimulatorPool.Claim?
        var named: Result<SimulatorPool.Claim, any Error>?
        env.duringBoot = { [self] in
            env.duringBoot = {}
            named = Result { try self.claim(self.alice, first) }
            unnamed = try? self.claim(self.alice)
        }
        #expect(try claim(alice).udid == first)
        guard case .failure(SimulatorPoolError.busy(first, _)) = named else {
            Issue.record("expected busy, got \(String(describing: named))")
            return
        }
        #expect(unnamed?.udid == second)
    }

    @Test func aDeadClaimsBootIsTakenOverByItsOwner() throws {
        let udid = env.add(1)
        let entry = PendingSimulator(
            action: .boot, owner: alice.owner, startedAt: env.clock, expiresAt: env.clock.addingTimeInterval(600), pid: 999
        )
        try store.saveSimulators(SimulatorRegistry(leases: [:], pending: [udid: entry]))
        #expect(throws: SimulatorPoolError.self) { try claim(alice, udid) }
        env.deadPIDs = [999]
        #expect(try claim(alice, udid).udid == udid)
        #expect(env.booted == [udid])
    }

    @Test func aUDIDThatDoesntMatchTheFilterFails() throws {
        let udid = env.add(1)
        #expect(throws: CLIFailure.self) { try claim(alice, udid, filter: .init(form: .tablet)) }
        #expect(throws: CLIFailure.self) { try claim(alice, udid, filter: .init(runtime: "17")) }
        #expect(try claim(alice, udid, filter: .init(form: .phone, runtime: "18")).udid == udid)
    }

    @Test func aPendingBootOutlastsTheSlowestClaim() {
        let boot = TimeInterval(LiveSimulatorEnvironment.bootTimeout.components.seconds)
        let shutdowns = TimeInterval(LiveSimulatorEnvironment.shutdownTimeout.components.seconds) * Double(DeviceLimits.maxSimulatorsRange.upperBound)
        #expect(SimulatorPool.pendingBootTTL > boot + shutdowns)
    }

    @Test func finishingABootLeavesAnotherClaimantsPendingEntry() throws {
        let udid = env.add(1)
        let bobs = PendingSimulator(action: .boot, owner: bob.owner, startedAt: env.clock, expiresAt: env.clock.addingTimeInterval(60))
        env.duringBoot = { [self] in
            var registry = (try? store.loadSimulators()) ?? SimulatorRegistry()
            registry.pending[udid] = bobs
            try? store.saveSimulators(registry)
        }
        _ = try claim(alice)
        #expect(try store.loadSimulators().pending[udid] == bobs)
    }

    /// The store writes whole seconds, so a fractional clock makes the reloaded entry differ from
    /// the one the claim wrote.
    @Test func aFinishedBootClearsItsPendingEntryAfterAFileRoundTrip() throws {
        env.clock = Date(timeIntervalSince1970: 1_000_000.75)
        env.add(1)
        _ = try claim(alice)
        #expect(try store.loadSimulators().pending.isEmpty)
    }

    @Test func listRenewAndInstalledNeverShutDown() throws {
        let idle = env.add(1)
        let held = env.add(2)
        _ = try claim(alice, idle)
        _ = try claim(alice, held)
        _ = try pool().release(idle, owner: alice.owner, force: false)
        advance(300)
        _ = try pool().listing()
        _ = try pool().renew(held, owner: alice.owner, ttl: 3600)
        _ = try pool().noteInstalled(held, branch: "main", worktree: nil)
        #expect(env.shutDown.isEmpty)
        _ = try pool().sweep()
        #expect(env.shutDown == [idle])
    }

    @Test func bootsUnderTheCapAndRecordsTheBoot() throws {
        let udid = env.add(1)
        let claim = try claim(alice)
        #expect(claim.udid == udid)
        #expect(env.booted == [udid])
        #expect(try store.loadBoots()[.simulator, udid] == BootRecord(bootedAt: env.clock, idleSince: nil))
        #expect(try store.loadSimulators().pending.isEmpty)
        #expect(try store.loadSimulators().leases[udid]?.owner == .label("alice"))
    }

    /// The app resets the guest's Caps Lock through `onFreshGuest` before the boot, so a tab's
    /// sync during the boot stands.
    @Test func aBootFromShutdownReportsAFreshGuestBeforeBooting() throws {
        let shut = env.add(1)
        let booting = env.add(2, state: "Booting")
        let booted = env.add(3, state: "Booted")
        var fresh: [(udid: String, bootedYet: Bool)] = []
        let pool = SimulatorPool(
            store: store, environment: env, limits: DeviceLimits(maxSimulators: 3, maxBootedDevices: 16),
            warn: { _ in }, log: { _ in },
            onFreshGuest: { [env] udid in fresh.append((udid, env.booted.contains(udid))) }
        )
        for udid in [shut, booting, booted, shut] {
            _ = try pool.acquire(claimant: alice, ttl: 3600, udid: udid, filter: .init())
        }
        #expect(fresh.map(\.udid) == [shut])
        #expect(fresh.first?.bootedYet == false)
    }

    @Test func aGraceShutdownReportsAFreshGuest() throws {
        let udid = env.add(1)
        var fresh: [String] = []
        let pool = SimulatorPool(
            store: store, environment: env, limits: DeviceLimits(maxSimulators: 2, maxBootedDevices: 16, simulatorGrace: 300),
            warn: { _ in }, log: { _ in }, onFreshGuest: { fresh.append($0) }
        )
        _ = try pool.acquire(claimant: alice, ttl: 3600, udid: udid, filter: .init())
        fresh = []
        _ = try pool.release(udid, owner: alice.owner, force: false)
        advance(300)
        _ = try pool.sweep()
        #expect(env.shutDown == [udid])
        #expect(fresh == [udid])
    }

    @Test func aTabShowingTheSimulatorMidBootKeepsItsHold() throws {
        let udid = env.add(1)
        env.duringBoot = { [self] in
            advance(5)
            try? pool().markShown(udid)
        }
        _ = try claim(alice, udid)
        let row = try store.loadBoots()[.simulator, udid]
        #expect(row?.bootedAt == env.clock)
        #expect(row?.shownUntil == env.clock.addingTimeInterval(DevicePool.shownHold))

        _ = try pool().release(udid, owner: alice.owner, force: false)
        #expect(try store.loadBoots()[.simulator, udid]?.idleSince == nil)
    }

    @Test func claimingAgainRenews() throws {
        let udid = env.add(1)
        _ = try claim(alice)
        advance(60)
        let again = try claim(alice)
        #expect(again.udid == udid)
        #expect(again.reused)
        #expect(again.lease.expiresAt == env.clock.addingTimeInterval(3600))
        #expect(env.booted == [udid])
    }

    @Test func picksTheNewestRuntimeAndTheFilter() throws {
        env.add(1, runtime: "iOS 17.5")
        let newest = env.add(2, runtime: "iOS 18.2")
        let tablet = env.add(3, name: "iPad Pro", runtime: "iOS 18.2")
        env.add(4, name: "Apple Watch Series 10", runtime: "watchOS 11.2")
        #expect(try claim(alice).udid == newest)
        #expect(try claim(bob, filter: .init(form: .tablet)).udid == tablet)
        #expect(try claim(DeviceClaimant(owner: .label("c")), filter: .init(runtime: "17"), cap: 3).udid == FakeSimulatorEnvironment.udid(1))
    }

    @Test func aFilterNothingMatchesIsAnError() {
        env.add(1)
        #expect(throws: CLIFailure.self) { try claim(alice, filter: .init(form: .watch)) }
    }

    @Test func evictsTheOldestIdlePlumeBootedSimulatorAtTheCap() throws {
        let first = env.add(1)
        let second = env.add(2)
        let third = env.add(3)
        _ = try claim(alice)
        _ = try claim(bob)
        advance(10)
        _ = try pool().release(first, owner: alice.owner, force: false)
        advance(10)
        _ = try pool().release(second, owner: bob.owner, force: false)

        let claim = try claim(DeviceClaimant(owner: .label("carol")), third)
        #expect(claim.udid == third)
        #expect(env.shutDown == [first])
        #expect(env.state(first) == "Shutdown")
        #expect(env.state(second) == "Booted")
        let boots = try store.loadBoots()
        #expect(boots[.simulator, first] == nil)
        #expect(boots[.simulator, second] != nil)
        #expect(try store.loadSimulators().pending.isEmpty)
    }

    @Test func refusesWhenOnlyHandBootedOrLeasedSimulatorsAreUp() throws {
        env.add(1, state: "Booted")
        let leased = env.add(2)
        _ = try claim(alice, leased)
        let shut = env.add(3)
        #expect {
            try claim(bob, shut)
        } throws: { error in
            guard let error = error as? BootCapReached, case .kindCap(.simulator, let cap) = error.refusal else { return false }
            let lines = error.lines
            return cap == 2 && lines.count == 2 && lines.contains { $0.contains("booted by hand") } && lines.contains { $0.contains("held by alice") }
        }
        #expect(env.shutDown.isEmpty)
    }

    @Test func theCapCountsHandBootedSimulators() throws {
        env.add(1, state: "Booted")
        env.add(2, name: "iPad Air", state: "Booted")
        let shut = env.add(3)
        #expect(throws: BootCapReached.self) { try claim(alice, shut) }
        #expect(try claim(alice, shut, cap: 3).udid == shut)
    }

    @Test func graceShutsDownAtFiveMinutesNotBefore() throws {
        let udid = env.add(1)
        _ = try claim(alice)
        _ = try pool().release(udid, owner: alice.owner, force: false)
        #expect(try store.loadBoots()[.simulator, udid]?.idleSince == env.clock)

        advance(299)
        _ = try pool().sweep()
        #expect(env.shutDown.isEmpty)
        advance(1)
        let messages = try pool().sweep()
        #expect(env.shutDown == [udid])
        #expect(messages.contains { $0.contains("shutting down simulator \(udid)") })
        #expect(try store.loadBoots().devices.isEmpty)
        #expect(try store.loadSimulators().pending.isEmpty)
    }

    @Test func theGraceComesFromTheLimits() throws {
        let udid = env.add(1)
        _ = try claim(alice)
        _ = try pool().release(udid, owner: alice.owner, force: false)
        advance(5)
        _ = try pool(grace: 5).sweep()
        #expect(env.shutDown == [udid])
    }

    @Test func neverShutsDownAHandBootedSimulator() throws {
        let udid = env.add(1, state: "Booted")
        _ = try claim(alice, udid)
        _ = try pool().release(udid, owner: alice.owner, force: false)
        advance(3600)
        _ = try pool().sweep()
        #expect(env.shutDown.isEmpty)
        #expect(try store.loadBoots().devices.isEmpty)
    }

    @Test func anExpiredLeaseStartsTheGracePeriod() throws {
        let udid = env.add(1)
        _ = try pool().acquire(claimant: alice, ttl: 60, udid: nil, filter: .init())
        advance(61)
        let reaped = try pool().sweep()
        #expect(reaped.contains { $0.contains("reaped expired lease on \(udid)") })
        #expect(try store.loadBoots()[.simulator, udid]?.idleSince == env.clock)
        advance(299)
        _ = try pool().sweep()
        #expect(env.shutDown.isEmpty)
        advance(1)
        _ = try pool().sweep()
        #expect(env.shutDown == [udid])
    }

    @Test func aPendingBootBlocksASecondClaimant() throws {
        let udid = env.add(1)
        var second: Result<SimulatorPool.Claim, any Error>?
        env.duringBoot = { [self] in
            second = Result { try self.claim(self.bob, udid) }
        }
        _ = try claim(alice)
        guard case .failure(SimulatorPoolError.busy(let busy, let pending)) = second else {
            Issue.record("expected busy, got \(String(describing: second))")
            return
        }
        #expect(busy == udid)
        #expect(pending.owner == .label("alice"))
        #expect(env.booted == [udid])
    }

    @Test func aPendingBootIsSkippedByAnUnnamedClaim() throws {
        env.add(1)
        let other = env.add(2)
        var second: SimulatorPool.Claim?
        env.duringBoot = { [self] in
            env.duringBoot = {}
            second = try? self.claim(self.bob)
        }
        _ = try claim(alice)
        #expect(second?.udid == other)
    }

    @Test func anotherOwnersLeaseConflicts() throws {
        let udid = env.add(1, state: "Booted")
        _ = try claim(alice, udid)
        #expect(throws: SimulatorPoolError.self) { try claim(bob, udid) }
        #expect(throws: SimulatorPoolError.self) { try pool().release(udid, owner: bob.owner, force: false) }
        #expect(try pool().release(udid, owner: bob.owner, force: true)?.owner == .label("alice"))
    }

    @Test func aFailedBootLeavesNothingBehind() throws {
        env.add(1)
        env.bootFailure = "no"
        #expect(throws: CLIFailure.self) { try claim(alice) }
        #expect(try store.loadSimulators() == SimulatorRegistry())
        #expect(try store.loadBoots().devices.isEmpty)
    }

    @Test func aRowForASimulatorShutDownElsewhereGoes() throws {
        let udid = env.add(1)
        _ = try claim(alice)
        _ = try pool().release(udid, owner: alice.owner, force: false)
        advance(1)
        env.setState(udid, "Shutdown")
        _ = try pool().sweep()
        #expect(try store.loadBoots().devices.isEmpty)
    }

    @Test func releaseMineRenewAndInstalled() throws {
        let first = env.add(1, state: "Booted")
        let second = env.add(2, state: "Booted")
        _ = try claim(alice, first)
        _ = try claim(alice, second)
        advance(60)
        #expect(try pool().renew(first, owner: alice.owner, ttl: 120).expiresAt == env.clock.addingTimeInterval(120))
        #expect(throws: CLIFailure.self) { try pool().renew(FakeSimulatorEnvironment.udid(9), owner: alice.owner, ttl: 60) }
        #expect(try pool().noteInstalled(first, branch: "main", worktree: nil))
        #expect(try store.loadSimulators().leases[first]?.installed?.branch == "main")
        #expect(try pool().releaseMine(owner: alice.owner).map(\.udid) == [first, second])
        #expect(try store.loadSimulators().leases.isEmpty)
    }

    @Test func releasingWithoutSimctlStillWorks() throws {
        let udid = env.add(1, state: "Booted")
        _ = try claim(alice, udid)
        env.listFailure = "no Xcode"
        #expect(try pool().release(udid, owner: alice.owner, force: false) != nil)
    }

    @Test func listingShowsUpLeasedAndIdleSimulators() throws {
        env.add(1, state: "Booted")
        let mine = env.add(2)
        env.add(3)
        _ = try claim(alice, mine)
        let listing = try pool().listing()
        #expect(listing.cap == 2)
        #expect(listing.booted == 2)
        #expect(listing.simulators.map(\.udid) == [FakeSimulatorEnvironment.udid(1), mine])
        #expect(listing.simulators[1].bootedByPlume)
        #expect(listing.simulators[1].lease?.owner == .label("alice"))
        let line = SimulatorPool.line(listing.simulators[0], grace: 300, now: env.clock, color: false)
        #expect(line.contains("booted by hand, claim by UDID"))
    }

    @Test func theAppsSweepReapsOnlyItsOwnLeases() throws {
        let tab = UUID()
        let first = env.add(1, state: "Booted")
        let second = env.add(2, state: "Booted")
        _ = try pool().acquire(claimant: DeviceClaimant(owner: .tab(id: tab, app: "/me.sock")), ttl: 60, udid: first, filter: .init())
        _ = try pool().acquire(claimant: alice, ttl: 60, udid: second, filter: .init())
        advance(61)
        _ = try pool().sweep(onlyApp: "/me.sock")
        #expect(try store.loadSimulators().leases.keys.sorted() == [second])
    }

    @Test func theAppsClaimReleaseAndRenewKeepAnotherAppsExpiredLease() throws {
        let (mine, theirs) = (DeviceLeaseOwner.tab(id: UUID(), app: "/me.sock"), DeviceLeaseOwner.tab(id: UUID(), app: "/other.sock"))
        let first = env.add(1, state: "Booted")
        let second = env.add(2, state: "Booted")
        _ = try pool().acquire(claimant: DeviceClaimant(owner: theirs), ttl: 60, udid: second, filter: .init())
        advance(61)

        _ = try pool().acquire(claimant: DeviceClaimant(owner: mine), ttl: 3600, udid: first, filter: .init(), onlyApp: "/me.sock")
        #expect(try store.loadSimulators().leases[second]?.owner == theirs)
        _ = try pool().renew(first, owner: mine, ttl: 3600, onlyApp: "/me.sock")
        #expect(try store.loadSimulators().leases[second]?.owner == theirs)
        _ = try pool().release(first, owner: mine, force: false, onlyApp: "/me.sock")
        #expect(try store.loadSimulators().leases.keys.sorted() == [second])
    }

    @Test func showingNearTheEndOfItsGraceKeepsASimulatorUp() throws {
        let udid = env.add(1)
        _ = try claim(bob, udid)
        _ = try pool().release(udid, owner: bob.owner, force: false)
        advance(299)
        try pool().markShown(udid)
        advance(10)
        _ = try pool().sweep()
        #expect(env.shutDown.isEmpty)
        #expect(try store.loadBoots()[.simulator, udid]?.idleSince == nil)
    }

    @Test func showingLeavesAPendingShutdownAlone() throws {
        let udid = env.add(1)
        _ = try claim(bob, udid)
        var registry = try store.loadSimulators()
        SimulatorPool.markShuttingDown([udid], in: &registry, now: env.clock)
        try store.saveSimulators(registry)
        try pool().markShown(udid)
        #expect(try store.loadSimulators().pending[udid]?.action == .shutdown)
    }

    @Test func showingASimulatorBootedByHandMarksNothing() throws {
        let udid = env.add(1, state: "Booted")
        try pool().markShown(udid)
        #expect(try store.loadBoots().ids(of: .simulator).isEmpty)
    }

    @Test func aShownBootLeaseHandsOffToTheShownHoldAndAnAgentCanClaimIt() throws {
        let tab = DeviceLeaseOwner.tab(id: UUID(), app: "/me.sock")
        let udid = env.add(1)
        _ = try pool().acquire(claimant: DeviceClaimant(owner: tab), ttl: 600, udid: udid, filter: .init())
        try pool().endBootLease(udid, owner: tab, showing: true)
        #expect(try store.loadSimulators().leases.isEmpty)
        let row = try store.loadBoots()[.simulator, udid]
        #expect(row?.idleSince == nil)
        #expect(row?.shownUntil == env.clock.addingTimeInterval(DevicePool.shownHold))

        let agent = try claim(alice, udid)
        #expect(!agent.reused)
        #expect(env.booted == [udid])
    }

    @Test func anUnshownBootLeaseStartsTheGrace() throws {
        let tab = DeviceLeaseOwner.tab(id: UUID(), app: "/me.sock")
        let udid = env.add(1)
        _ = try pool().acquire(claimant: DeviceClaimant(owner: tab), ttl: 600, udid: udid, filter: .init())
        advance(5)
        try pool().endBootLease(udid, owner: tab, showing: false)
        #expect(try store.loadSimulators().leases.isEmpty)
        #expect(try store.loadBoots()[.simulator, udid]?.idleSince == env.clock)
        #expect(try store.loadBoots()[.simulator, udid]?.shownUntil == nil)
    }

    @Test func endingABootLeaseLeavesAnotherOwnersLease() throws {
        let tab = DeviceLeaseOwner.tab(id: UUID(), app: "/me.sock")
        let udid = env.add(1)
        _ = try claim(alice, udid)
        try pool().endBootLease(udid, owner: tab, showing: true)
        #expect(try store.loadSimulators().leases[udid]?.owner == alice.owner)
        #expect(try store.loadBoots()[.simulator, udid]?.shownUntil == nil)
    }

    /// The shown hold lasts `DevicePool.shownHold` (180 s) past the last show, and the grace (300 s)
    /// starts at the first sweep after it lapses, even with no sweep between the release and then.
    @Test func theGraceStillAppliesAfterAnAgentReleasesAShownThenUnshownSimulator() throws {
        let udid = env.add(1)
        _ = try claim(bob, udid)
        _ = try pool().release(udid, owner: bob.owner, force: false)
        try pool().markShown(udid)
        _ = try claim(alice, udid)
        advance(10)
        _ = try pool().release(udid, owner: alice.owner, force: false)
        #expect(try store.loadBoots()[.simulator, udid]?.idleSince == nil)

        advance(DevicePool.shownHold)
        _ = try pool().sweep()
        #expect(env.shutDown.isEmpty)
        advance(299)
        _ = try pool().sweep()
        #expect(env.shutDown.isEmpty)
        advance(2)
        _ = try pool().sweep()
        #expect(env.shutDown == [udid])
    }

    @Test func releaseLeasesStartsTheirGrace() throws {
        let tab = UUID()
        let udid = env.add(1)
        _ = try pool().acquire(claimant: DeviceClaimant(owner: .tab(id: tab, app: "/me.sock")), ttl: 3600, udid: nil, filter: .init())
        advance(5)
        #expect(try pool().releaseLeases { $0.owner.tabID == tab } == [udid])
        #expect(try store.loadBoots()[.simulator, udid]?.idleSince == env.clock)
    }

    @Test func neverTouchesTheAndroidRegistry() throws {
        env.add(1)
        _ = try claim(alice)
        #expect(!FileManager.default.fileExists(atPath: store.registryFile))
        let files = try FileManager.default.contentsOfDirectory(atPath: store.directory).sorted()
        #expect(files == ["booted.json", "lock", "simulators.json"])
    }
}

struct SimulatorFilterTests {
    @Test func runtimeMatching() {
        #expect(SimulatorFilter.runtime("iOS 18.2", matches: "18"))
        #expect(SimulatorFilter.runtime("iOS 18.2", matches: "18.2"))
        #expect(SimulatorFilter.runtime("iOS 18.2", matches: "iOS 18.2"))
        #expect(SimulatorFilter.runtime("iOS 18.2", matches: "ios-18-2"))
        #expect(!SimulatorFilter.runtime("iOS 18.2", matches: "1"))
        #expect(!SimulatorFilter.runtime("iOS 18.2", matches: "18.1"))
        #expect(!SimulatorFilter.runtime("watchOS 11.2", matches: "iOS 11"))
    }

    @Test func parsesSimctlJSON() throws {
        let json = """
            {"devices": {
              "com.apple.CoreSimulator.SimRuntime.iOS-17-5": [
                {"udid": "A", "name": "iPhone 15", "state": "Shutdown", "isAvailable": true,
                 "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-15"}],
              "com.apple.CoreSimulator.SimRuntime.iOS-18-2": [
                {"udid": "B", "name": "iPhone 16", "state": "Booted", "isAvailable": true,
                 "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-16"},
                {"udid": "C", "name": "iPad Air", "state": "Shutdown",
                 "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M2"},
                {"udid": "D", "name": "Gone", "state": "Shutdown", "isAvailable": false}],
              "com.apple.CoreSimulator.SimRuntime.watchOS-11-2": [
                {"udid": "E", "name": "Apple Watch Series 10 (46mm)", "state": "Shutdown",
                 "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.Apple-Watch-Series-10-46mm"}]
            }}
            """
        let simulators = try SimctlDeviceList.parse(Data(json.utf8))
        #expect(simulators.map(\.udid) == ["B", "A", "C", "E"])
        #expect(simulators[0].runtime == "iOS 18.2")
        #expect(simulators[0].isBooted)
        #expect(simulators.map(\.form) == [.phone, .phone, .tablet, .watch])
    }

    /// Captured from `simctl list devices available --json` on Xcode 27, trimmed to the fields read.
    @Test func parsesADeviceSpecificRuntime() throws {
        let json = """
            {"devices": {
              "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4" : [
                {"dataPath" : "/Users/someone/Library/Developer/CoreSimulator/Devices/9A743936-0001-4473-A8A4-55C7B3C3C3D6/data",
                 "dataPathSize" : 4760866816,
                 "logPath" : "/Users/someone/Library/Logs/CoreSimulator/9A743936-0001-4473-A8A4-55C7B3C3C3D6",
                 "udid" : "9A743936-0001-4473-A8A4-55C7B3C3C3D6", "lastUsedAt" : "2026-11-28T17:48:56Z",
                 "isAvailable" : true, "logPathSize" : 348160,
                 "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo",
                 "state" : "Shutdown", "name" : "iPhone Duo"}],
              "com.apple.CoreSimulator.SimRuntime.iOS-27-1" : [
                {"udid" : "EEF6C0B1-71F0-430A-9B4F-4D7E12321289", "lastUsedAt" : "2026-10-04T20:35:41Z",
                 "isAvailable" : true, "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo",
                 "state" : "Shutdown", "name" : "iPhone Duo"}],
              "com.apple.CoreSimulator.SimRuntime.iOS-26-4" : [
                {"udid" : "79EA139B-5E80-4D70-9979-A14369E011C1", "isAvailable" : true,
                 "deviceTypeIdentifier" : "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro",
                 "state" : "Shutdown", "name" : "iPhone 17 Pro"}],
              "com.apple.CoreSimulator.SimRuntime.iOS-18-2" : [ ]
            }}
            """
        let simulators = try SimctlDeviceList.parse(Data(json.utf8))
        #expect(simulators.map(\.udid) == [
            "9A743936-0001-4473-A8A4-55C7B3C3C3D6", "EEF6C0B1-71F0-430A-9B4F-4D7E12321289", "79EA139B-5E80-4D70-9979-A14369E011C1",
        ])
        #expect(simulators.map(\.runtime) == ["iOS 27.2", "iOS 27.1", "iOS 26.4"])
        #expect(simulators.allSatisfy { $0.form == .phone })
        #expect(SimulatorFilter(runtime: "27.2").admits(simulators[0]))
        #expect(!SimulatorFilter(runtime: "27.2").admits(simulators[1]))
        #expect(SimulatorFilter(runtime: "27").admits(simulators[1]))
    }
}
