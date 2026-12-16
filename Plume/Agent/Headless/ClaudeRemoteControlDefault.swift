import Foundation
import Observation

/// Claude Code's own `remoteControlAtStartup` setting, as the last
/// `initialize` reply reported it in `remote_control_auto_enable`. nil until a
/// reply has said. Persisted so Settings can name it before any `claude` runs.
@Observable
final class ClaudeRemoteControlDefault {
    static let shared = ClaudeRemoteControlDefault()

    private static let key = "claudeRemoteControlAutoEnable"

    private(set) var autoEnable: Bool?
    @ObservationIgnored private let defaults: UserDefaults?

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        autoEnable = defaults?.object(forKey: Self.key) as? Bool
    }

    func record(_ value: Bool) {
        guard value != autoEnable else { return }
        autoEnable = value
        defaults?.set(value, forKey: Self.key)
    }

    nonisolated static func autoEnable(inInitializeReply payload: [String: JSONValue]) -> Bool? {
        payload["remote_control_auto_enable"]?.boolValue
    }
}
