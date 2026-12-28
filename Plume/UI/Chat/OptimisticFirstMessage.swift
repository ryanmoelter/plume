import Foundation
import Observation
import SwiftUI

/// The first message of a conversation, held in memory from the moment it is
/// sent until the transcript on disk contains it.
///
/// Launching an agent is fire-and-forget: `AgentLauncher` returns before the
/// process exists, and Claude Code writes nothing until the session is up. The
/// window between the two is long enough to read as the app ignoring the
/// message, so the conversation opens immediately with this standing in for
/// the line that is about to be written.
nonisolated struct OptimisticFirstMessage: Equatable {
    let text: String
    let sentAt: Date
    /// A failure that happened while this message was the only thing on
    /// screen. It belongs in the conversation rather than in a full-pane
    /// state, which would throw away the message the user just wrote.
    var failure: ChatStartFailure?

    init(text: String, sentAt: Date = Date(), failure: ChatStartFailure? = nil) {
        self.text = text
        self.sentAt = sentAt
        self.failure = failure
    }

    /// The id given to the synthesized message. Stable for the life of the
    /// pending message so the list is not asked to re-identify a row that has
    /// not changed.
    static let messageID = "plume.optimistic.first-message"

    var message: ChatMessage {
        ChatMessage(
            id: Self.messageID,
            role: .user,
            blocks: OptimisticRow.blocks(text: text),
            timestamp: sentAt
        )
    }

    var noticeMessage: ChatMessage? {
        guard let failure else { return nil }
        return ChatMessage(
            id: "\(Self.messageID).failure",
            role: .notice,
            blocks: [.notice(ChatNotice(
                kind: .error,
                title: failure.title,
                detail: failure.detail
            ))],
            timestamp: nil
        )
    }

    /// This message while `session` holds it after a failed start: only the
    /// failure, because the queue shows the message.
    @MainActor func heldBack(by session: (any AgentSession)?) -> Self {
        guard let session, session.hasExited, let failure = session.startFailure, session.holdsOpeningMessage
        else { return self }
        return withdrawn(showing: failure)
    }

    var isBlank: Bool { text.allSatisfy(\.isWhitespace) }

    /// The failure alone, for a message that is shown elsewhere or was taken back.
    fileprivate func withdrawn(showing failure: ChatStartFailure?) -> Self {
        OptimisticFirstMessage(text: "", sentAt: sentAt, failure: failure)
    }

    /// Whether `messages` already carries this message, which is what retires
    /// it. A first turn merged with another queued message opens with this
    /// text followed by a blank-line paragraph break.
    func isSettled(by messages: [ChatMessage]) -> Bool {
        guard !isBlank else { return true }
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return messages.contains { message in
            OptimisticRow.carries(message, text: text)
                || (message.role == .user && !wanted.isEmpty && message.prose.hasPrefix(wanted + "\n\n"))
        }
    }
}

