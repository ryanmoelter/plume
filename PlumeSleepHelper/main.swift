import Foundation
import IOKit
import IOKit.ps
import IOKit.pwr_mgt
import os

// The privileged helper behind "Keep awake with the lid closed". launchd starts
// it on demand when Plume connects to its Mach service, and it runs as root
// because `SleepDisabled` on IOPMrootDomain is root-only.
//
// Crash safety is the whole design. The setting persists across reboots (see
// PowerManagement), so the helper launches at boot and sweeps it clear, clears it
// when the client's connection dies, and drops a lease that goes without
// heartbeats. The worst case after any crash is "awake until the next boot".

let log = Logger(subsystem: "com.ryanmoelter.Plume.SleepHelper", category: "helper")

/// What `pmset disablesleep` calls. Exported from IOKit without a public
/// header. It writes through powerd, which both applies the value and
/// persists it to /Library/Preferences/com.apple.PowerManagement.plist.
@_silgen_name("IOPMSetSystemPowerSetting")
func IOPMSetSystemPowerSetting(_ key: CFString, _ value: CFTypeRef) -> IOReturn

let onlyPlumeMayConnect =
    "anchor apple generic and certificate leaf[subject.OU] = \"\(sleepHelperTeamID)\""
    + " and (identifier \"com.ryanmoelter.Plume\" or identifier \"com.ryanmoelter.Plume.debug\")"

final class PowerManagement: SleepHelperSystem {
    func readSleepDisabled() -> Bool? { rootDomainFlag("SleepDisabled") }

    /// Writing the property straight onto IOPMrootDomain returns
    /// kIOReturnUnsupported even as root; powerd owns it, so this goes through
    /// powerd's setting the way pmset does.
    func writeSleepDisabled(_ disabled: Bool) -> kern_return_t {
        IOPMSetSystemPowerSetting("SleepDisabled" as CFString, disabled ? kCFBooleanTrue : kCFBooleanFalse)
    }

    var isLidClosed: Bool { rootDomainFlag("AppleClamshellState") ?? false }

    /// Clamshell mode (shut lid, external display, still in use) needs the
    /// power adapter, so on battery a shut lid can only mean the Mac is put
    /// away. This is the fallback when no client said which it is.
    var isOnBattery: Bool {
        IOPSGetProvidingPowerSourceType(nil)?.takeRetainedValue() as String? == kIOPMBatteryPowerKey
    }

    func requestSleep() -> kern_return_t {
        let port = IOPMFindPowerManagement(kIOMainPortDefault)
        guard port != IO_OBJECT_NULL else { return KERN_FAILURE }
        defer { IOServiceClose(port) }
        return IOPMSleepSystem(port)
    }

    func wait(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    private func rootDomainFlag(_ key: String) -> Bool? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(root) }
        return IORegistryEntryCreateCFProperty(root, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? Bool
    }
}

let powerManagement = PowerManagement()
let lease = SleepHelperLease(system: powerManagement, log: log)

/// The object each connection talks to. One per connection, so the lease knows
/// who is asking without trusting a caller-supplied identity.
final class ClientSession: NSObject, SleepHelperProtocol {
    let id: SleepHelperLease.Client

    init(connection: NSXPCConnection) {
        id = .init(connection: ObjectIdentifier(connection), process: connection.processIdentifier)
    }

    func setSleepDisabled(_ disabled: Bool, reply: @escaping @Sendable (Bool, String?) -> Void) {
        if disabled {
            lease.engage(for: id, reply: reply)
        } else {
            lease.release(for: id, reason: "client asked", reply: reply)
        }
    }

    func releaseOverride(sleepIfLidClosed: Bool, reply: @escaping @Sendable (Bool, String?) -> Void) {
        lease.release(for: id, reason: "client asked", sleepIfLidClosed: sleepIfLidClosed, reply: reply)
    }

    func currentState(reply: @escaping @Sendable (Bool) -> Void) {
        reply(powerManagement.readSleepDisabled() ?? false)
    }

    func heartbeat(reply: @escaping @Sendable (Bool) -> Void) {
        lease.heartbeat(from: id, reply: reply)
    }

    func helperBuild(reply: @escaping @Sendable (String, String) -> Void) {
        reply(launchedFrom.build, launchedFrom.bundlePath)
    }
}

/// Read once at launch: an in-place update replaces the bundle's Info.plist
/// under a running helper, and the answer must describe the running binary.
let launchedFrom: (build: String, bundlePath: String) = {
    guard let executable = executableURL(ofProcess: getpid()) else { return ("", "") }
    return (
        appBundleBuild(containingExecutable: executable) ?? "",
        appBundle(containingExecutable: executable).path
    )
}()

// `lock` guards `liveConnections`, the only mutable state.
final class ListenerDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var liveConnections = 0

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        let session = ClientSession(connection: connection)
        connection.exportedInterface = NSXPCInterface(with: SleepHelperProtocol.self)
        connection.exportedObject = session
        let clientID = session.id
        lock.withLock { liveConnections += 1 }
        connection.invalidationHandler = { [self] in
            lease.release(for: clientID, reason: "connection invalidated")
            let idle = lock.withLock { liveConnections -= 1; return liveConnections == 0 }
            if idle { exitWhenStillIdle() }
        }
        connection.interruptionHandler = {
            lease.release(for: clientID, reason: "connection interrupted")
        }
        log.notice("accepted connection from pid \(connection.processIdentifier)")
        connection.resume()
        return true
    }

    /// launchd relaunches the helper on the next connection, so exiting once
    /// idle is what lets an upgraded bundle's binary take over.
    private func exitWhenStillIdle() {
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) { [self] in
            guard lock.withLock({ liveConnections == 0 }) else { return }
            lease.checkMustKeepRunning { [self] mustKeepRunning in
                if mustKeepRunning {
                    exitWhenStillIdle()
                } else {
                    log.notice("no clients; exiting")
                    exit(0)
                }
            }
        }
    }
}

// A helper starting up means nobody holds a lease, whatever the setting says.
// launchd runs this at boot too (RunAtLoad), which is what un-sticks a setting
// left behind by a crash or a power loss.
lease.release(for: nil, reason: "launch sweep")
log.notice("helper launched from build \(launchedFrom.build, privacy: .public) at \(launchedFrom.bundlePath, privacy: .public)")

let listener = NSXPCListener(machServiceName: sleepHelperServiceName)
// A malformed requirement raises an Objective-C exception here, which is why
// the string is a constant and never assembled at runtime.
listener.setConnectionCodeSigningRequirement(onlyPlumeMayConnect)
let delegate = ListenerDelegate()
listener.delegate = delegate
listener.resume()
dispatchMain()
