import Foundation
@testable import Plume

/// adb, the emulator and git as plain data. `boot` brings the AVD up on the next free emulator
/// serial unless `bootFailure` is set.
final class FakeDeviceEnvironment: DeviceEnvironment {
    var clock = Date(timeIntervalSince1970: 1_000_000)
    var devices: [PhysicalDevice] = []
    var runningAVDs: [String: String] = [:]
    var forms: [String: DeviceForm] = [:]
    var avdList: [String] = []
    var avdForms: [String: DeviceForm] = [:]
    var bootFailure: String?
    var owner: DeviceOwnerInfo? = DeviceOwnerInfo(worktree: "/repo/wt", branch: "feature")
    private(set) var booted: [String] = []
    /// Runs inside `boot`, while the registry lock is free.
    var duringBoot: () -> Void = {}

    /// Plays adb missing or timing out.
    var adbFailure: String?

    func now() -> Date { clock }
    func adbDevices() throws -> [PhysicalDevice] {
        if let adbFailure { throw CLIFailure(adbFailure) }
        return devices
    }
    func emulatorAVDs() -> [String: String] { runningAVDs }
    /// Runs inside every `form(of:)`, which reads the live device.
    var duringForm: () -> Void = {}
    func form(of device: PhysicalDevice, avd: String?) -> DeviceForm? {
        duringForm()
        return avd.flatMap { avdForms[$0] } ?? forms[device.serial]
    }
    func avds() throws -> [String] { avdList }
    func avdForm(_ avd: String) -> DeviceForm? { avdForms[avd] }
    func ownerInfo() -> DeviceOwnerInfo? { owner }

    /// Advances the clock, then runs `duringSleep`, which plays whatever happens meanwhile.
    var duringSleep: () -> Void = {}
    private(set) var slept: TimeInterval = 0
    func sleep(_ seconds: TimeInterval) {
        slept += seconds
        clock = clock.addingTimeInterval(seconds)
        duringSleep()
    }

    func boot(avd: String, log: (String) -> Void) throws -> String {
        booted.append(avd)
        duringBoot()
        if let bootFailure { throw CLIFailure(bootFailure) }
        let port = 5554 + 2 * runningAVDs.count
        let serial = "emulator-\(port)"
        runningAVDs[serial] = avd
        devices.append(PhysicalDevice(serial: serial, state: .ready, model: nil))
        return serial
    }

    func connect(_ serial: String, avd: String? = nil, state: PhysicalDevice.State = .ready, model: String? = nil) {
        devices.append(PhysicalDevice(serial: serial, state: state, model: model))
        if let avd { runningAVDs[serial] = avd }
    }
}

/// simctl as plain data. `boot` and `shutdown` flip the device's state unless a failure is set.
final class FakeSimulatorEnvironment: SimulatorEnvironment {
    var clock = Date(timeIntervalSince1970: 1_000_000)
    var available = true
    var devices: [Simulator] = []
    var listFailure: String?
    var bootFailure: String?
    var shutdownFailure: String?
    private(set) var booted: [String] = []
    private(set) var shutDown: [String] = []
    /// Runs inside `boot`, while the registry lock is free.
    var duringBoot: () -> Void = {}
    /// A failed boot that still brought the device up.
    var bootFailureLeavesBooted = false

    init(available: Bool = true) {
        self.available = available
    }

    func now() -> Date { clock }
    func isAvailable() -> Bool { available }
    private(set) var developerDirectoryLookups = 0
    func developerDirectory() -> String? {
        developerDirectoryLookups += 1
        return available ? "/Fake.app/Contents/Developer" : nil
    }

    var processID: Int32 = 100
    var deadPIDs: Set<Int32> = []
    func isProcessAlive(_ pid: Int32) -> Bool { !deadPIDs.contains(pid) }

    /// The timeout of each list, in order.
    private(set) var listTimeouts: [Duration] = []

    func simulators(timeout: Duration, developerDirectory: String?) throws -> [Simulator] {
        listTimeouts.append(timeout)
        if let listFailure { throw CLIFailure(listFailure) }
        return devices.sorted(by: SimctlDeviceList.preferred)
    }

    func boot(udid: String, developerDirectory: String?, log: (String) -> Void) throws {
        booted.append(udid)
        duringBoot()
        if let bootFailure {
            if bootFailureLeavesBooted { setState(udid, "Booted") }
            throw CLIFailure(bootFailure)
        }
        setState(udid, "Booted")
    }

    func shutdown(udid: String, developerDirectory: String?) throws {
        shutDown.append(udid)
        if let shutdownFailure { throw CLIFailure(shutdownFailure) }
        setState(udid, "Shutdown")
    }

    /// Adds a device; the UDID is `0000000N-…` for readable tests.
    @discardableResult
    func add(
        _ index: Int,
        name: String = "iPhone 16",
        runtime: String = "iOS 18.2",
        deviceType: String? = nil,
        state: String = "Shutdown"
    ) -> String {
        let udid = Self.udid(index)
        let type = deviceType ?? "com.apple.CoreSimulator.SimDeviceType." + name.replacingOccurrences(of: " ", with: "-")
        devices.append(Simulator(udid: udid, name: name, runtime: runtime, deviceType: type, state: state))
        return udid
    }

    func setState(_ udid: String, _ state: String) {
        if let index = devices.firstIndex(where: { $0.udid == udid }) { devices[index].state = state }
    }

    func state(_ udid: String) -> String? { devices.first { $0.udid == udid }?.state }

    static func udid(_ index: Int) -> String { String(format: "%08d-0000-0000-0000-000000000000", index) }
}

func makeDeviceStore() throws -> DeviceRegistryStore {
    DeviceRegistryStore(directory: try makeScratchDirectory() + "/devices")
}

/// Records each request with its socket and answers through `reply`, which may throw to play an
/// app that can't be reached.
final class FakeDeviceAppClient: DeviceAppClient {
    private(set) var sent: [(request: CLIRequest, socket: String)] = []
    var reply: (CLIRequest) throws -> CLIResponse = { _ in .success }

    func send(_ request: CLIRequest, to socket: String) throws -> CLIResponse {
        sent.append((request, socket))
        return try reply(request)
    }
}
