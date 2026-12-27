import Foundation

/// Why a headless chat never started, in the terms the chat view needs to
/// show it: a headline, the raw reason behind it, and what the user can do.
///
/// `claude -p` that dies before emitting any stream-json leaves nothing on
/// disk, so its last stderr line is the only account of what went wrong.
/// This classifies that line into the few causes worth wording specially and
/// passes everything else through verbatim.
nonisolated struct ChatStartFailure: Equatable {
    /// What the user can do about it, beyond reading the reason.
    enum Remedy: Equatable {
        /// Send the message again; nothing needs fixing first.
        case retry
        /// `claude` has to be installed, or put on the login shell's PATH,
        /// before a retry can work.
        case installCLI
        /// Claude Code has not been told to trust `path`. The user can trust
        /// it from Plume, or answer the folder-trust prompt in a terminal tab.
        case trustDirectory(path: String)
        /// Forking is unavailable in this CLI, so the fix is to redo the
        /// message in place instead — which rides the documented control
        /// plane and needs no flag.
        case redoInstead
        /// Nothing can start this tab: a fork that never launched has no
        /// conversation to reconnect to.
        case closeTab
        /// Nothing to resume, so the tab starts over.
        case startNewChat
    }

    /// Whether the chat shows this in place of the history a fork inherited.
    var replacesInheritedHistory: Bool { remedy == .redoInstead || remedy == .closeTab }

    /// Whether this shows in place of the conversation while there is no
    /// transcript, rather than beside the messages sent into it.
    var replacesConversation: Bool { replacesInheritedHistory || remedy == .startNewChat }

    /// What the conversation's banner says for `error`, which for a failed fork
    /// doesn't mention the fork.
    func bannerText(for error: String) -> String {
        if remedy == .startNewChat { return Self.missingChatBanner }
        return replacesInheritedHistory && error != title ? "\(title). \(error)" : error
    }

    /// The refusal `AgentLauncher` reports when it will not spawn into a
    /// directory Claude Code has no record of trusting.
    static func untrustedDirectory(path: String) -> ChatStartFailure {
        ChatStartFailure(
            title: "This directory isn't trusted",
            detail: "Claude Code needs to ask about \((path as NSString).lastPathComponent) before it can run there, and this chat can't show that prompt.",
            remedy: .trustDirectory(path: path)
        )
    }

    /// Checked before the spawn, whose own error names only the folder's last
    /// component. The full path tells one worktree from another.
    static func missingDirectory(path: String, isFork: Bool = false) -> ChatStartFailure {
        let missing = "\((path as NSString).abbreviatingWithTildeInPath) no longer exists."
        guard !isFork else {
            return ChatStartFailure(
                title: "This conversation couldn't be forked",
                detail: "\(missing) Restore the folder, then fork again.",
                remedy: .closeTab
            )
        }
        return ChatStartFailure(
            title: "This chat's folder is missing",
            detail: "\(missing) Restore the folder to continue this chat.",
            remedy: .retry
        )
    }

    /// The process ended without an error, and without reading the message.
    static let exitedUnread = ChatStartFailure(
        title: "Claude Code couldn't start",
        detail: "Claude Code closed before it read your message.",
        remedy: .retry
    )

    /// The process ended without an error after it may have read the message.
    static let exitedUnanswered = ChatStartFailure(
        title: "Claude Code couldn't start",
        detail: "Claude Code closed before it answered. Your message is back in the composer.",
        remedy: .retry
    )

    /// The process ended without an error, and what it was sent waits for a retry.
    static let exitedUnfinished = ChatStartFailure(
        title: "Claude Code couldn't start",
        detail: "Claude Code closed before it answered.",
        remedy: .retry
    )

    /// A fork that the CLI refused.
    ///
    /// `--resume-session-at` is undocumented, so a CLI upgrade can withdraw
    /// it without warning; `commander` then rejects the whole invocation with
    /// `error: unknown option` before Claude Code runs at all. Both this and a
    /// cut point the session does not contain exit 1 with one stderr line and
    /// no stdout, so a fork that fails this way is reported as a fork rather
    /// than as a chat that mysteriously would not start.
    static func forkUnavailable(detail: String?) -> ChatStartFailure {
        ChatStartFailure(
            title: "This version of Claude Code can't fork a conversation",
            detail: detail,
            remedy: .redoInstead
        )
    }

    static func forkTargetMissing(detail: String?) -> ChatStartFailure {
        ChatStartFailure(
            title: "That message isn't in this conversation",
            detail: detail,
            remedy: .redoInstead
        )
    }

    static func forkFailed(detail: String?) -> ChatStartFailure {
        ChatStartFailure(
            title: "This conversation couldn't be forked",
            detail: detail,
            remedy: .redoInstead
        )
    }

    /// How a fork that died is reported. Checked by a session that knows it
    /// asked for a fork — `classify` cannot tell, since the same line from a
    /// non-forking launch means something else.
    ///
    /// Every outcome is `.redoInstead`, including a line neither known mode
    /// matches, since forking again would usually be refused the same way.
    static func forkRefusal(error: String?) -> ChatStartFailure {
        guard let error = error?.trimmingCharacters(in: .whitespacesAndNewlines),
              !error.isEmpty else { return .forkFailed(detail: nil) }
        if lacksCutFlag(error) { return .forkUnavailable(detail: error) }
        if lacksCutTarget(error) { return .forkTargetMissing(detail: error) }
        return .forkFailed(detail: error)
    }

    /// Whether a fork died refusing its `--resume-session-at` cut, which the
    /// same fork without the cut would not.
    static func refusesCut(error: String?) -> Bool {
        guard let error else { return false }
        return lacksCutFlag(error) || lacksCutTarget(error)
    }

    private static func lacksCutFlag(_ error: String) -> Bool {
        let lowered = error.lowercased()
        return lowered.contains("unknown option") && lowered.contains("resume-session-at")
    }

    private static func lacksCutTarget(_ error: String) -> Bool {
        error.lowercased().contains("no message found with message.uuid")
    }

    let title: String
    /// The raw line behind the headline, shown verbatim. Nil when the title
    /// already says everything.
    let detail: String?
    let remedy: Remedy
    /// Whether to offer a new chat beside `remedy`, for a conversation that
    /// may never reopen.
    var offersNewChat = false

    /// Nil when the session is healthy or stopped cleanly: only a nonzero
    /// exit with something to say is worth interrupting the empty state for.
    ///
    /// `exitStatus` is nil for a launch that threw before the process ran,
    /// which is still a failure — the thrown error is in `error`.
    static func classify(error: String?, exitStatus: Int32?, provider: AgentProviderKind = .claudeCode) -> ChatStartFailure? {
        let name = provider.displayName
        let command = provider.cliCommand
        if let exitStatus, exitStatus == 0 { return nil }
        guard let error = error?.trimmingCharacters(in: .whitespacesAndNewlines), !error.isEmpty else {
            guard let exitStatus else { return nil }
            return ChatStartFailure(
                title: "\(name) exited unexpectedly",
                detail: "Exit status \(exitStatus).",
                remedy: .retry
            )
        }
        if isCommandNotFound(error, command: command) {
            return ChatStartFailure(
                title: "\(name) isn't on PATH",
                detail: error,
                remedy: .installCLI
            )
        }
        if isMissingSession(error) { return missingChat }
        return ChatStartFailure(title: "\(name) couldn't start", detail: error, remedy: .retry)
    }

    /// The transcript is gone, or was never written, as with an unused fork.
    static let missingChat = ChatStartFailure(
        title: "This chat is no longer saved",
        detail: "Claude Code may have deleted it. It deletes chats that haven't been used for a while. See how long it keeps them in Settings\u{00A0}▸\u{00A0}Agents.",
        remedy: .startNewChat
    )

    static let unsentNotice = "Your message wasn't sent. Start New Chat puts it back in the composer."

    /// Says that `queue` waits for the chat to start, counting only what the
    /// user wrote if they wrote any of it. Nil for a queue that holds only
    /// Plume's own continue. A chat that may never reopen `offersNewChat`,
    /// which returns only what the user wrote.
    @MainActor static func heldNotice(for queue: [QueuedMessage], offersNewChat: Bool = false) -> String? {
        let waiting = queue.filter { !$0.isPlumesOwn }
        guard !waiting.isEmpty else { return nil }
        let written = waiting.count { $0.parts.userBlocks != nil }
        let when = offersNewChat ? "if this chat reopens" : "when this chat starts"
        func returning(_ them: String) -> String {
            offersNewChat ? " Start New Chat puts \(them) back in the composer." : ""
        }
        return switch (written, waiting.count) {
        case (1, _): "Your message hasn't been sent. It sends \(when)." + returning("it")
        case (2..., _): "Your \(written) messages haven't been sent. They send \(when)." + returning("them")
        case (_, 1): "A queued message is waiting. It sends \(when)."
        default: "\(waiting.count) queued messages are waiting. They send \(when)."
        }
    }

    /// Said over a conversation still on screen.
    static let missingChatBanner = "This chat is no longer saved, so Claude can't continue it. Copy anything you need before you start a new chat."

    /// The CLI's line for a session with no transcript on disk.
    static func isMissingSession(_ error: String) -> Bool {
        error.localizedCaseInsensitiveContains("no conversation found with session ID")
    }

    /// Whether the agent refused because of the sign-in or the network, which
    /// a new chat wouldn't get past either. ACP has a code for a missing
    /// conversation and one for a missing sign-in, though an agent may send the
    /// second for either. Anything else goes by the wording.
    static func isSignInOrConnectionProblem(_ error: String, code: Int? = nil) -> Bool {
        if code == ACPRPC.ErrorCode.resourceNotFound { return false }
        let wording = agentWording(in: error)
        if wording.contains(signInOrConnectionWording) { return true }
        return code == ACPRPC.ErrorCode.authenticationRequired && !wording.contains(lostConversationWording)
    }

    /// The error in lowercase without the paths and quoted names in it, which
    /// can hold any word. A JSON error is read for its message and codes.
    private static func agentWording(in error: String) -> String {
        jsonMessage(in: error)
            .replacing("\u{2019}", with: "'")
            .replacing("_", with: " ")
            .lowercased()
            .replacing(/"([^"]*)"|`([^`]*)`/) { match in
                let quoted = match.1 ?? match.2 ?? ""
                return quoted.hasPrefix("agy ") ? " \(quoted) " : " "
            }
            .replacing(/\S*\/\S*/) { match in
                let words = match.0.split(separator: "/", omittingEmptySubsequences: false)
                return words.allSatisfy(connectionWords.contains) ? words.joined(separator: " ") : " "
            }
    }

    /// Words written with a slash between them, as in "network/connection".
    private static let connectionWords: Set<Substring> = ["network", "connection", "internet", "sign-in", "login", "auth"]

    private static func jsonMessage(in error: String) -> String {
        guard let start = error.firstIndex(of: "{"), let end = error.lastIndex(of: "}"), start < end,
              let json = try? JSONDecoder().decode(JSONValue.self, from: Data(error[start...end].utf8))
        else { return error }
        var parts = [String(error[..<start]), String(error[error.index(after: end)...])]
        func read(_ value: JSONValue) {
            if let items = value.arrayValue { return items.forEach(read) }
            for key in ["message", "status", "reason", "detail", "error", "code"] {
                guard let field = value[key] else { continue }
                if let text = field.stringValue {
                    parts.append(text)
                } else if let number = field.intValue {
                    parts.append("code \(number)")
                } else {
                    read(field)
                }
            }
        }
        read(json)
        return parts.joined(separator: " . ")
    }

    private static var signInOrConnectionWording: Regex<Substring> {
        #/
            \b(?:
                sign(?:ed)?[\ \-](?:in|into|out) | log(?:ged)?[\ \-](?:in|into|out)
                | login\ (?:(?:has|is|was)\ )?(?:required|expired|failed|again|to|needed)
                | (?:please|must|(?:need|have)\ to)\ login | agy\ (?:auth|login)
                | (?:re\-?|un)?authenticat\w* | unauthori[sz]ed | credentials? | (?:code|status|http|error)[\ :]+401
                | (?:access|auth|oauth|bearer|refresh|id)\ token
                | token\ (?:has\ |is\ |was\ )?(?:expired|revoked) | (?:expired|revoked)\ token
                | (?:network|connection)(?:error|failed|failure|refused|reset|closed|timeout)?
                | offline | timed\ out | timeout(?:error)? | unreachable
            )\b
        /#
    }

    private static var lostConversationWording: Regex<Substring> {
        #/
            \b(?:conversation|session|chat|thread)\b .{0,80}?
                \b(?:not\ (?:be\ )?found|(?:doesn't|does\ not|no\ longer)\ exists?)\b
            | \b(?:no|unknown|(?:couldn't|could\ not|can't|cannot|unable\ to)\ find)\ (?:\S+\ ){0,2}?
                (?:conversation|session|chat|thread)\b
        /#
    }

    /// The shell's own wording, which differs per shell and per locale of
    /// phrasing: `zsh: command not found: claude`, `sh: claude: command not
    /// found`, `… : No such file or directory`. The command name has to sit
    /// right beside the phrase: another binary can be the missing one, and an
    /// installed CLI names itself in errors about things it couldn't find.
    private static func isCommandNotFound(_ error: String, command: String) -> Bool {
        let name = #"(?:\S*/)?["'`‘’]?\#(NSRegularExpression.escapedPattern(for: command))["'`‘’]?"#
        let phrase = "(?:command not found|no such file or directory|not found)"
        let pattern = #"(?:^|\s)\#(name): \#(phrase)|\#(phrase): \#(name)(?:\s|$)"#
        return error.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }
}
