import Foundation
import Testing
@testable import Plume

struct BootTrackerTests {
    @Test func simulatorCensusIgnoresDeadPendingWithoutChangingRegistry() throws {
        let store = try makeDeviceStore()
        let environment = FakeSimulatorEnvironment()
        let id = environment.add(1)
        environment.deadPIDs.insert(99)
        try store.withLock {
            var registry = try store.loadSimulators()
            registry.pending[id] = PendingSimulator(action: .boot, owner: .label("dead"), startedAt: environment.clock.addingTimeInterval(-10), expiresAt: environment.clock.addingTimeInterval(900), pid: 99)
            try store.saveSimulators(registry)
        }
        let tracker = SimulatorBootTracker(store: store, environment: environment)
        tracker.readLive()
        #expect(try tracker.booted(boots: BootRegistry(), now: environment.clock).isEmpty)
        #expect(try store.loadSimulators().pending[id] != nil)
    }

    @Test func failedEmulatorCensusRefusesToUndercount() throws {
        let store = try makeDeviceStore()
        let environment = FakeDeviceEnvironment()
        environment.adbFailure = "adb timed out"
        let tracker = EmulatorBootTracker(store: store, environment: environment)
        tracker.readLive()
        #expect(throws: CLIFailure("adb timed out")) { _ = try tracker.booted(boots: BootRegistry(), now: environment.clock) }
    }

    @Test func missingADBDoesNotPreventOtherKindsFromBooting() throws {
        let store = try makeDeviceStore()
        let environment = FakeDeviceEnvironment()
        environment.hasADB = false
        environment.adbFailure = "adb not found"
        let tracker = EmulatorBootTracker(store: store, environment: environment)
        tracker.readLive()
        #expect(try tracker.booted(boots: BootRegistry(), now: environment.clock).isEmpty)
    }

    @Test func emulatorCensusCountsBootCompletedAfterItsRead() throws {
        let store = try makeDeviceStore()
        let environment = FakeDeviceEnvironment()
        environment.clock += 0.2
        let tracker = EmulatorBootTracker(store: store, environment: environment)
        tracker.readLive()
        var boots = BootRegistry()
        boots[.emulator, "Phone"] = BootRecord(bootedAt: environment.clock.addingTimeInterval(0.6), idleSince: nil)
        boots = try DeviceFileCodec.decode(BootRegistry.self, from: DeviceFileCodec.encode(boots))
        let counted = try tracker.booted(boots: boots, now: environment.clock.addingTimeInterval(2))
        #expect(counted.map(\.id) == ["Phone"])
        #expect(!counted[0].isEvictable)
    }

    @Test func simulatorCensusCountsBootCompletedAfterItsRead() throws {
        let store = try makeDeviceStore()
        let environment = FakeSimulatorEnvironment()
        environment.clock += 0.2
        let tracker = SimulatorBootTracker(store: store, environment: environment)
        tracker.readLive()
        var boots = BootRegistry()
        boots[.simulator, "sim"] = BootRecord(bootedAt: environment.clock.addingTimeInterval(0.6), idleSince: nil)
        boots = try DeviceFileCodec.decode(BootRegistry.self, from: DeviceFileCodec.encode(boots))
        let counted = try tracker.booted(boots: boots, now: environment.clock.addingTimeInterval(2))
        #expect(counted.map(\.id) == ["sim"])
        #expect(counted[0].inUse)
    }

    @Test func failedSimulatorCensusRefusesToUndercount() throws {
        let store = try makeDeviceStore()
        let environment = FakeSimulatorEnvironment()
        environment.listFailure = "simctl failed"
        let tracker = SimulatorBootTracker(store: store, environment: environment)
        tracker.readLive()
        #expect(throws: CLIFailure.self) { _ = try tracker.booted(boots: BootRegistry(), now: environment.clock) }
    }

    @Test func vmAdmissionReservesBeforeReturning() throws {
        let store = try makeDeviceStore()
        let claimID = UUID()
        _ = try BootCensus.admit(.vm, reservationID: "vm:1", claimID: claimID, own: [], trackers: [], store: store, budget: DeviceLimits().budget, now: { Date() })
        let boots = try store.loadBoots()
        #expect(boots[.vm, "vm:1"]?.claimID == claimID)
        let app = FakeDeviceAppClient()
        let tracker = VMBootTracker(app: app, socket: "/app.sock")
        tracker.readLive()
        #expect(try tracker.booted(boots: boots, now: Date()).map(\.id) == ["vm:1"])
    }
}