/// What an optimistic row draws, and how a transcript row is recognized as
/// its copy. Shared by the first message and every message sent after it.
nonisolated enum OptimisticRow {
    /// The id prefix every optimistic row carries, so the list can tell a
    /// row changing hands from one leaving.
    static let idPrefix = "plume.optimistic."

    static func isOptimistic(messageID: String) -> Bool {
        messageID.hasPrefix(idPrefix)
    }

    /// Classified the way `TranscriptParser` classifies the line it is
    /// standing in for, so a `!` command renders as one here too rather than
    /// showing its wrapper tags as prose until the transcript catches up. A
    /// slash command takes the form Claude Code will record it in, so the
    /// row does not change shape when the transcript takes over. Images
    /// follow the text, as the parser puts them.
    static func blocks(text: String, images: [ChatImage] = []) -> [ChatBlock] {
        var blocks: [ChatBlock] = []
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            var kind = InjectedContent.classify(text: text, isMeta: false)
            if kind == .userMessage { kind = InjectedContent.typedSlashCommand(text) ?? kind }
            blocks.append(kind.isUserProse ? .markdown(kind.bodyText(text)) : .injected(kind, text: text))
        }
        return blocks + images.map(ChatBlock.image)
    }

    /// Whether `message` is the transcript's copy of a line that sent
    /// `text`. Compared on trimmed text because the parser reconstructs the
    /// line from the transcript's own content blocks rather than echoing what
    /// was sent, and only against user rows, so an assistant quoting the
    /// text back never counts as the line arriving.
    ///
    /// A slash command needs its own comparison: Claude Code, not Plume,
    /// expands what was sent into the `<command-name>`/`<command-args>` the
    /// transcript records, so the wire text sent optimistically never equals
    /// what comes back — unlike a `!` command, which Plume itself wraps
    /// before sending and so already matches its own transcript form.
    ///
    /// Text-only, so a message of images alone matches any user row of
    /// images alone.
    static func carries(_ message: ChatMessage, text: String) -> Bool {
        guard message.role == .user else { return false }
        let wanted = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else {
            return message.prose.isEmpty && message.injectedText.isEmpty
                && message.blocks.contains { if case .image = $0 { true } else { false } }
        }
        if message.prose == wanted || message.injectedText == wanted { return true }
        guard let slashCommandText = message.slashCommandText else { return false }
        // Collapsed rather than exact: the reconstruction always joins
        // the command and its arguments with one space, but what was
        // typed may have run several together.
        return collapsedWhitespace(slashCommandText) == collapsedWhitespace(wanted)
    }

    /// Whether `piece` opens an optimistic message: a user row's piece whose
    /// id path is all zeros past the message id. The first message's
    /// failure notice is a notice, not the message.
    @MainActor static func isFirstPiece(_ piece: ChatPiece) -> Bool {
        guard piece.role == .user, isOptimistic(messageID: piece.messageID),
              piece.id.hasPrefix(piece.messageID + "/") else { return false }
        return piece.id.dropFirst(piece.messageID.count + 1).split(separator: "/").allSatisfy { $0 == "0" }
    }

    /// The text an optimistic row was drawn from, as `carries` compares it.
    static func text(of row: ChatMessage) -> String {
        row.prose.isEmpty ? row.injectedText : row.prose
    }

    private static func collapsedWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// Each tab's pending first message. Held outside the chat view because a
/// task started from Home sends before its chat mounts, and a task switch
/// unmounts the chat while the launch is still in flight.
@MainActor
@Observable
final class PendingFirstMessageStore {
    static let shared = PendingFirstMessageStore()

    private var messagesByTab: [UUID: OptimisticFirstMessage] = [:]

    func message(forTab tabID: UUID) -> OptimisticFirstMessage? {
        messagesByTab[tabID]
    }

    func set(_ message: OptimisticFirstMessage?, forTab tabID: UUID) {
        messagesByTab[tabID] = message
    }

    /// The message went back to the user, so it no longer shows as sent. An
    /// empty one stays to show the failure beside the composer.
    func withdraw(fromTab tabID: UUID) {
        let message = messagesByTab[tabID] ?? OptimisticFirstMessage(text: "")
        messagesByTab[tabID] = message.withdrawn(showing: message.failure)
    }

    func forget(tabID: UUID) {
        messagesByTab.removeValue(forKey: tabID)
    }
}

