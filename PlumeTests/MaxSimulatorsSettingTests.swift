import Foundation
import Testing
@testable import Plume

/// The simulator cap in Settings is clamped to 1–8, and the stored value is the clamped one, since
/// `plume devices` reads it straight from UserDefaults.
@MainActor
struct MaxSimulatorsSettingTests {
    let defaults = ScratchDefaults.make(suiteName: "MaxSimulatorsSettingTests-\(UUID().uuidString)")!

    @Test func storesTheClampedValue() {
        let settings = AppSettings(defaults: defaults)
        settings.maxConcurrentSimulators = 20
        #expect(settings.maxConcurrentSimulators == 8)
        #expect(defaults.integer(forKey: DeviceLimits.maxSimulatorsKey) == 8)
        settings.maxConcurrentSimulators = 0
        #expect(defaults.integer(forKey: DeviceLimits.maxSimulatorsKey) == 1)
        settings.maxConcurrentSimulators = 3
        #expect(DeviceLimits.storedMaxSimulators(in: defaults) == 3)
    }
}
