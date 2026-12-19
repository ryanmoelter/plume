import Foundation
import Testing
@testable import Plume

@MainActor
struct DeviceLimitSettingsTests {
    let defaults = ScratchDefaults.make(suiteName: "DeviceLimitSettingsTests-\(UUID().uuidString)")!

    @Test func defaultsMatchTheCLI() {
        let settings = AppSettings(defaults: defaults)
        #expect(settings.maxConcurrentSimulators == 2)
        #expect(settings.maxConcurrentEmulators == 2)
        #expect(settings.maxConcurrentVMs == 2)
        #expect(settings.maxBootedDevices == 3)
        #expect(DeviceLimits.storedMaxSimulators(in: defaults) == settings.maxConcurrentSimulators)
        #expect(DeviceLimits.storedMaxEmulators(in: defaults) == settings.maxConcurrentEmulators)
        #expect(DeviceLimits.storedMaxVMs(in: defaults) == settings.maxConcurrentVMs)
        #expect(DeviceLimits.storedMaxBootedDevices(in: defaults) == settings.maxBootedDevices)
    }

    @Test func writesClampedValuesForCLIReaders() {
        let settings = AppSettings(defaults: defaults)
        settings.maxConcurrentEmulators = 20
        settings.maxConcurrentVMs = 20
        settings.maxBootedDevices = 20
        #expect(settings.maxConcurrentEmulators == 8)
        #expect(settings.maxConcurrentVMs == VMPaths.slotCount)
        #expect(settings.maxBootedDevices == 16)
        #expect(defaults.integer(forKey: DeviceLimits.emulators.key) == 8)
        #expect(defaults.integer(forKey: DeviceLimits.vms.key) == VMPaths.slotCount)
        #expect(defaults.integer(forKey: DeviceLimits.total.key) == 16)
        settings.maxConcurrentEmulators = 0
        settings.maxConcurrentVMs = -1
        settings.maxBootedDevices = 0
        #expect(settings.maxConcurrentEmulators == 1)
        #expect(settings.maxConcurrentVMs == 1)
        #expect(settings.maxBootedDevices == 1)
        #expect(defaults.integer(forKey: DeviceLimits.emulators.key) == 1)
        #expect(defaults.integer(forKey: DeviceLimits.vms.key) == 1)
        #expect(defaults.integer(forKey: DeviceLimits.total.key) == 1)
    }

    @Test func clampsStoredValuesOnRead() {
        defaults.set(20, forKey: DeviceLimits.simulators.key)
        defaults.set(-1, forKey: DeviceLimits.emulators.key)
        defaults.set(20, forKey: DeviceLimits.vms.key)
        defaults.set(20, forKey: DeviceLimits.total.key)
        let settings = AppSettings(defaults: defaults)
        #expect(settings.maxConcurrentSimulators == 8)
        #expect(settings.maxConcurrentEmulators == 1)
        #expect(settings.maxConcurrentVMs == VMPaths.slotCount)
        #expect(settings.maxBootedDevices == 16)
        #expect(DeviceLimits.storedMaxSimulators(in: defaults) == 8)
        #expect(DeviceLimits.storedMaxEmulators(in: defaults) == 1)
        #expect(DeviceLimits.storedMaxVMs(in: defaults) == VMPaths.slotCount)
        #expect(DeviceLimits.storedMaxBootedDevices(in: defaults) == 16)
    }
}