nonisolated extension ChatMessage {
    /// The message's plain prose, ignoring tool calls, thinking and injected
    /// content — what a user actually typed, when a user typed it.
    var prose: String {
        blocks
            .compactMap { block in
                if case .markdown(let text) = block { return text }
                return nil
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

nonisolated extension ChatMessage {
    /// The text of an injected line — a `!` command among them — which
    /// carries no prose to match a pending message against.
    var injectedText: String {
        blocks
            .compactMap { block in
                if case .injected(_, let text) = block { return text }
                return nil
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A slash command's line, reconstructed as `/command args` — the same
    /// text its marker shows, and what the user typed before Claude Code
    /// expanded it into `<command-name>`/`<command-args>`.
    var slashCommandText: String? {
        blocks.lazy.compactMap { block -> String? in
            guard case .injected(let kind, _) = block else { return nil }
            return kind.slashCommandLine?.line
        }.first
    }
}

/// Keeps the pending first message in step with the transcript and with a
/// failed start.
///
/// Both are state writes, so they happen on change rather than during a
/// render: writing observable state from `body` invalidates the render that
/// made the write and spins. It is one modifier rather than two `onChange`
/// calls because `ChatTabView.body`'s chain is already at the type-checker's
/// limit, and two more push it over.
struct OptimisticFirstMessageTracking: ViewModifier {
    let messages: [ChatMessage]
    let startFailure: ChatStartFailure?
    /// Retires the forked history this tab opened on, for the same reason and
    /// on the same signal: the transcript now carries what was standing in
    /// for it. Carried here because `ChatTabView`'s own modifier chain is at
    /// the type-checker's limit.
    let tabID: UUID
    @Binding var pending: OptimisticFirstMessage?
    /// Releases the session's sent messages the transcript now carries.
    var session: (any AgentSession)?

    func body(content: Content) -> some View {
        content
            // Initial too: a hidden tab is unmounted, so the transcript can
            // catch up while no view is watching.
            .onChange(of: messages, initial: true) { _, arrived in
                InheritedForkHistory.shared.settleIfCarried(by: arrived, tabID: tabID)
                session?.settleSentMessages(against: arrived)
                guard OptimisticChatReconciler.isSettled(transcript: arrived, pending: pending) else { return }
                pending = nil
            }
            // A start that failed with a message in play keeps the
            // conversation and puts the error in it; `startFailureState` still
            // owns the case where there is nothing on screen to attach it to.
            // Initial too: a task started from Home can fail to launch
            // before its chat first mounts.
            .onChange(of: startFailure, initial: true) { _, failure in
                guard pending != nil, pending?.failure != failure else { return }
                pending?.failure = failure
            }
    }
}

/// What the chat should render while sent messages are in flight.
///
/// One rule decides it, and it is what makes a double render impossible: a
/// pending message is dropped the instant the real transcript contains it, and
/// the two are never concatenated without that check. A transcript that has
/// not caught up yet renders its own messages plus the pending ones; the moment
/// a line lands, its pending copy is gone and only the transcript's is left.
/// The first message follows the transcript, and each sent row its anchor
/// (`OptimisticSentMessage.anchorID`).
nonisolated enum OptimisticChatReconciler {
    static func messages(
        transcript: [ChatMessage],
        pending: OptimisticFirstMessage?,
        sent: [OptimisticSentMessage] = []
    ) -> [ChatMessage] {
        var first: [ChatMessage] = []
        if let pending, !pending.isSettled(by: transcript) {
            first = [pending.message] + (pending.noticeMessage.map { [$0] } ?? [])
        } else if let pending, pending.isBlank {
            first = pending.noticeMessage.map { [$0] } ?? []
        }
        let unsettled = OptimisticSentMessage.unsettled(sent, in: transcript)
        guard !unsettled.isEmpty else { return transcript + first }
        let positions = OptimisticSentMessage.transcriptPositions(transcript)
        var anchored: [Int: [ChatMessage]] = [:]
        var trailing: [ChatMessage] = []
        for message in unsettled {
            if let position = message.anchorPosition(in: positions) {
                var row = message.message
                row.isAnchored = true
                anchored[position, default: []].append(row)
            } else {
                trailing.append(message.message)
            }
        }
        var shown: [ChatMessage] = []
        shown.reserveCapacity(transcript.count + first.count + unsettled.count)
        for (position, message) in transcript.enumerated() {
            shown.append(message)
            // The first message was sent before anything anchored here.
            if position == transcript.count - 1 { shown += first }
            shown += anchored[position] ?? []
        }
        if transcript.isEmpty { shown += first }
        return shown + trailing
    }

    /// Whether the pending message has been absorbed and can be released.
    /// A failed start keeps it: there is no transcript coming, and dropping it
    /// would clear the conversation out from under the error explaining it.
    static func isSettled(
        transcript: [ChatMessage],
        pending: OptimisticFirstMessage?
    ) -> Bool {
        guard let pending else { return false }
        guard pending.failure == nil else { return false }
        return pending.isSettled(by: transcript)
    }
}
