import Foundation

/// What simctl lists, read off the main actor for the device picker and device tabs.
nonisolated enum SimulatorCatalog {
    enum Listing: Sendable {
        /// No Xcode with simctl is selected.
        case unavailable
        case failed(String)
        case listed(developerDirectory: String, simulators: [Simulator])
    }

    static func list(environment: any SimulatorEnvironment & Sendable = LiveSimulatorEnvironment()) async -> Listing {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: listNow(environment: environment))
            }
        }
    }

    private static func listNow(environment: SimulatorEnvironment) -> Listing {
        guard let developerDirectory = environment.developerDirectory() else { return .unavailable }
        do {
            let simulators = try environment.simulators(timeout: LiveSimulatorEnvironment.listTimeout, developerDirectory: developerDirectory)
            return .listed(developerDirectory: developerDirectory, simulators: simulators)
        } catch {
            return .failed(Devices.describe(error))
        }
    }

    static func rotate(udid: String, clockwise: Bool) async throws -> DeviceRotation {
        try await withDeveloperDirectory {
            try SimulatorDevice.rotate(udid: udid, clockwise: clockwise, developerDirectory: $0)
        }
    }

    static func setFolded(udid: String, folded: Bool) async throws {
        try await withDeveloperDirectory {
            try SimulatorDevice.setFolded(folded, udid: udid, developerDirectory: $0)
        }
    }

    /// Runs `work` off the main actor, since it blocks.
    private static func withDeveloperDirectory<T: Sendable>(_ work: @escaping @Sendable (String) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    guard let developerDirectory = LiveSimulatorEnvironment().developerDirectory() else {
                        throw SimulatorNativeError("no Xcode with simulators is selected")
                    }
                    return try work(developerDirectory)
                })
            }
        }
    }

    struct Group: Equatable, Sendable {
        /// Nil for simulators that are neither phone, tablet nor watch.
        var form: SimulatorForm?
        var simulators: [Simulator]
    }

    /// Booted simulators first, then the rest by form, each in simctl's preferred order: phones,
    /// tablets, watches, newest runtime first. Only those a tab can drive are listed.
    static func pickerGroups(_ simulators: [Simulator]) -> (booted: [Simulator], available: [Group]) {
        let sorted = simulators.filter(\.isDrivableInTab).sorted(by: SimctlDeviceList.preferred)
        let rest = sorted.filter { !$0.isUp }
        let forms: [SimulatorForm?] = SimulatorForm.allCases + [nil]
        let available = forms.compactMap { form -> Group? in
            let matching = rest.filter { $0.form == form }
            return matching.isEmpty ? nil : Group(form: form, simulators: matching)
        }
        return (sorted.filter(\.isUp), available)
    }
}

extension SimulatorForm {
    nonisolated var groupTitle: String {
        switch self {
        case .phone: "iPhone"
        case .tablet: "iPad"
        case .watch: "Apple Watch"
        }
    }

    nonisolated var symbol: String {
        switch self {
        case .phone: "iphone"
        case .tablet: "ipad"
        case .watch: "applewatch"
        }
    }
}
