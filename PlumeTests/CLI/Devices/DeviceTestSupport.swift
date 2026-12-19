import Foundation
@testable import Plume

/// adb, the emulator and git as plain data. `boot` brings the AVD up on the next free emulator
/// serial unless `bootFailure` is set.
final class FakeDeviceEnvironment: DeviceEnvironment {
    var hasADB = true
    var deadPIDs: Set<Int32> = []
    func isProcessAlive(_ pid: Int32) -> Bool { !deadPIDs.contains(pid) }
    var clock = Date(timeIntervalSince1970: 1_000_000)
    var devices: [PhysicalDevice] = []
    var runningAVDs: [String: String] = [:]
    var instanceIDs: [String: String] = [:]
    var forms: [String: DeviceForm] = [:]
    var avdList: [String] = []
    var avdForms: [String: DeviceForm] = [:]
    var bootFailure: String?
    var owner: DeviceOwnerInfo? = DeviceOwnerInfo(worktree: "/repo/wt", branch: "feature")
    private(set) var booted: [String] = []
    /// Runs inside `boot`, while the registry lock is free.
    var duringBoot: () -> Void = {}
    var afterDiscovery: () -> Void = {}

    /// Plays adb missing or timing out.
    var adbFailure: String?

    func now() -> Date { clock }
    func adbDevices() throws -> [PhysicalDevice] {
        if let adbFailure { throw CLIFailure(adbFailure) }
        return devices
    }
    /// `ro.serialno` by adb serial; a serial with none plays a failed read.
    var hardwareSerials: [String: String] = [:]
    private(set) var hardwareSerialReads: [String] = []
    func hardwareSerial(of serial: String) -> String? {
        hardwareSerialReads.append(serial)
        return hardwareSerials[serial]
    }
    func emulatorAVDs() -> [String: String] { runningAVDs }
    func emulatorInstanceIDs() -> [String: String] { instanceIDs }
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

    func boot(avd: String, log: (String) -> Void, onDiscovered: (String, String) -> Void) throws -> String {
        booted.append(avd)
        duringBoot()
        if let bootFailure { throw CLIFailure(bootFailure) }
        let taken = Set(devices.map(\.serial))
        let serial = stride(from: 5554, to: 5700, by: 2).map { "emulator-\($0)" }.first { !taken.contains($0) }!
        runningAVDs[serial] = avd
        instanceIDs[serial] = UUID().uuidString
        onDiscovered(serial, instanceIDs[serial]!)
        afterDiscovery()
        devices.append(PhysicalDevice(serial: serial, state: .ready, model: nil))
        return serial
    }

    /// Plays `adb emu kill` failing.
    var shutdownFailure: String?
    var afterShutdown: () -> Void = {}
    private(set) var shutDown: [String] = []

    func shutDownEmulator(serial: String) throws {
        if let shutdownFailure { throw CLIFailure(shutdownFailure) }
        shutDown.append(runningAVDs[serial] ?? serial)
        devices.removeAll { $0.serial == serial }
        runningAVDs[serial] = nil
        instanceIDs[serial] = nil
        afterShutdown()
    }

    func connect(_ serial: String, avd: String? = nil, state: PhysicalDevice.State = .ready, model: String? = nil) {
        devices.append(PhysicalDevice(serial: serial, state: state, model: model))
        if let avd {
            runningAVDs[serial] = avd
            instanceIDs[serial] = UUID().uuidString
        }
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
