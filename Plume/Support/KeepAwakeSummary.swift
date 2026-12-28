import Foundation

/// The one line that says whether the Mac can sleep, for the panel and the
/// sidebar row's tooltip.
enum KeepAwakeSummary: Equatable, Sendable {
    case mayNotSleep
    case keepingAwake
    case off
    case canSleep(String)

    static func resolve(
        mode: KeepAwakeMode,
        isHolding: Bool,
        override: LidSleepOverrideStatus,
        offReason: KeepAwakeOffReason?,
        hasReasons: Bool
    ) -> KeepAwakeSummary {
        if isHolding { return .keepingAwake }
        if override.leavesSleepDisabled { return .mayNotSleep }
        switch mode {
        case .never: return .off
        case .auto where !hasReasons: return .canSleep("No work happening.")
        case .auto, .always: return .canSleep(notHolding(offReason))
        }
    }

    /// Something wanted the Mac awake and it is still not held. On battery
    /// that is the setting; otherwise the request itself failed, which the
    /// panel should not dress up as a choice.
    private static func notHolding(_ reason: KeepAwakeOffReason?) -> String {
        switch reason {
        case .battery: "Your Mac is on battery."
        case .batteryLow(let percent): "Battery is at \(percent)%."
        case .refused, nil: "macOS refused."
        }
    }

    static func tooltip(isHolding: Bool, override: LidSleepOverrideStatus, offReason: KeepAwakeOffReason?) -> String {
        if isHolding {
            return override == .engaged ? "Keeping your Mac awake, even with the lid closed" : "Keeping your Mac awake"
        }
        if override.leavesSleepDisabled { return "Your Mac may not sleep" }
        return switch offReason {
        case .battery: "Your Mac can sleep while on battery"
        case .batteryLow(let percent): "Your Mac can sleep while below \(percent)% battery"
        case .refused, nil: "Your Mac can sleep"
        }
    }
}
