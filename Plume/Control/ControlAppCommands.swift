#if DEBUG
import AppKit

/// `mode` is `light`, `dark` or `system`; without it, `appearance` only reads.
nonisolated struct AppearanceParams: Decodable, Equatable {
    var mode: String?
}

/// `mode` is what the app is forced to, or `system`; `effective` is what it
/// draws in.
nonisolated struct AppearanceResult: Codable, Equatable {
    var mode: String
    var effective: String
}

/// `active: false` gives up the front instead, for the inactive window's look.
nonisolated struct ActivateParams: Decodable, Equatable {
    var active: Bool?
}

nonisolated struct ActivateResult: Codable, Equatable {
    var isActive: Bool
}

enum ControlAppCommands {
    /// Sets `NSApp.appearance`, so one instance can be captured in light and
    /// dark without touching the system's setting. A theme reload applies
    /// `AppAppearance` again and replaces it.
    static func appearance(_ params: AppearanceParams) throws -> AppearanceResult {
        if let mode = params.mode {
            switch mode {
            case "light": NSApp.appearance = NSAppearance(named: .aqua)
            case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
            case "system": NSApp.appearance = nil
            default: throw ControlError.badParams("appearance mode is light, dark or system")
            }
            NSApp.windows.forEach { $0.contentView?.layoutSubtreeIfNeeded() }
        }
        let forced = NSApp.appearance.map(isDark)
        return AppearanceResult(
            mode: forced.map { $0 ? "dark" : "light" } ?? "system",
            effective: isDark(NSApp.effectiveAppearance) ? "dark" : "light"
        )
    }

    /// Brings this instance to the front. Every other command leaves focus
    /// alone; this one exists for captures that need the active window's
    /// colors, and only when the user has allowed the instance to take focus.
    static func activate(_ params: ActivateParams) -> ActivateResult {
        if params.active == false {
            NSApp.deactivate()
        } else {
            NSApp.activate()
            NSApp.windows.first { $0.isVisible && $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        }
        return ActivateResult(isActive: NSApp.isActive)
    }

    private static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }
}
#endif
