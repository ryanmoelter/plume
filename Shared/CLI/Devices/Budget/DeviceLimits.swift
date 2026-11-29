import Foundation

/// The caps from Settings, read from the app's UserDefaults domain so they apply with the app closed.
nonisolated struct DeviceLimits: Equatable, Sendable {
    static let maxSimulatorsKey = "maxConcurrentSimulators"
    static let defaultMaxSimulators = 2
    static let maxSimulatorsRange = 1...8
    static let defaultSimulatorGrace: TimeInterval = 300
    /// Honored only by a debug build, so a check of the grace shutdown needn't wait five minutes.
    static let simulatorGraceEnvironmentKey = "PLUME_SIMULATOR_GRACE_SECONDS"

    var maxSimulators: Int
    var simulatorGrace: TimeInterval

    init(maxSimulators: Int = defaultMaxSimulators, simulatorGrace: TimeInterval = defaultSimulatorGrace) {
        self.maxSimulators = maxSimulators
        self.simulatorGrace = simulatorGrace
    }

    init(environment: [String: String]) {
        let defaults = UserDefaultsProjectSettingsSource(environment: environment).defaults
        self.init(maxSimulators: Self.storedMaxSimulators(in: defaults), simulatorGrace: Self.simulatorGrace(environment: environment))
    }

    /// The Settings value, clamped; unset reads as the default.
    static func storedMaxSimulators(in defaults: UserDefaults?) -> Int {
        guard let defaults, defaults.object(forKey: maxSimulatorsKey) != nil else { return defaultMaxSimulators }
        return clampedMaxSimulators(defaults.integer(forKey: maxSimulatorsKey))
    }

    static func clampedMaxSimulators(_ value: Int) -> Int {
        min(max(value, maxSimulatorsRange.lowerBound), maxSimulatorsRange.upperBound)
    }

    static func simulatorGrace(environment: [String: String]) -> TimeInterval {
        #if DEBUG
        if let seconds = environment[simulatorGraceEnvironmentKey].flatMap(TimeInterval.init), seconds >= 0 { return seconds }
        #endif
        return defaultSimulatorGrace
    }

    var budget: BootBudget {
        BootBudget(policies: [.simulator: .init(cap: maxSimulators, grace: simulatorGrace)])
    }
}
