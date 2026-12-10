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

    struct Group: Equatable, Sendable {
        /// Nil for simulators that are neither phone, tablet nor watch.
        var form: SimulatorForm?
        var simulators: [Simulator]
    }

    /// The runtimes a device tab can drive: iPadOS simulators run the iOS runtime. tvOS and visionOS
    /// take input the connection doesn't send.
    static let tabPlatforms: Set<String> = ["iOS", "watchOS"]

    static func isDrivableInTab(_ simulator: Simulator) -> Bool {
        simulator.runtime.split(separator: " ").first.map { tabPlatforms.contains(String($0)) } ?? false
    }

    /// Booted simulators first, then the rest by form, each in simctl's preferred order: phones,
    /// tablets, watches, newest runtime first. Only those a tab can drive are listed.
    static func pickerGroups(_ simulators: [Simulator]) -> (booted: [Simulator], available: [Group]) {
        let sorted = simulators.filter(isDrivableInTab).sorted(by: SimctlDeviceList.preferred)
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
