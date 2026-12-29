import Foundation

/// The user-facing app name. A debug build's carries its branch slug, as
/// macOS shows it; executable names, CLI commands and persisted paths stay stable.
nonisolated enum AppIdentity {
    static let displayName =
        Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Plume"
}
