import Foundation

/// What to tell the user about closing the lid, given what the Mac will
/// actually do.
///
/// No power assertion survives a lid close. The one thing that does is the
/// `SleepDisabled` override the `PlumeSleepHelper` daemon sets, so the
/// guidance follows the helper's state rather than the hardware's clamshell
/// keys, which report clamshell mode on an open laptop.
enum LidCloseGuidance: Equatable, Sendable {
    /// Closing the lid sleeps the Mac; the override is off or not yet usable.
    case sleepsOnLidClose
    /// The override is on and approved, and will engage with the next hold.
    case staysAwakeWhileHolding
    /// The override is engaged right now.
    case staysAwakeViaHelper
    /// The helper is registered but waits on Login Items.
    case helperNeedsApproval
    /// The helper has never been registered; the lid sleeps the Mac until it is.
    case helperNotInstalled
    /// The helper failed, with the reason.
    case helperUnavailable(String)
    /// Registered, but the helper does not answer; a reinstall repairs it.
    case helperBroken
    /// Removing or repairing the helper left the Mac unable to sleep.
    case sleepLeftDisabled(String, [SleepHelperAction])
    case changingHelper(SleepHelperChange)
    /// The override would otherwise be in effect, but the Mac is running hot
    /// enough to trip the thermal cutoff.
    case pausedForHeat
    /// Never mode, so nothing to say.
    case notApplicable

    static func resolve(
        mode: KeepAwakeMode,
        wantsLidClosed: Bool,
        override: LidSleepOverrideStatus,
        pausedForHeat: Bool = false
    ) -> LidCloseGuidance {
        // The Mac may not sleep, so say so whatever the mode or the heat.
        if let warning = override.removalWarning {
            return .sleepLeftDisabled(warning, override.actions)
        }
        if let change = override.change { return .changingHelper(change) }

        // Never mode already means the user does not want Plume touching
        // sleep, so lid advice would be noise.
        guard mode != .never else { return .notApplicable }

        if wantsLidClosed, pausedForHeat {
            return .pausedForHeat
        }

        switch override {
        case .engaged:
            return .staysAwakeViaHelper
        case .needsApproval:
            return .helperNeedsApproval
        case .unavailable(let reason):
            return .helperUnavailable(reason)
        case .unresponsive:
            return .helperBroken
        case .ready where wantsLidClosed:
            return .staysAwakeWhileHolding
        case .notRegistered:
            return .helperNotInstalled
        case .ready:
            return .sleepsOnLidClose
        case .sleepLeftDisabled, .kept, .changing:
            return .notApplicable
        }
    }

    /// The one line the panel shows, when there is anything worth saying.
    var note: String? {
        switch self {
        case .staysAwakeWhileHolding, .staysAwakeViaHelper:
            "Connect to your phone hotspot, throw your Mac in your bag, "
                + "and know that \(AppIdentity.displayName) will put it to sleep if it gets too hot."
        case .pausedForHeat:
            "Paused while the Mac is running hot."
        case .helperUnavailable(let reason), .sleepLeftDisabled(let reason, _):
            reason
        case .helperBroken:
            "The sleep helper is broken: it's installed but not responding."
        case .sleepsOnLidClose, .helperNeedsApproval, .helperNotInstalled, .changingHelper, .notApplicable:
            nil
        }
    }

    /// Whether the note reports a helper problem the buttons beside it fix.
    var isWarning: Bool {
        switch self {
        case .helperBroken, .sleepLeftDisabled: true
        default: false
        }
    }

    var actions: [SleepHelperAction] {
        switch self {
        case .helperNotInstalled: [.install]
        case .helperNeedsApproval: [.openLoginItems]
        case .helperBroken: [.repair]
        case .sleepLeftDisabled(_, let actions): actions
        default: []
        }
    }

    /// The change under way, which stands in for the buttons.
    var change: SleepHelperChange? {
        if case .changingHelper(let change) = self { change } else { nil }
    }
}
