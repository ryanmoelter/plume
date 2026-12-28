import Foundation

/// Where the lid-closed override stands, from "no helper" to "in effect".
enum LidSleepOverrideStatus: Equatable, Sendable {
    /// The helper has never been registered with launchd.
    case notRegistered
    /// Registered, and waiting for the user to allow it in Login Items.
    case needsApproval
    /// Approved and reachable, but not currently overriding sleep.
    case ready
    /// `SleepDisabled` is set, so a lid close will not sleep the Mac.
    case engaged
    /// Registration or the helper itself failed, with the reason to show.
    case unavailable(String)
    /// Approved, but the helper has stopped answering, so reinstalling is the
    /// fix to offer.
    case unresponsive
    /// Removing or repairing the helper left `SleepDisabled` set, so the Mac
    /// may not sleep.
    case sleepLeftDisabled(SleepLeftDisabledReason)
    /// An uninstall Plume called off, because sleep is still disabled.
    case kept(heldByAnotherApp: Bool)
    /// `sleepLeftDisabled` is whether sleep was already left disabled before it.
    case changing(SleepHelperChange, sleepLeftDisabled: Bool)

    /// Whether an `apply(true)` can take effect right now.
    var canEngage: Bool { self == .ready || self == .engaged }

    /// Whether the lid setting can be changed. One that is on can always be
    /// turned off, or a failing helper would leave the user no way out.
    func allowsLidToggle(whileOn isOn: Bool) -> Bool { canEngage || isOn }

    var isNotInstalled: Bool {
        switch self {
        case .notRegistered, .sleepLeftDisabled(.noHelper), .sleepLeftDisabled(.installRefused): true
        default: false
        }
    }

    var change: SleepHelperChange? {
        if case .changing(let change, _) = self { change } else { nil }
    }

    /// Whether the Mac may not sleep even with nothing keeping it awake.
    var leavesSleepDisabled: Bool {
        switch self {
        case .sleepLeftDisabled, .kept: true
        case .changing(_, let sleepLeftDisabled): sleepLeftDisabled
        case .notRegistered, .needsApproval, .ready, .engaged, .unavailable, .unresponsive: false
        }
    }

    /// What a removal or repair that went wrong tells the user.
    var removalWarning: String? {
        switch self {
        case .sleepLeftDisabled(.noHelper):
            "Sleep is still turned off on your Mac, and the sleep helper isn't there to turn it back on. "
                + "Install it to let your Mac sleep. You can uninstall it afterward."
        case .sleepLeftDisabled(.installRefused):
            "macOS refused to install the sleep helper, so your Mac still may not sleep. Try installing it again."
        case .sleepLeftDisabled(.needsApproval):
            "Sleep is still turned off on your Mac. "
                + "Allow Plume in Login Items so its sleep helper can turn it back on."
        case .sleepLeftDisabled(.helperNotWorking):
            "Sleep is still turned off on your Mac, and the sleep helper hasn't turned it back on. "
                + "Repair it to let your Mac sleep."
        case .sleepLeftDisabled(.heldByAnotherApp):
            "Sleep is still turned off on your Mac, because another copy of Plume is keeping it awake. "
                + "Quit that copy to let your Mac sleep."
        case .kept(heldByAnotherApp: true):
            "The sleep helper wasn't uninstalled, because another copy of Plume is using it to keep your Mac awake. "
                + "Quit that copy, then uninstall again."
        case .kept(heldByAnotherApp: false):
            "The sleep helper wasn't uninstalled, because it may still be keeping your Mac awake. "
                + "Repair it, then uninstall again."
        case .notRegistered, .needsApproval, .ready, .engaged, .unavailable, .unresponsive, .changing:
            nil
        }
    }

    /// What the user can do about the helper, the most useful first.
    var actions: [SleepHelperAction] {
        switch self {
        case .notRegistered, .sleepLeftDisabled(.noHelper), .sleepLeftDisabled(.installRefused): [.install]
        case .needsApproval, .sleepLeftDisabled(.needsApproval): [.openLoginItems]
        case .unresponsive, .sleepLeftDisabled(.helperNotWorking): [.repair]
        case .kept(heldByAnotherApp: false): [.repair, .uninstall]
        // A repair would replace the helper the other copy is using.
        case .ready, .engaged, .kept(heldByAnotherApp: true): [.uninstall]
        case .sleepLeftDisabled(.heldByAnotherApp), .unavailable, .changing: []
        }
    }
}

/// Why nothing has let the Mac sleep again.
enum SleepLeftDisabledReason: Equatable, Sendable {
    case noHelper
    case installRefused
    case needsApproval
    /// Registered, but launchd didn't load it or it couldn't clear the setting.
    case helperNotWorking
    case heldByAnotherApp
}

enum SleepHelperChange: Equatable, Sendable {
    case installing, uninstalling, repairing

    var title: String {
        switch self {
        case .installing: "Installing…"
        case .uninstalling: "Uninstalling…"
        case .repairing: "Repairing…"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .installing: "Installing sleep helper"
        case .uninstalling: "Uninstalling sleep helper"
        case .repairing: "Repairing sleep helper"
        }
    }
}

enum SleepHelperAction: Hashable, Sendable {
    case install, openLoginItems, repair, uninstall

    /// For a control that sits beside the helper's name.
    var shortTitle: String {
        switch self {
        case .install: "Install…"
        case .openLoginItems: "Open Login Items…"
        case .repair: "Repair"
        case .uninstall: "Uninstall"
        }
    }

    var title: String {
        switch self {
        case .install: "Install Sleep Helper…"
        case .openLoginItems: "Open Login Items…"
        case .repair: "Repair Sleep Helper"
        case .uninstall: "Uninstall Sleep Helper"
        }
    }

    var accessibilityLabel: String {
        self == .openLoginItems ? "Open Login Items to allow the sleep helper" : title
    }
}

/// The seam over the privileged helper, so the coordinator and the panel are
/// testable without launchd, root, or a lid.
///
/// `SleepAssertion` covers idle sleep; this covers the one thing no assertion
/// can, which is a lid close. It is a modifier on a hold, never a reason of
/// its own.
@MainActor
protocol LidSleepOverride: AnyObject {
    var status: LidSleepOverrideStatus { get }

    /// Registers the helper if it never was. Registration pushes a System
    /// Settings prompt, so callers do this only once the user has asked.
    func ensureRegistered()

    /// Removes the helper from launchd once it has released the override. A
    /// helper that may still be disabling sleep is kept, and reads `.kept`.
    /// Installing, uninstalling and reinstalling each do nothing while another
    /// of them is under way, which reads `.changing`.
    func unregister()

    /// Unregisters and registers again, keeping the approval. For a helper
    /// launchd has stopped serving.
    func reinstall()

    /// Sets or clears the override. Idempotent, like `SleepAssertion.apply`.
    func apply(_ engaged: Bool)

    /// Re-reads registration state, for the panel opening or the app coming
    /// back from System Settings.
    func refreshStatus()

    /// Asks a registered helper once whether it answers, reading
    /// `.unresponsive` if it does not. For the panel or Settings opening.
    func verifyReachable()
}
