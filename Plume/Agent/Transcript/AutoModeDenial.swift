import Foundation

/// A tool call auto mode's classifier refused, recognized from the result the
/// CLI writes for it, so the transcript carries it across a relaunch.
nonisolated enum AutoModeDenial {
    /// From the CLI's "Permission for this action was denied by the Claude
    /// Code auto mode classifier. Reason: …".
    static let marker = "denied by the Claude Code auto mode classifier"

    static func matches(_ result: String?) -> Bool {
        guard let result else { return false }
        return result.range(of: marker, options: .caseInsensitive) != nil
    }
}

extension ToolCall {
    nonisolated var isBlockedByAutoMode: Bool { AutoModeDenial.matches(result) }
}
