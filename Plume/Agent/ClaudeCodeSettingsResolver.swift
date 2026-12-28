import Foundation

/// Reads what the user has already configured for the Claude Code CLI itself,
/// so Plume can show the values a launch will actually use rather than a
/// blank control.
///
/// Pure over injected file paths, mirroring `GhosttyConfigLoader`, so
/// resolution is testable without touching the real `~/.claude`.
///
/// The composer resolves these on every render, so each file's parse is kept
/// against its modification date and size: a call costs one `stat` unless the
/// file has changed, and an edit to `~/.claude/settings.json` still shows up
/// without a watcher.
nonisolated enum ClaudeCodeSettingsResolver {
    /// `~/.claude/settings.json`, Claude Code's own settings file.
    static var defaultSettingsPath: String {
        "\(NSHomeDirectory())/.claude/settings.json"
    }

    /// The user-level `model` setting, as written. A project's settings, an
    /// environment variable or a managed policy can override it, so
    /// `ClaudeStartingModel` prefers the CLI's own answer. Claude Code reads
    /// `settings.local.json` only from a project, never from `~/.claude`.
    static func configuredModelID(settingsPath: String = defaultSettingsPath) -> String? {
        settings(inFileAt: settingsPath).model
    }

    static func resolvedDefaultModel(settingsPath: String = defaultSettingsPath) -> AgentModel? {
        configuredModelID(settingsPath: settingsPath).flatMap(AgentModel.recognizing)
    }

    /// `permissions.defaultMode` from the settings file, or nil when the file
    /// is absent, unreadable, malformed, or the key is missing — any of
    /// which means letting the CLI decide for itself. A mode Plume doesn't
    /// offer reads as Manual.
    static func resolvedDefaultPermissionMode(
        settingsPath: String = defaultSettingsPath
    ) -> PermissionMode? {
        settings(inFileAt: settingsPath).permissionsDefaultMode.map(PermissionMode.recognizingChoice)
    }

    /// Nil for `default` and for a mode Plume doesn't offer. The terminal CLI
    /// reads those itself, where a flag would outrank a stricter project
    /// setting or loosen `dontAsk`.
    static func terminalDefaultPermissionMode(settingsPath: String) -> PermissionMode? {
        settings(inFileAt: settingsPath).permissionsDefaultMode.flatMap(PermissionMode.init(rawValue:))
    }

    /// The keys Plume reads from one settings file.
    private struct Settings: Sendable {
        var model: String?
        var permissionsDefaultMode: String?

        static let empty = Settings()
    }

    private struct CacheEntry: Sendable {
        var modificationDate: Date?
        var size: Int
        var settings: Settings
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: CacheEntry] = [:]

    private static func settings(inFileAt path: String) -> Settings {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else {
            return .empty
        }
        let modificationDate = attributes[.modificationDate] as? Date
        let size = (attributes[.size] as? NSNumber)?.intValue ?? 0

        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let entry = cache[path], entry.modificationDate == modificationDate, entry.size == size {
            return entry.settings
        }
        let settings = parse(contentsOf: path)
        cache[path] = CacheEntry(modificationDate: modificationDate, size: size, settings: settings)
        return settings
    }

    private static func parse(contentsOf path: String) -> Settings {
        guard
            let data = FileManager.default.contents(atPath: path),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return .empty
        }
        let permissions = object["permissions"] as? [String: Any]
        return Settings(
            model: object["model"] as? String,
            permissionsDefaultMode: permissions?["defaultMode"] as? String
        )
    }
}
