import Foundation
import IOKit

// Compiled into both the app and the PlumeSleepHelper tool. The helper gets it
// through an explicit build-file reference in project.pbxproj, since the
// synchronized group only covers the app target.

/// The Mach service the privileged helper listens on, and its launchd label.
nonisolated let sleepHelperServiceName = "com.ryanmoelter.Plume.SleepHelper"

/// The launchd plist inside `Contents/Library/LaunchDaemons`.
nonisolated let sleepHelperPlistName = "com.ryanmoelter.Plume.SleepHelper.plist"

/// Both sides check the other's code signature against this team.
nonisolated let sleepHelperTeamID = "U6J478KTGV"

/// How often the app renews its lease while the override is engaged. The
/// helper clears the override after three missed renewals, so a wedged app
/// cannot leave the Mac unable to sleep.
nonisolated let sleepHelperHeartbeatInterval: TimeInterval = 30
nonisolated let sleepHelperLeaseTimeout: TimeInterval = 90

/// The helper's reply to an engage while another install holds the override.
/// The app also matches it, to ask again sooner than after a real failure.
nonisolated let sleepHelperHeldByAnotherApp = "Another copy of Plume is keeping your Mac awake"

/// The helper's reply to a release while another client holds the override.
/// Helpers through 0.23.0-beta.3 send the same text.
nonisolated let sleepHelperReleaseRefused = "another client holds the override"

/// The longest a refused app waits before it asks for the override again.
nonisolated let sleepHelperRefusalRetryCap: TimeInterval = 10
/// How long after a release the helper sleeps a shut lid while a refused app
/// may still ask, which outlasts that app's next retry.
nonisolated let sleepHelperContendedSleepDelay: TimeInterval = sleepHelperRefusalRetryCap + 2

/// What the root helper does on Plume's behalf: flip `SleepDisabled` on
/// `IOPMrootDomain`, the one setting powerd consults on a lid close.
///
/// An app and a helper from different releases talk to each other after an
/// in-place update, so a reply keeps its meaning for the older side.
@objc nonisolated protocol SleepHelperProtocol {
    /// Engaging replies `(true, nil)` once the override is in effect, or false
    /// and the reason. Helpers through 0.23.0-beta.3 read the setting back before
    /// powerd had applied it, so `(false, nil)` from one means it took the lease.
    func setSleepDisabled(_ disabled: Bool, reply: @escaping @Sendable (Bool, String?) -> Void)
    /// Clears the override and, when `sleepIfLidClosed` is set and the lid is
    /// shut, sleeps the Mac: powerd does not revisit a lid that closed while
    /// sleep was disabled. The app passes false when an external display is
    /// attached, because a shut lid is then clamshell mode, not a bag.
    func releaseOverride(sleepIfLidClosed: Bool, reply: @escaping @Sendable (Bool, String?) -> Void)
    func currentState(reply: @escaping @Sendable (Bool) -> Void)
    func heartbeat(reply: @escaping @Sendable (Bool) -> Void)
    /// The `CFBundleVersion` and path of the app bundle the helper launched
    /// from, each empty if it could not be read. Helpers through 0.13.0 lack
    /// this method and drop the connection that asks.
    func helperBuild(reply: @escaping @Sendable (_ build: String, _ bundlePath: String) -> Void)
}

/// A flag on `IOPMrootDomain`, which needs no root to read. Nil when unset.
nonisolated func rootDomainFlag(_ key: String) -> Bool? {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard root != IO_OBJECT_NULL else { return nil }
    defer { IOObjectRelease(root) }
    return IORegistryEntryCreateCFProperty(root, key as CFString, kCFAllocatorDefault, 0)?
        .takeRetainedValue() as? Bool
}

/// The app bundle whose `Contents/MacOS` holds `executable`.
nonisolated func appBundle(containingExecutable executable: URL) -> URL {
    executable.resolvingSymlinksInPath()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

/// The kernel's absolute path, since launchd passes the helper a
/// bundle-relative argv[0]. Works on a root process without root.
nonisolated func executableURL(ofProcess pid: pid_t) -> URL? {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
    return URL(fileURLWithPath: String(cString: buffer))
}

nonisolated func appBundleBuild(containingExecutable executable: URL) -> String? {
    let infoPlist = appBundle(containingExecutable: executable).appendingPathComponent("Contents/Info.plist")
    return NSDictionary(contentsOf: infoPlist)?["CFBundleVersion"] as? String
}
