import Foundation

nonisolated enum AgentDelivery {
    case sent
    case queued
}

/// The messages the user took off one queue, so whoever queued one can tell it
/// never went to the agent.
struct QueueWithdrawals {
    /// Outlives the session, since a relaunch carries the queue over. A session
    /// that started with a queue of its own has another.
    let queueID = UUID()
    /// Oldest first.
    private(set) var messages: [[UserContentBlock]] = []

    /// A message removed for any other reason is on its way elsewhere, such as
    /// into the turn that resumes the chat.
    mutating func record(_ message: [UserContentBlock], _ reason: HostMessageReturn) {
        if reason == .withdrawnByUser { messages.append(message) }
    }
}

/// One agent conversation, however Plume happens to be talking to it.
///
/// The chat UI renders against this rather than a concrete session, so a tab
/// running Claude Code and a tab running Codex share every view. Each CLI
/// speaks its own protocol behind its own implementation; nothing here
/// describes a wire format.
///
/// Launching is deliberately absent: the arguments differ per CLI, so
/// `AgentLauncher` starts a session through its concrete type and only the
/// running conversation is shared.
@MainActor
protocol AgentSession: AnyObject, Observable {
    var tabID: UUID { get }
    var taskID: UUID { get set }
    var processIdentifier: Int32? { get }

    /// The CLI's own identifier for the conversation, persisted to the tab so
    /// a relaunch can resume it.
    var sessionID: String? { get }
    var turnProgress: CodexTurnProgress? { get }
    var isWorking: Bool { get }
    var hasExited: Bool { get }
    var exitStatus: Int32? { get }

    /// Requests waiting on the user. Never auto-answered: an unanswered
    /// request stalls its tool call indefinitely, which is the whole reason
    /// the approval UI must exist.
    var pendingPermissions: [PendingPermission] { get }

    var streamingText: String { get }
    var streamingThinking: String { get }

    /// Nil where the CLI reports usage in tokens only, which hides the cost
    /// readout rather than showing a zero.
    var sessionCostUSD: Double? { get }
    var contextWindow: Int? { get }
    var contextUsedTokens: Int? { get }
    var nominalContextWindow: Int? { get }
    var slashCommands: [SlashCommand] { get }
    var lastError: String? { get }
    var startFailure: ChatStartFailure? { get }

    var permissionMode: PermissionMode? { get }
    var model: AgentModel? { get }
    var effort: AgentEffort? { get }
    var hasReportedModeAndModel: Bool { get }

    var queuedMessages: [[UserContentBlock]] { get }
    /// One per entry of `queuedMessages`, stable while the entry waits.
    var queuedMessageIDs: [UUID] { get }
    /// Handed on with the queue when a relaunch replaces the session.
    var queueWithdrawals: QueueWithdrawals { get set }
    /// Messages written to the CLI that its transcript does not carry yet.
    var sentMessages: [OptimisticSentMessage] { get }
    /// Releases the sent messages `transcript` now carries.
    func settleSentMessages(against transcript: [ChatMessage])

    /// Whether the CLI can propose a plan for approval. False hides the plan
    /// dock outright — a CLI without the concept never produces one, and an
    /// approval control that cannot fire reads as broken.
    var supportsPlanApproval: Bool { get }
    /// Whether user-facing Send Now controls are available for this session.
    /// False hides the queued-message Send now button and disables the menu
    /// command and shortcut.
    var supportsSendNow: Bool { get }
    var supportsSteering: Bool { get }
    var canSteer: Bool { get }
    var isSteering: Bool { get }
    var isRemotelyControlled: Bool { get }

    func stop()
    @discardableResult func submit(blocks: [UserContentBlock]) -> AgentDelivery
    func submit(text: String)
    func steer(blocks: [UserContentBlock]) async -> Bool
    func steer(text: String) async -> Bool
    /// `reason` goes with the host messages it hands back.
    @discardableResult func removeQueuedMessage(at index: Int, _ reason: HostMessageReturn) -> [UserContentBlock]?
    func canEditQueuedMessage(at index: Int) -> Bool
    /// Sends every queued message and `blocks`, last, as one message. With no
    /// turn running it starts a turn. Mid-turn, Claude Code joins it to the
    /// running turn; Codex ends that turn first.
    func sendNow(appending blocks: [UserContentBlock])
    func interrupt()
    func setPermissionMode(_ mode: PermissionMode)
    func setModel(_ newModel: AgentModel)
    func setEffort(_ newEffort: AgentEffort)
    func resolve(_ permission: PendingPermission, with decision: PermissionDecision)
    func resolve(_ permission: PendingPermission, with option: PermissionDecisionOption)
    func resolve(_ permission: PendingPermission, accepting suggestion: PermissionSuggestion)
    func approvePlan(_ permission: PendingPermission)
    func approvePlan(_ permission: PendingPermission, feedback: String)
    func answer(_ permission: PendingPermission, answers: [String: String])
}

extension AgentSession {
    var withdrawnQueuedMessages: [[UserContentBlock]] { queueWithdrawals.messages }

    /// Takes a message off the queue for the user.
    @discardableResult func removeQueuedMessage(at index: Int) -> [UserContentBlock]? {
        let queue = AgentLauncher.queue(of: self)
        if hasExited, queue.indices.contains(index), queue[index].opensChat {
            PendingFirstMessageStore.shared.withdraw(fromTab: tabID)
        }
        return removeQueuedMessage(at: index, .withdrawnByUser)
    }

    /// What the user wrote that waits for a chat that couldn't start, or that
    /// a missing chat never answered.
    var messagesHeldByFailedStart: [[UserContentBlock]] {
        guard hasExited, let startFailure else { return [] }
        guard let claude = self as? HeadlessSession else {
            return AgentLauncher.queue(of: self).compactMap(\.parts.userBlocks)
        }
        guard !claude.hasReportedModeAndModel else { return [] }
        return (startFailure.remedy == .startNewChat ? claude.unansweredMessages : []) + claude.queuedUserMessages
    }

    /// What the user wrote that closing the session would lose.
    var messagesLostByClosing: [[UserContentBlock]] {
        (self as? HeadlessSession)?.messagesLostByClosing ?? AgentLauncher.queue(of: self).compactMap(\.parts.userBlocks)
    }

    var holdsOpeningMessage: Bool { AgentLauncher.queue(of: self).contains(where: \.opensChat) }

    func canEditQueuedMessage(at index: Int) -> Bool {
        queuedMessages.indices.contains(index)
    }

    var isRemotelyControlled: Bool {
        guard !hasExited, let session = self as? HeadlessSession else { return false }
        return session.remoteControl.isOnOrConnecting
    }
    var supportsSendNow: Bool { true }
    var turnProgress: CodexTurnProgress? { nil }
    var supportsSteering: Bool { false }
    var canSteer: Bool { false }
    var isSteering: Bool { false }
    func steer(blocks: [UserContentBlock]) async -> Bool { false }
    func steer(text: String) async -> Bool { await steer(blocks: [.text(text)]) }

    func resolve(_ permission: PendingPermission, with option: PermissionDecisionOption) {
        if option.allowsAction {
            resolve(permission, with: .allow(updatedInput: permission.input))
        } else {
            resolve(permission, with: .deny(message: PlanResolution.denialMessage(reason: "")))
        }
    }

    func resolve(_ permission: PendingPermission, accepting suggestion: PermissionSuggestion) {
        resolve(permission, with: .allow(updatedInput: permission.input, updatedPermissions: [suggestion.raw]))
    }
}
