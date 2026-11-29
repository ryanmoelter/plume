import Foundation
import Testing
@testable import Plume

extension DevicePoolTests {
    @Test func bootFinishPreservesIdentityWhenDiscoveryReadMissesIt() throws {
        env.avdList = ["Phone"]
        let env = env
        var identity: String?
        env.afterDiscovery = {
            identity = env.instanceIDs["emulator-5554"]
            env.instanceIDs = [:]
        }
        _ = try pool.acquire(claimant: me, ttl: hour, kind: .emulator, form: nil)
        #expect(identity != nil)
        let recorded = try store.loadBoots()[.emulator, "Phone"]?.emulatorInstanceID
        #expect(recorded == identity)
    }

    func markShutdown(_ avd: String) throws -> [DevicePool.EmulatorShutdown] {
        try store.withLock {
            var boots = try store.loadBoots()
            let tickets = DevicePool.markShuttingDown([avd], boots: &boots, now: env.clock)
            try store.saveBoots(boots)
            return tickets
        }
    }

    @Test func queuedShutdownCannotKillAReplacementInstance() throws {
        env.connect("emulator-5554", avd: "Phone")
        try tracked("Phone", idleFor: 600)
        let shutdowns = try markShutdown("Phone")
        env.instanceIDs["emulator-5554"] = "replacement"
        try tracked("Phone")
        #expect(pool.finishEmulatorShutdowns(shutdowns) == ["Phone"])
        #expect(env.shutDown.isEmpty)
        #expect(try store.loadBoots()[.emulator, "Phone"]?.emulatorInstanceID == "replacement")
    }

    @Test func shutdownCleanupLeavesAReplacementBootRow() throws {
        env.connect("emulator-5554", avd: "Phone")
        try tracked("Phone", idleFor: 600)
        let shutdowns = try markShutdown("Phone")
        let (store, env) = (store, env)
        env.afterShutdown = {
            try? store.withLock {
                var boots = try store.loadBoots()
                boots[.emulator, "Phone"] = BootRecord(bootedAt: env.clock, idleSince: nil, emulatorSerial: "emulator-5554", emulatorInstanceID: "replacement")
                try store.saveBoots(boots)
            }
        }
        #expect(pool.finishEmulatorShutdowns(shutdowns).isEmpty)
        #expect(try store.loadBoots()[.emulator, "Phone"]?.emulatorInstanceID == "replacement")
    }

    @Test func appSweepReclaimsExpiredForeignLeaseWithoutRemovingIt() throws {
        env.connect("emulator-5554", avd: "Phone")
        _ = try pool.claimSerial("emulator-5554", claimant: other, ttl: 1)
        try tracked("Phone")
        try pool.sweepBoots(showing: [])
        env.clock += 2
        try pool.sweepBoots(showing: [])
        #expect(try store.loadBoots()[.emulator, "Phone"]?.idleSince == env.clock)
        env.clock += 300
        try pool.sweepBoots(showing: [])
        #expect(env.shutDown == ["Phone"])
        #expect(try store.load().devices["emulator-5554"]?.owner == other.owner)
    }

    @Test func pickerIgnoresStaleForeignPendingWithoutRemovingIt() throws {
        env.deadPIDs.insert(99)
        try store.withLock {
            var registry = try store.load()
            registry.pending["avd:Phone"] = PendingDevice(owner: other.owner, kind: .emulator, avd: "Phone", startedAt: env.clock.addingTimeInterval(-1000), expiresAt: env.clock.addingTimeInterval(900))
            try store.save(registry)
            var boots = try store.loadBoots()
            boots[.emulator, "Phone"] = BootRecord(bootedAt: env.clock.addingTimeInterval(-1000), idleSince: nil, processID: 99)
            try store.saveBoots(boots)
        }
        _ = try pool(limits: DeviceLimits(maxEmulators: 1)).beginTabBoot(avd: "Tablet", owner: me.owner)
        #expect(try store.load().pending["avd:Phone"]?.owner == other.owner)
        #expect(try store.load().pending["avd:Tablet"]?.owner == me.owner)
    }

