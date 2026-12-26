import Foundation

nonisolated enum SimulatorForm: String, Codable, Sendable, CaseIterable {
    case phone
    case tablet
    case watch

    var rotates: Bool { self == .phone || self == .tablet }

    /// From the device type, `com.apple.CoreSimulator.SimDeviceType.iPhone-16`, else the name.
    static func classify(deviceType: String?, name: String) -> SimulatorForm? {
        let text = (deviceType ?? "") + " " + name
        if text.contains("iPhone") { return .phone }
        if text.contains("iPad") { return .tablet }
        if text.contains("Watch") { return .watch }
        return nil
    }
}

/// One device `simctl list devices available` reports.
nonisolated struct Simulator: Equatable, Sendable {
    var udid: String
    var name: String
    /// `iOS 18.2`.
    var runtime: String
    var deviceType: String?
    /// simctl's word: `Booted`, `Shutdown`, `Booting`, `Shutting Down`.
    var state: String

    init(udid: String, name: String, runtime: String, deviceType: String? = nil, state: String) {
        self.udid = udid
        self.name = name
        self.runtime = runtime
        self.deviceType = deviceType
        self.state = state
    }

    var form: SimulatorForm? { SimulatorForm.classify(deviceType: deviceType, name: name) }
    var isBooted: Bool { state == "Booted" }
    /// Booted or on its way, so it holds memory and counts against the cap.
    var isUp: Bool { state == "Booted" || state == "Booting" }
    /// On its way down. Not up, so it never counts against the cap, but it can't boot yet either.
    var isShuttingDown: Bool { state == "Shutting Down" }

    var isDrivableInTab: Bool { Self.isDrivableInTab(runtime: runtime) }

    /// The runtimes a device tab can drive: iPadOS simulators run the iOS runtime. tvOS and visionOS
    /// take input the connection doesn't send.
    static let tabPlatforms: Set<String> = ["iOS", "watchOS"]

    static func isDrivableInTab(runtime: String) -> Bool {
        runtime.split(separator: " ").first.map { tabPlatforms.contains(String($0)) } ?? false
    }
}

/// What a claim asks for besides a UDID.
nonisolated struct SimulatorFilter: Equatable, Sendable {
    var form: SimulatorForm?
    /// `18`, `18.2`, `iOS 18.2` or `iOS-18-2`.
    var runtime: String?

    init(form: SimulatorForm? = nil, runtime: String? = nil) {
        self.form = form
        self.runtime = runtime
    }

    func admits(_ simulator: Simulator) -> Bool {
        if let form, simulator.form != form { return false }
        if let runtime, !Self.runtime(simulator.runtime, matches: runtime) { return false }
        return true
    }

    /// A query naming a platform matches the whole runtime; a bare version matches its version.
    /// Either matches a longer version it prefixes, so `18` matches `iOS 18.2`.
    static func runtime(_ runtime: String, matches query: String) -> Bool {
        func normalized(_ text: String) -> String {
            text.lowercased().replacingOccurrences(of: " ", with: ".").replacingOccurrences(of: "-", with: ".")
        }
        let wanted = normalized(query.trimmingCharacters(in: .whitespaces))
        guard !wanted.isEmpty else { return true }
        let full = normalized(runtime)
        let subject = wanted.first?.isLetter == true ? full : String(full.drop { !$0.isNumber })
        return subject == wanted || subject.hasPrefix(wanted + ".")
    }
}

/// Everything the simulator pool asks of the machine, so tests can fake simctl.
nonisolated protocol SimulatorEnvironment: AnyObject {
    func now() -> Date
    /// The selected Xcode's developer directory, or nil with none. Resolved once per operation and
    /// passed to each call below, so no lookup runs while the registry lock is held.
    func developerDirectory() -> String?
    /// Whether an Xcode with simctl is selected, checked without running simctl.
    func isAvailable() -> Bool
    /// Every available simulator. Throws when simctl can't be run.
    func simulators(timeout: Duration, developerDirectory: String?) throws -> [Simulator]
    var processID: Int32 { get }
    func isProcessAlive(_ pid: Int32) -> Bool
    /// Boots the device and waits until it finishes booting.
    func boot(udid: String, developerDirectory: String?, log: (String) -> Void) throws
    func shutdown(udid: String, developerDirectory: String?) throws
}

nonisolated enum SimctlDeviceList {
    private struct Listing: Decodable {
        var devices: [String: [Device]]
    }

    private struct Device: Decodable {
        var udid: String
        var name: String
        var state: String
        var deviceTypeIdentifier: String?
        var isAvailable: Bool?
    }

    /// `xcrun simctl list devices available --json`, newest runtime first.
    static func parse(_ data: Data) throws -> [Simulator] {
        let listing: Listing
        do {
            listing = try JSONDecoder().decode(Listing.self, from: data)
        } catch {
            throw CLIFailure("couldn't read `simctl list devices` output: \(DeviceRegistryCodec.describe(error))")
        }
        var simulators: [Simulator] = []
        for (runtimeID, devices) in listing.devices {
            let runtime = runtimeName(runtimeID)
            for device in devices where device.isAvailable != false {
                simulators.append(Simulator(
                    udid: device.udid, name: device.name, runtime: runtime, deviceType: device.deviceTypeIdentifier, state: device.state
                ))
            }
        }
        return simulators.sorted(by: preferred)
    }

    /// `com.apple.CoreSimulator.SimRuntime.iOS-18-2` → `iOS 18.2`. A runtime built for one device
    /// carries that device after its version (`iOS-27-2-iPhone19-4`), so the version stops at the
    /// first part that isn't a number.
    static func runtimeName(_ identifier: String) -> String {
        let last = identifier.split(separator: ".").last.map(String.init) ?? identifier
        let parts = last.split(separator: "-").map(String.init)
        let version = parts.dropFirst().prefix { Int($0) != nil }
        guard let platform = parts.first, !version.isEmpty else { return last }
        return platform + " " + version.joined(separator: ".")
    }

    static func version(_ runtime: String) -> [Int] {
        runtime.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
    }

    /// Phones, then tablets, then watches, then the rest; newest runtime first within each.
    static func preferred(_ a: Simulator, _ b: Simulator) -> Bool {
        func rank(_ simulator: Simulator) -> Int {
            switch simulator.form {
            case .phone: 0
            case .tablet: 1
            case .watch: 2
            case nil: 3
            }
        }
        if rank(a) != rank(b) { return rank(a) < rank(b) }
        let (left, right) = (version(a.runtime), version(b.runtime))
        if left != right { return left.lexicographicallyPrecedes(right) == false }
        return a.name == b.name ? a.udid < b.udid : a.name < b.name
    }
}
