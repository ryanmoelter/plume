import Foundation
import Testing
@testable import Plume

@MainActor
struct EmulatorBootTrackingTests {
    @Test func closingATabMidBootStillRecordsItsLaunchedEmulator() async throws {
        let store = try makeDeviceStore()
        let environment = FakeDeviceEnvironment()
        let pool = DevicePool(store: store, environment: environment, warn: { _ in }, log: { _ in })
        let tabID = UUID()
        let coordinator = DeviceLeaseCoordinator(store: store, leases: DeviceLeaseStore(), appSocket: "/fake/cli.sock")
        let claimID = try pool.beginTabBoot(avd: "Phone", owner: .tab(id: tabID, app: "/fake/cli.sock"))
        var discovered: CheckedContinuation<(serial: String, id: String)?, Never>?
        let tabWork = Task {
            let tracker = coordinator.trackEmulatorBoot(avd: "Phone", claimID: claimID) {
                await withCheckedContinuation { discovered = $0 }
            }
            await tracker.value
        }
        for _ in 0..<500 where discovered == nil { await Task.yield() }
        let completion = try #require(discovered)
        tabWork.cancel()
        coordinator.tabForgotten(tabID)
        await coordinator.settle()
        #expect(try store.load().pending["avd:Phone"] != nil)
        #expect(try store.loadBoots()[.emulator, "Phone"]?.claimID == claimID)
        completion.resume(returning: ("emulator-5554", "launched-instance"))
        await tabWork.value
        let boot = try #require(store.loadBoots()[.emulator, "Phone"])
        #expect(boot.emulatorSerial == "emulator-5554")
        #expect(boot.emulatorInstanceID == "launched-instance")
        #expect(try store.load().pending["avd:Phone"] == nil)
        #expect(environment.shutDown.isEmpty)
    }
}