    @Test func pickerRefusesWhenADBCensusFails() throws {
        env.adbFailure = "adb failed"
        #expect(throws: CLIFailure("adb failed")) { _ = try pool.beginTabBoot(avd: "Tablet", owner: me.owner) }
        #expect(try store.load().pending.isEmpty)
        #expect(try store.loadBoots().devices.isEmpty)
    }

    @Test func concurrentBootOfTargetIsNeverOverwritten() throws {
        env.connect("R5")
        env.forms["R5"] = .phone
        tabletTarget()
        let (env, store) = (env, store)
        env.duringForm = {
            env.clock += 0.5
            try? store.withLock {
                var boots = try store.loadBoots()
                boots[.emulator, "Tablet"] = BootRecord(bootedAt: env.clock, idleSince: nil, emulatorSerial: "emulator-5554", emulatorInstanceID: "concurrent")
                try store.saveBoots(boots)
            }
        }
        #expect(throws: CLIFailure.self) {
            _ = try pool.acquire(claimant: me, ttl: hour, kind: .any, form: .tablet)
        }
        #expect(env.booted.isEmpty)
        #expect(try store.loadBoots()[.emulator, "Tablet"]?.emulatorInstanceID == "concurrent")
    }

    @Test func failedGraceShutdownCannotAdmitPickerBootPastCap() throws {
        env.connect("emulator-5554", avd: "Phone")
        try tracked("Phone", idleFor: 600)
        env.shutdownFailure = "adb failed"
        #expect(throws: CLIFailure.self) {
            _ = try pool(limits: DeviceLimits(maxEmulators: 1)).beginTabBoot(avd: "Tablet", owner: me.owner)
        }
        #expect(try store.load().pending.isEmpty)
        #expect(try store.loadBoots()[.emulator, "Tablet"] == nil)
        #expect(try store.loadBoots()[.emulator, "Phone"] != nil)
    }

    @Test func emulatorCensusIgnoresExpiredLeaseWithoutChangingRegistry() throws {
        env.connect("emulator-5554", avd: "Phone")
        _ = try pool.claimSerial("emulator-5554", claimant: other, ttl: 1)
        try tracked("Phone")
        env.clock += 2
        let tracker = EmulatorBootTracker(store: store, environment: env)
        tracker.readLive()
        let counted = try tracker.booted(boots: store.loadBoots(), now: env.clock)
        #expect(counted.count == 1)
        #expect(counted.first?.isEvictable == true)
        #expect(try store.load().devices["emulator-5554"]?.owner == other.owner)
    }

    @Test(arguments: [true, false]) func emulatorCensusIgnoresDeadOrExpiredPendingWithoutSaving(dead: Bool) throws {
        env.deadPIDs.insert(99)
        try store.withLock {
            var registry = try store.load()
            registry.pending["avd:Phone"] = PendingDevice(owner: other.owner, kind: .emulator, avd: "Phone", startedAt: env.clock.addingTimeInterval(-1000), expiresAt: env.clock.addingTimeInterval(dead ? 900 : -1))
            try store.save(registry)
            var boots = try store.loadBoots()
            boots[.emulator, "Phone"] = BootRecord(bootedAt: env.clock.addingTimeInterval(-1000), idleSince: nil, processID: dead ? 99 : nil)
            try store.saveBoots(boots)
        }
        let tracker = EmulatorBootTracker(store: store, environment: env)
        tracker.readLive()
        #expect(try tracker.booted(boots: store.loadBoots(), now: env.clock).isEmpty)
        #expect(try store.load().pending["avd:Phone"] != nil)
    }

    @Test func tabFinishRecordsTheLaunchedInstanceAmongDuplicateAVDs() throws {
        let claimID = try pool.beginTabBoot(avd: "Phone", owner: me.owner)
        env.connect("emulator-5554", avd: "Phone")
        env.connect("emulator-5556", avd: "Phone")
        let launchedID = try #require(env.instanceIDs["emulator-5556"])
        pool.finishTabBoot(avd: "Phone", claimID: claimID, instance: ("emulator-5556", launchedID))
        let record = try #require(store.loadBoots()[.emulator, "Phone"])
        #expect(record.emulatorSerial == "emulator-5556")
        #expect(record.emulatorInstanceID == launchedID)
        #expect(try store.load().pending["avd:Phone"] == nil)
    }

    @Test func emulatorIdentityIsRecordedBeforeBootCompletes() throws {
        env.avdList = ["Phone"]
        let (store, env) = (store, env)
        env.afterDiscovery = {
            #expect((try? store.loadBoots()[.emulator, "Phone"]?.emulatorSerial) == "emulator-5554")
            #expect((try? store.loadBoots()[.emulator, "Phone"]?.emulatorInstanceID) == env.instanceIDs["emulator-5554"])
            #expect((try? store.load().pending["avd:Phone"]) != nil)
            #expect((try? store.load().devices.isEmpty) == true)
        }
        _ = try pool.acquire(claimant: me, ttl: hour, kind: .emulator, form: nil)
    }

    @Test func secondPlanDoesNotLeaseAnEmulatorTheFirstPlanStopped() throws {
        env.connect("emulator-5554", avd: "Old")
        try tracked("Old", idleFor: 600)
        env.avdList = ["Replacement"]
        let capped = pool(limits: DeviceLimits(), otherKinds: [FixedBootTracker(kind: .vm, devices: [])])
        let result = try capped.acquire(claimant: me, ttl: hour, kind: .emulator, form: nil)
        #expect(result.lease.avd == "Replacement")
        #expect(env.shutDown == ["Old"])
        #expect(env.booted == ["Replacement"])
    }

    @Test func manuallyRestartedAVDDoesNotInheritBootOwnership() throws {
        env.connect("emulator-5554", avd: "Phone")
        try tracked("Phone", idleFor: 600)
        env.instanceIDs["emulator-5554"] = "replacement-process"
        _ = try pool.prune()
        #expect(env.shutDown.isEmpty)
        #expect(try store.loadBoots()[.emulator, "Phone"] == nil)
        tabletTarget()
        #expect(throws: BootCapReached.self) {
            _ = try pool(limits: DeviceLimits(maxEmulators: 1)).acquire(claimant: me, ttl: hour, kind: .emulator, form: .tablet)
        }
    }

    @Test func everyInstanceOfTheSameAVDCountsTowardTheCap() throws {
        env.connect("emulator-5554", avd: "Phone")
        env.connect("emulator-5556", avd: "Phone")
        tabletTarget()
        #expect(throws: BootCapReached.self) {
            _ = try pool(limits: DeviceLimits(maxEmulators: 2)).acquire(claimant: me, ttl: hour, kind: .emulator, form: .tablet)
        }
        #expect(env.shutDown.isEmpty)
        #expect(env.booted.isEmpty)
    }

    func tracked(_ avd: String, idleFor: TimeInterval = 0) throws {
        try store.withLock {
            var boots = try store.loadBoots()
            let serial = env.runningAVDs.first { $0.value == avd }?.key
            boots[.emulator, avd] = BootRecord(bootedAt: env.clock.addingTimeInterval(-1000), idleSince: env.clock.addingTimeInterval(-idleFor), emulatorSerial: serial, emulatorInstanceID: serial.flatMap { env.instanceIDs[$0] })
            try store.saveBoots(boots)
        }
    }

    func tabletTarget() {
        env.avdList = ["Tablet"]
        env.avdForms = ["Tablet": .tablet, "Phone": .phone]
    }

    @Test func emulatorCapRefusesHandStartedDevice() throws {
        env.connect("emulator-5554", avd: "Phone")
        tabletTarget()
        let capped = pool(limits: DeviceLimits(maxEmulators: 1))
        do {
            _ = try capped.acquire(claimant: me, ttl: hour, kind: .emulator, form: .tablet)
            Issue.record("booted past the emulator cap")
        } catch let error as BootCapReached {
            #expect(error.refusal == .kindCap(.emulator, cap: 1))
            #expect(error.lines == ["  emulator Phone: booted by hand"])
        }
        #expect(env.booted.isEmpty)
        #expect(env.shutDown.isEmpty)
    }

    @Test func emulatorCapEvictsOldestIdlePlumeBoot() throws {
        env.connect("emulator-5554", avd: "Phone")
        env.connect("emulator-5556", avd: "Newer")
        try tracked("Phone", idleFor: 100)
        try tracked("Newer", idleFor: 30)
        tabletTarget()
        _ = try pool(limits: DeviceLimits(maxEmulators: 2)).acquire(claimant: me, ttl: hour, kind: .emulator, form: .tablet)
        #expect(env.shutDown == ["Phone"])
        #expect(env.booted == ["Tablet"])
        #expect(try store.loadBoots()[.emulator, "Phone"] == nil)
    }

    @Test func failedEmulatorShutdownPreservesOwnershipAndAbandonsBoot() throws {
        env.connect("emulator-5554", avd: "Phone")
        try tracked("Phone", idleFor: 100)
        tabletTarget()
        env.shutdownFailure = "adb read failed"
        #expect(throws: CLIFailure.self) {
            _ = try pool(limits: DeviceLimits(maxEmulators: 1)).acquire(claimant: me, ttl: hour, kind: .emulator, form: .tablet)
        }
        #expect(env.booted.isEmpty)
        #expect(try store.load().pending.isEmpty)
        #expect(try store.loadBoots()[.emulator, "Phone"] != nil)
        #expect(try store.loadBoots()[.emulator, "Phone"]?.shuttingDownUntil == nil)
        #expect(try store.loadBoots()[.emulator, "Tablet"] == nil)
    }

    @Test func emulatorGraceStartsAtReleaseAndExpiresAtFiveMinutes() throws {
        env.avdList = ["Phone"]
        let lease = try pool.acquire(claimant: me, ttl: hour, kind: .emulator, form: nil)
        _ = try pool.release(lease.serial, owner: me.owner, force: false)
        env.clock += 299
        _ = try pool.prune()
        #expect(env.shutDown.isEmpty)
        env.clock += 1
        _ = try pool.prune()
        #expect(env.shutDown == ["Phone"])
    }

    @Test func emulatorMetadataCommandsNeverShutDown() throws {
        env.connect("emulator-5554", avd: "Phone")
        try tracked("Phone", idleFor: 600)
        _ = try pool.listing()
        _ = try pool.noteInstalled("emulator-5554", branch: "branch", worktree: nil)
        #expect(env.shutDown.isEmpty)
        _ = try pool.prune()
        #expect(env.shutDown == ["Phone"])
    }

    @Test func shownEmulatorSurvivesGraceAndCannotBeEvicted() throws {
        env.connect("emulator-5554", avd: "Phone")
        try tracked("Phone", idleFor: 600)
        tabletTarget()
        let capped = pool(limits: DeviceLimits(maxEmulators: 1))
        try capped.sweepBoots(showing: ["Phone"])
        #expect(env.shutDown.isEmpty)
        #expect(throws: BootCapReached.self) {
            _ = try capped.acquire(claimant: me, ttl: hour, kind: .emulator, form: .tablet)
        }
        env.clock += DevicePool.shownHold
        try capped.sweepBoots(showing: [])
        #expect(env.shutDown.isEmpty)
        env.clock += 300
        try capped.sweepBoots(showing: [])
        #expect(env.shutDown == ["Phone"])
    }

    @Test func bootRowAndPendingExistBeforeEmulatorStarts() throws {
        env.avdList = ["Phone", "Tablet"]
        let capped = pool(limits: DeviceLimits(maxEmulators: 1))
        let (store, claimant, hour) = (store, other, hour)
        env.duringBoot = {
            #expect((try? store.loadBoots()[.emulator, "Phone"]?.claimID) != nil)
            #expect((try? store.load().pending["avd:Phone"]) != nil)
            #expect(throws: BootCapReached.self) {
                _ = try capped.acquire(claimant: claimant, ttl: hour, kind: .emulator, form: nil)
            }
        }
        _ = try capped.acquire(claimant: me, ttl: hour, kind: .emulator, form: nil)
        #expect(env.booted == ["Phone"])
    }

    @Test func sameOwnerCannotClaimAnEmulatorWhileItsBootRuns() throws {
        env.avdList = ["Phone"]
        let (env, claimant, hour, pool) = (env, me, hour, pool)
        env.duringBoot = {
            env.connect("emulator-5554", avd: "Phone")
            #expect(throws: DevicePoolError.self) {
                _ = try pool.acquire(claimant: claimant, ttl: hour, kind: .emulator, form: nil)
            }
            #expect(throws: DevicePoolError.self) {
                _ = try pool.claimSerial("emulator-5554", claimant: claimant, ttl: hour)
            }
            env.devices = []
            env.runningAVDs = [:]
        }
        _ = try pool.acquire(claimant: me, ttl: hour, kind: .emulator, form: nil)
    }

    @Test func lateTabFinishLeavesTheReplacementBootAlone() throws {
        let first = try pool.beginTabBoot(avd: "Phone", owner: me.owner)
        let replacement = UUID()
        try store.withLock {
            var boots = try store.loadBoots()
            boots[.emulator, "Phone"]?.claimID = replacement
            try store.saveBoots(boots)
        }
        pool.finishTabBoot(avd: "Phone", claimID: first, instance: ("emulator-5554", "original"))
        pool.finishTabBoot(avd: "Phone", claimID: first, instance: nil)
        #expect(try store.loadBoots()[.emulator, "Phone"]?.claimID == replacement)
        #expect(try store.load().pending["avd:Phone"] != nil)
    }

    @Test func tabBootCannotAdoptAnEmulatorStartedByHand() throws {
        env.connect("emulator-5554", avd: "Phone")
        #expect(throws: CLIFailure.self) { _ = try pool.beginTabBoot(avd: "Phone", owner: me.owner) }
        #expect(try store.loadBoots()[.emulator, "Phone"] == nil)
        #expect(env.shutDown.isEmpty)
    }

    @Test func emulatorClaimEvictsAnIdleSimulatorAtTotalCap() throws {
        let sims = FakeSimulatorEnvironment()
        let udid = sims.add(1, state: "Booted")
        try store.withLock {
            var boots = try store.loadBoots()
            boots[.simulator, udid] = BootRecord(bootedAt: env.clock.addingTimeInterval(-100), idleSince: env.clock.addingTimeInterval(-20))
            try store.saveBoots(boots)
        }
        env.avdList = ["Phone"]
        let capped = pool(limits: DeviceLimits(maxBootedDevices: 1), otherKinds: [SimulatorBootTracker(store: store, environment: sims)])
        _ = try capped.acquire(claimant: me, ttl: hour, kind: .emulator, form: nil)
        #expect(sims.shutDown == [udid])
        #expect(env.booted == ["Phone"])
    }

    @Test func simulatorClaimEvictsAnIdleEmulatorAtTotalCap() throws {
        env.connect("emulator-5554", avd: "Phone")
        try tracked("Phone", idleFor: 20)
        let sims = FakeSimulatorEnvironment()
        let udid = sims.add(1)
        let simPool = SimulatorPool(store: store, environment: sims, limits: DeviceLimits(maxBootedDevices: 1), otherKinds: [EmulatorBootTracker(store: store, environment: env)], warn: { _ in }, log: { _ in })
        _ = try simPool.acquire(claimant: me, ttl: hour, udid: nil, filter: .init())
        #expect(env.shutDown == ["Phone"])
        #expect(sims.booted == [udid])
    }
}
