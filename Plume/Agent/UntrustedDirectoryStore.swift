import Foundation
import Observation

/// Tabs `AgentLauncher` refused to spawn because Claude Code has not been
/// told to trust their directory — keyed by tab ID, the same shape as
/// `StatusEngine`.
///
/// The chat view reads this to show a message in place of the composer, for
/// a tab whose conversation is empty. A refusal that follows a sent message
/// is reported through the session's own `startFailure` instead, so it lands
/// beside the message rather than replacing it.
@MainActor
@Observable
final class UntrustedDirectoryStore {
    static let shared = UntrustedDirectoryStore()

    private(set) var untrustedPaths: [UUID: String] = [:]
    /// The message a refused launch was carrying. The refusal comes before
    /// any session can queue it, so it is kept here for the retry to send.
    private var refusedMessages: [UUID: [UserContentBlock]] = [:]

    init() {}

    /// `message` is nil for a launch that carried none, such as a resume,
    /// which keeps a message an earlier refusal recorded.
    func markUntrusted(tabID: UUID, path: String, message: [UserContentBlock]? = nil) {
        untrustedPaths[tabID] = path
        if let message, message.hasContent { refusedMessages[tabID] = message }
    }

    func clear(tabID: UUID) {
        untrustedPaths.removeValue(forKey: tabID)
        refusedMessages.removeValue(forKey: tabID)
    }

    func refusedMessage(forTab tabID: UUID) -> [UserContentBlock]? {
        refusedMessages[tabID]
    }

    func path(forTab tabID: UUID) -> String? {
        untrustedPaths[tabID]
    }
}
