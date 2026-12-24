import Foundation

/// What `AgentLauncher.restartHeadless` did with a tab's session.
nonisolated enum HeadlessRestart: Equatable {
    case restarting
    /// No session is running, or the running one has no conversation yet, so
    /// a fresh launch loses nothing.
    case nothingToResume
    /// The session is still running, because a new process could not start.
    case refused(Refusal)

    enum Refusal: Equatable {
        case noFolder
        case missingFolder(path: String)
        case untrustedFolder(path: String)
        case missingCLI

        var message: String {
            let reason = switch self {
            case .noFolder: "it has no folder."
            case .missingFolder(let path): "\(Self.abbreviated(path)) no longer exists."
            case .untrustedFolder(let path): "Claude Code doesn't trust \(Self.abbreviated(path))."
            case .missingCLI: "Claude Code isn't on PATH."
            }
            return "This chat is still running, but can't restart: \(reason)"
        }

        private static func abbreviated(_ path: String) -> String {
            (path as NSString).abbreviatingWithTildeInPath
        }
    }
}
