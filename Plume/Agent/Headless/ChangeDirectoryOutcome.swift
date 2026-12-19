import Foundation

/// The CLI's answer to a `set_cwd` control request.
nonisolated enum ChangeDirectoryOutcome: Equatable {
    /// `cwd` is the realpath the session now runs in.
    case moved(cwd: String)
    /// Claude Code doesn't trust `directory`, a realpath. Resending with it as
    /// `trusted_directory` moves there, and trusts `trustRoot` instead when
    /// there is one: the main checkout of a linked worktree.
    case needsTrust(directory: String, trustRoot: String? = nil)
    /// `reason` is the CLI's code, such as `busy`, `not_found` or
    /// `not_a_directory`; `message` is its sentence for a person.
    case rejected(reason: String, message: String)
    case failed(String)

    static let busyReason = "busy"

    init(response: ControlResponse) {
        if response.isError {
            self = .failed(response.errorMessage ?? "Claude Code couldn't change the folder.")
            return
        }
        let payload = response.payload
        switch payload["status"]?.stringValue {
        case "ok":
            guard let cwd = payload["cwd"]?.stringValue?.trimmedNonEmpty else {
                self = .failed("Claude Code moved without saying where.")
                return
            }
            self = .moved(cwd: cwd)
        case "needs_trust":
            guard let directory = payload["directory"]?.stringValue?.trimmedNonEmpty else {
                self = .failed("Claude Code asked for trust without naming the folder.")
                return
            }
            self = .needsTrust(directory: directory, trustRoot: payload["trust_root"]?.stringValue?.trimmedNonEmpty)
        case "rejected":
            let reason = payload["reason"]?.stringValue ?? ""
            let message = payload["message"]?.stringValue?.trimmedNonEmpty
                ?? "Claude Code refused to change the folder\(reason.isEmpty ? "" : " (\(reason))")."
            self = .rejected(reason: reason, message: message)
        default:
            self = .failed("Claude Code sent an answer Plume doesn't recognize.")
        }
    }
}
