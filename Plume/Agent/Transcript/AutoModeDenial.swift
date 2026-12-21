import Foundation

/// A tool call auto mode's classifier refused, recognized from the result the
/// CLI writes for it, so the transcript carries it across a relaunch.
nonisolated enum AutoModeDenial {
    /// How the CLI's refusal begins: "Permission for this action was denied by
    /// the Claude Code auto mode classifier. Reason: …".
    static let prefix = "Permission for this action was denied by the Claude Code auto mode classifier"

    /// Only a failed call's result is the CLI speaking; a successful one is
    /// the tool's own output, which may quote the refusal.
    static func blocks(result: String?, isError: Bool) -> Bool {
        isError && matches(result)
    }

    static func matches(_ result: String?) -> Bool {
        guard var text = result?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        if text.hasPrefix(errorTag) { text = String(text.dropFirst(errorTag.count)) }
        return text.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil
    }

    /// The CLI wraps some refused calls' results in this tag.
    private static let errorTag = "<tool_use_error>"
}
