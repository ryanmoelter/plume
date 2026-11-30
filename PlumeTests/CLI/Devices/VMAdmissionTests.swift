import Foundation
import Testing
@testable import Plume

struct VMAdmissionTests {
    @Test(arguments: [true, false])
    func anotherAppsReservationCountsTowardTheCaps(kindCap: Bool) throws {
        let store = try makeDeviceStore()
        var boots = BootRegistry()
        let firstClaim = UUID()
        boots[.vm, "vm:1"] = BootRecord(
            bootedAt: Date(timeIntervalSince1970: 1_000), idleSince: nil, claimID: firstClaim,
            processID: ProcessInfo.processInfo.processIdentifier,
            processInstanceID: BootProcessIdentity.running(ProcessInfo.processInfo.processIdentifier)
        )
        try store.saveBoots(boots)
        let limits = DeviceLimits(maxVMs: kindCap ? 1 : 2, maxBootedDevices: kindCap ? 16 : 1)
        #expect(throws: BootCapReached.self) {
            _ = try BootCensus.admit(
                .vm, reservationID: "vm:2", claimID: UUID(), own: [], trackers: [],
                store: store, budget: limits.budget, now: Date.init
            )
        }
        #expect(try store.loadBoots() == boots)
    }

    @Test func admissionNeverOverwritesALiveReservationForTheSameSlot() throws {
        let store = try makeDeviceStore()
        let claimID = UUID()
        _ = try BootCensus.admit(
            .vm, reservationID: "vm:1", claimID: claimID, own: [], trackers: [],
            store: store, budget: DeviceLimits().budget, now: Date.init
        )
        #expect(throws: CLIFailure.self) {
            _ = try BootCensus.admit(
                .vm, reservationID: "vm:1", claimID: UUID(), own: [], trackers: [],
                store: store, budget: DeviceLimits().budget, now: Date.init
            )
        }
        #expect(try store.loadBoots()[.vm, "vm:1"]?.claimID == claimID)
    }

    @Test func aReusedPIDDoesNotKeepADeadAppsReservationAlive() throws {
        let store = try makeDeviceStore()
        let pid = ProcessInfo.processInfo.processIdentifier
        let actualInstance = try #require(BootProcessIdentity.running(pid))
        var boots = BootRegistry()
        boots[.vm, "vm:1"] = BootRecord(
            bootedAt: Date(timeIntervalSince1970: 1_000), idleSince: nil,
            processID: pid, processInstanceID: actualInstance + "-previous-process"
        )
        try store.saveBoots(boots)
        #expect(!VMBootTracker.isLive(try #require(boots[.vm, "vm:1"])))
        let newClaim = UUID()
        _ = try BootCensus.admit(
            .vm, reservationID: "vm:1", claimID: newClaim, own: [], trackers: [],
            store: store, budget: DeviceLimits(maxVMs: 1, maxBootedDevices: 1).budget, now: Date.init
        )
        let reserved = try #require(store.loadBoots()[.vm, "vm:1"])
        #expect(reserved.claimID == newClaim)
        #expect(reserved.processInstanceID == actualInstance)
        #expect(VMBootTracker.isLive(reserved))
    }
}
