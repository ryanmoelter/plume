import Foundation

/// The caps from Settings, read from the app's UserDefaults domain so they apply with the app closed.
nonisolated struct DeviceLimits: Equatable, Sendable {
    /// One Settings stepper: its key, default and range.
    struct Setting: Sendable {
        var key: String
        var defaultValue: Int
        var range: ClosedRange<Int>

        func clamped(_ value: Int) -> Int { min(max(value, range.lowerBound), range.upperBound) }

        /// The stored value, clamped; unset reads as the default.
        func stored(in defaults: UserDefaults?) -> Int {
            guard let defaults, defaults.object(forKey: key) != nil else { return defaultValue }
            return clamped(defaults.integer(forKey: key))
        }
    }

    static let simulators = Setting(key: "maxConcurrentSimulators", defaultValue: 2, range: 1...8)
    static let emulators = Setting(key: "maxConcurrentEmulators", defaultValue: 2, range: 1...8)
    static let vms = Setting(key: "maxConcurrentVMs", defaultValue: 2, range: 1...VMPaths.slotCount)
    static let total = Setting(key: "maxBootedDevices", defaultValue: 3, range: 1...16)

    static let maxSimulatorsKey = simulators.key
    static let defaultMaxSimulators = simulators.defaultValue
    static let maxSimulatorsRange = simulators.range
    static let defaultSimulatorGrace: TimeInterval = 300
    static let defaultEmulatorGrace: TimeInterval = 300
    /// Honored only by a debug build, so a check of the grace shutdown needn't wait five minutes.
    static let simulatorGraceEnvironmentKey = "PLUME_SIMULATOR_GRACE_SECONDS"
    static let emulatorGraceEnvironmentKey = "PLUME_EMULATOR_GRACE_SECONDS"

    var maxSimulators: Int
    var maxEmulators: Int
    var maxVMs: Int
    var maxBootedDevices: Int
    var simulatorGrace: TimeInterval
    var emulatorGrace: TimeInterval

    init(
        maxSimulators: Int = simulators.defaultValue,
        maxEmulators: Int = emulators.defaultValue,
        maxVMs: Int = vms.defaultValue,
        maxBootedDevices: Int = total.defaultValue,
        simulatorGrace: TimeInterval = defaultSimulatorGrace,
        emulatorGrace: TimeInterval = defaultEmulatorGrace
    ) {
        self.maxSimulators = maxSimulators
        self.maxEmulators = maxEmulators
        self.maxVMs = maxVMs
        self.maxBootedDevices = maxBootedDevices
        self.simulatorGrace = simulatorGrace
        self.emulatorGrace = emulatorGrace
    }

    init(environment: [String: String]) {
        let defaults = UserDefaultsProjectSettingsSource(environment: environment).defaults
        self.init(
            maxSimulators: Self.simulators.stored(in: defaults),
            maxEmulators: Self.emulators.stored(in: defaults),
            maxVMs: Self.vms.stored(in: defaults),
            maxBootedDevices: Self.total.stored(in: defaults),
            simulatorGrace: Self.grace(environment: environment, key: Self.simulatorGraceEnvironmentKey, default: Self.defaultSimulatorGrace),
            emulatorGrace: Self.grace(environment: environment, key: Self.emulatorGraceEnvironmentKey, default: Self.defaultEmulatorGrace)
        )
    }

    static func storedMaxSimulators(in defaults: UserDefaults?) -> Int { simulators.stored(in: defaults) }
    static func storedMaxEmulators(in defaults: UserDefaults?) -> Int { emulators.stored(in: defaults) }
    static func storedMaxVMs(in defaults: UserDefaults?) -> Int { vms.stored(in: defaults) }
    static func storedMaxBootedDevices(in defaults: UserDefaults?) -> Int { total.stored(in: defaults) }

    static func clampedMaxSimulators(_ value: Int) -> Int { simulators.clamped(value) }

    static func simulatorGrace(environment: [String: String]) -> TimeInterval {
        grace(environment: environment, key: simulatorGraceEnvironmentKey, default: defaultSimulatorGrace)
    }

    private static func grace(environment: [String: String], key: String, default value: TimeInterval) -> TimeInterval {
        #if DEBUG
        if let seconds = environment[key].flatMap(TimeInterval.init), seconds >= 0 { return seconds }
        #endif
        return value
    }

    /// VMs stop on release, so they have no grace.
    var budget: BootBudget {
        BootBudget(
            policies: [
                .simulator: .init(cap: maxSimulators, grace: simulatorGrace),
                .emulator: .init(cap: maxEmulators, grace: emulatorGrace),
                .vm: .init(cap: maxVMs, grace: nil),
            ],
            totalCap: maxBootedDevices
        )
    }

    func cap(of kind: DeviceBootKind) -> Int? { budget.policies[kind]?.cap }
}
