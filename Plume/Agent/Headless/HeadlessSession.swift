import Foundation
import os

/// A pending `can_use_tool` request awaiting the user's answer.
struct PendingPermission: Identifiable, Equatable {
    let id: String
    let toolName: String
    let displayName: String
    let input: [String: JSONValue]
    let description: String?
    let decisionReason: String?
    let toolUseID: String?
    /// Set when the call came from a subagent rather than the main thread.
    let agentID: String?
    /// The structured face of an `AskUserQuestion` or `ExitPlanMode`, so the
    /// UI can offer options or a plan instead of raw JSON.
    let interactive: InteractiveToolPayload?
    /// Empty for Claude, whose control protocol always exposes Allow/Deny.
    /// Codex supplies the exact closed decision vocabulary per request.
    var decisions: [PermissionDecisionOption] = []
    /// Claude's "always allow" offers, each accepted on its own with an allow.
    var suggestions: [PermissionSuggestion] = []
    var codexElicitation: CodexElicitationRequest? = nil
    /// The raw configured name of the MCP server `toolName` belongs to.
    var mcpServerName: String? = nil
    /// What the prompt for a child session's start shows, which allowing it approves.
    var startTerms: ChildSessionPermissions.Terms? = nil

    static func == (lhs: PendingPermission, rhs: PendingPermission) -> Bool { lhs.id == rhs.id }
}

struct PermissionDecisionOption: Identifiable, Equatable {
    let id: String
    let label: String
    let allowsAction: Bool
}

/// A `/btw` side question answered from main context, without disturbing the
/// main conversation. It writes nothing to the transcript, so this is the
/// only record of it, and it dies with the session — side questions don't
/// chain, so there is no history to reconstruct on relaunch.
struct SideQuestion: Identifiable, Equatable {
    enum State: Equatable {
        case pending
        case running
        case answered(String)
        case failed(String)
    }

    let id: String
    let question: String
    let askedAt: Date
    var state: State = .pending
    var answeredAt: Date?
    var contextLabel: String?

    var isInProgress: Bool {
        state == .pending || state == .running
    }
}

@MainActor
protocol SideQuestionSession {
    var sideQuestions: [SideQuestion] { get }
    var chippedSideQuestion: SideQuestion? { get }
    func dismissChippedSideQuestion()
}

/// One headless `claude` conversation, driving a tab.
///
/// Holds the process, the control-request bookkeeping, and the live turn
/// state the chat view renders. The transcript on disk remains the source of
/// truth for history; this supplies what a file cannot — pending permissions,
/// streaming text, and quota pushed as events.
@MainActor
@Observable
final class HeadlessSession: AgentSession, SideQuestionSession, StartApprovalAsking {
    let tabID: UUID
    var taskID: UUID

    /// Where the process was launched, so a reported command list can be
    /// remembered against a directory even before the tab reports its own.
    /// It is also the folder `--add-dir` never needs to name.
    @ObservationIgnored private(set) var launchDirectory: String?

    private(set) var sessionID: String?
    private(set) var isWorking = false {
        didSet {
            if isWorking != oldValue { workingSince = isWorking ? Date() : nil }
        }
    }
    /// When the current turn began, nil between turns.
    @ObservationIgnored private(set) var workingSince: Date?
    private(set) var hasExited = false
    private(set) var exitStatus: Int32?

    /// The `--add-dir` folders this process was started with. The CLI has
    /// no way to add or remove one mid-session, so a changed list takes a
    /// restart.
    private(set) var launchAdditionalDirectories: [String] = []
    /// Handed the selection the picker returned to after the CLI refused one.
    @ObservationIgnored var onModelReverted: ((ModelRequests.Selection) -> Void)?
    /// Handed the folders `init` reports beyond the launch list, which the
    /// tab adopts as its own. The process already reaches them, so they join
    /// `launchAdditionalDirectories` too and need no restart.
    @ObservationIgnored var onAdoptDirectories: (([String]) -> Void)?
    /// Fires when the user turns Remote Control on or off, when an enable
    /// Plume sent on its own succeeds, or when it fails for good
    /// (`policy_disabled`, or an error reply to the user's latest request),
    /// with the name it was last asked for under while on. A transient
    /// failure or a process exit records nothing, so a resume reconnects.
    /// Cleared when the session closes, so a late event never writes to the
    /// tab; a restart clears it when it hands the tab to the resumed session.
    @ObservationIgnored var onRemoteControlIntentChanged: ((RemoteControlIntent, String?) -> Void)?
    /// Handed the folders an accepted `addDirectories` suggestion granted.
    /// They join `launchAdditionalDirectories` too, so they take no restart.
    @ObservationIgnored var onGrantDirectories: (([String]) -> Void)?
    /// True while a restart waits for the session to go idle, and after one
    /// failed to launch, until a later idle moment retries it.
    private(set) var isRestartPending = false
    private(set) var hasFailedRestart = false
    /// True from a restart stopping this process until the new one replaces
    /// this session. Messages sent meanwhile queue for the new process.
    private(set) var isRestarting = false
    /// Folders the tab removed, which `init` may still report and must not
    /// be adopted again.
    @ObservationIgnored var declinedDirectories: () -> [String] = { [] }
    /// Returns whether a new process is on its way. False leaves this one
    /// running as if no restart had been asked for.
    @ObservationIgnored private var pendingRestart: (() -> Bool)?
    @ObservationIgnored private var isObservingForRestart = false
    /// Set when a pending restart fires at a turn's end, which is when a
    /// title request falls due. The relaunched session sends it instead.
    @ObservationIgnored private(set) var restartedAtTurnEnd = false
    /// A fork's session has no transcript until its first turn ends, so
    /// resuming it before then fails.
    private var hasCompletedTurn = false
    @ObservationIgnored private(set) var remoteControlName: String?
    /// Only the reply to this request may record an intent, so a late reply
    /// to an older one never overwrites a newer choice.
    @ObservationIgnored private var latestRemoteControlRequestID: String?
    @ObservationIgnored private var enablesRemoteControlIfClaudeDefaultsOn = false
    @ObservationIgnored private let claudeRemoteControlDefault: ClaudeRemoteControlDefault
    /// Whether the CLI has said anything. Until it does, it has read nothing
    /// Plume sent.
    @ObservationIgnored private var hasStarted = false
    @ObservationIgnored private var carriesTurnRecovery = false

    /// Requests waiting on the user. Never auto-answered: an unanswered
    /// request stalls its tool call indefinitely, which is the whole reason
    /// the approval UI must exist.
    private(set) var pendingPermissions: [PendingPermission] = []
    /// The tool use ids of this tab's offers still waiting on the user
    /// (`ChildSessionOfferBoard`). A pending offer needs the user the way a
    /// pending question does.
    @ObservationIgnored private var pendingOffers: Set<String> = []

    /// Text of the turn in flight, assembled from partial-message deltas.
    ///
    /// Kept past the turn's `result` rather than cleared, because the
    /// transcript that replaces it is written on a debounce and would leave a
    /// gap. `ChatStreamHandoff` retires it once the same text is on disk; a
    /// new turn clears it outright.
    private(set) var streamingText = ""
    private(set) var streamingThinking = ""
    /// The API id of the message `streamingText` belongs to.
    private(set) var streamingMessageID: String?
    /// When the stream last wrote a block of `streamingMessageID`.
    private(set) var streamingWrittenAt: Date?
    /// The API id of the turn's last main-thread message, which the
    /// transcript keys that message by.
    @ObservationIgnored private var lastAssistantMessageID: String?
    /// The running turn's last assistant message with text: what its reply
    /// quotes, which a later tool call or thinking-only message is not.
    @ObservationIgnored private var lastReplyMessageID: String?

    /// `total_cost_usd` is a running total for the whole conversation, so
    /// each `result` replaces the prior value rather than adding to it —
    /// that also keeps the figure correct across a `--resume`. The larger
    /// value wins, so the meter never steps back across a restart.
    private(set) var sessionCostUSD: Double?
    private(set) var contextWindow: Int?
    private(set) var contextUsedTokens: Int?
    /// `model`'s assumed window, so the meter has a denominator as soon as a
    /// model is picked — before `contextWindow` has anything reported.
    var nominalContextWindow: Int? { model?.nominalContextWindow }
    private(set) var slashCommands: [SlashCommand] = []
    /// The tool names the CLI's latest `init` reported; in memory only.
    private(set) var toolNames: [String] = []
    private(set) var lastError: String?
    /// Set when a refusal was decided before any process existed, so
    /// `startFailure` reports it rather than classifying a stderr line there
    /// is none of.
    private var preflightFailure: ChatStartFailure?
    /// Whether no process has started for this session.
    private(set) var neverLaunched = true
    /// Whether this launch asked the CLI to fork. Kept because the stderr
    /// line a refused fork dies with is only interpretable as a fork refusal
    /// by a launch that asked for one.
    private var didRequestFork = false
    /// The `--resume-session-at` this launch passed, if any.
    private var launchCut: String?
    private var forkCutPoint = ForkCutPoint()
    /// Where a fork of this conversation can cut now. While a tool call is
    /// open, that is the row before the call.
    var latestForkCut: String? { forkCutPoint.uuid }
    /// Asked when the CLI refused this fork's cut before it began, to
    /// relaunch without the cut. True when it took over from the exit report;
    /// false leaves this session to report the exit as usual.
    @ObservationIgnored var onCutRefused: (() -> Bool)?

    /// Whether this conversation is published to claude.ai/code. In memory
    /// only — the bridge belongs to the process, not to the tab.
    /// Set when the user interrupts, so the turn that comes back as an error
    /// is reported as their doing rather than the agent's. Cleared as soon as
    /// that turn is accounted for.
    private var wasInterrupted = false

    /// Set once the manager drops this session. The process's exit and any
    /// line still in flight land after that, and a status written then would
    /// re-register a tab that `StatusEngine.forget` already cleared.
    private var isClosed = false

    @ObservationIgnored private var subagentWakeHold: Task<Void, Never>?
    @ObservationIgnored var subagentWakeGrace: Duration = .seconds(2)
    /// Times the wake grace that follows the last background task.
    @ObservationIgnored var wakeGraceScheduler: any TimeoutScheduler = DispatchTimeoutScheduler(clock: .wall)
    private var backgroundTaskWakeHold: WakeHold?

    private struct WakeHold {
        let id: UUID
        let cancel: @Sendable () -> Void
    }

    /// A `result` that arrived while `deliveringMessages` was not empty. The
    /// CLI runs an undelivered message as its own turn about a tenth of a
    /// second later, so the turn's end waits for `deliveryGrace` first.
    @ObservationIgnored private var heldResult: TurnResult?
    @ObservationIgnored private var deliveryHold: Task<Void, Never>?
    @ObservationIgnored var deliveryGrace: Duration = .seconds(3)
    @ObservationIgnored var queuedMessageDelivery: () -> QueuedMessageDelivery = {
        AppSettings.shared.queuedMessageDelivery
    }

    /// `/btw` exchanges, in-memory only — see `SideQuestion`.
    private(set) var sideQuestions: [SideQuestion] = []

    /// The newest side question the user has dismissed from below the chat.
    /// Recorded rather than removed: the panel still lists every exchange,
    /// and dismissing hides the chip only.
    private var dismissedSideQuestionID: String?

    /// The side question the chip below the chat is showing: the newest one,
    /// until it is dismissed. A question asked after a dismissal shows again,
    /// which is what makes the chip the feedback for asking one.
    var chippedSideQuestion: SideQuestion? {
        guard let newest = sideQuestions.last else { return nil }
        return newest.id == dismissedSideQuestionID ? nil : newest
    }

    func dismissChippedSideQuestion() {
        dismissedSideQuestionID = sideQuestions.last?.id
    }

    /// The banner offering a way out of a turn that ended on a usage limit,
    /// a classifier abort or an early stop.
    @ObservationIgnored let turnRecovery = TurnRecovery()

    /// Why the last rewind did not happen, until the user dismisses it.
    private(set) var rewindFailure: String?

    /// Why the last restart the user asked for did not happen, until the user
    /// dismisses it.
    private(set) var restartRefusal: HeadlessRestart.Refusal?

    /// The message the last successful rewind cut before. The transcript
    /// cannot say this itself: the CLI writes no uuid'd row at the new tip
    /// until the next turn appends under it, so the file's last such row
    /// still hangs from the abandoned branch. See
    /// `Transcript.rolledBack(before:)`.
    private(set) var rewoundBeforeMessageID: String?
    /// True from a rewind until the next turn ends. Until then the file's
    /// tip is still the abandoned branch, so a resume would land on it.
    private var hasUnsettledRewind = false

    private(set) var remoteControl: RemoteControlState = .disconnected

    /// The last `get_context_usage` reply, kept so a reopened popover shows
    /// something while `requestContextUsage()` refreshes it. Nil after a
    /// refused or unreadable reply.
    private(set) var contextBreakdown: ContextUsageBreakdown?

    /// The last Remote Control change worth telling the user about, until it
    /// times out. `/rc` writes no transcript line, so without this the chat
    /// looks identical whether the command worked or did nothing at all.
    private(set) var remoteControlNotice: RemoteControlState?
    private var remoteControlNoticeDismissal: Task<Void, Never>?

    /// Set optimistically when the host asks for a change, then corrected
    /// from whatever the stream reports — `init` for `model`/`permissionMode`,
    /// which round-trip through a real control request, and a refused
    /// `set_model` or `set_permission_mode` reply. No control request
    /// sets effort (`docs/headless-protocol.md`), so `effort` is never
    /// corrected; it only ever reflects what this host sent.
    private(set) var permissionMode: PermissionMode?
    private(set) var model: AgentModel?
    private(set) var modelCatalog: ClaudeModelCatalog?
    private(set) var effort: AgentEffort?
    /// Set only by a change made while this session exists, not by the effort
    /// it started at.
    private(set) var pickedEffort: AgentEffort?

    /// False while `model`/`permissionMode` are still Plume's own guess —
    /// seeded from the tab, or asked for at launch — so the UI can show them
    /// as unconfirmed until `init` reports what the conversation really has.
    private(set) var hasReportedModeAndModel = false

    /// What `--model` or `set_model` last carried. `model` holds the ID
    /// `init` resolved it to, which loses the alias plan mode keys off.
    private(set) var requestedModelID: String?

    /// True once Default was chosen on this running conversation, until a
    /// model is picked.
    private(set) var followsDefaultModel = false

    /// The model the latest plan-mode reply came from.
    private(set) var observedPlanModel: PlanModeModel.Observation?

    /// Messages typed while a turn is in flight, sent when it finishes.
    private(set) var queue: [QueuedMessage] = []

    var queuedMessages: [[UserContentBlock]] { queue.map(\.display) }
    var queuedMessageIDs: [UUID] { queue.map(\.id) }
    var queueWithdrawals = QueueWithdrawals()

    /// Messages written into the running turn that the CLI has not put in
    /// front of the model yet. It does that at the turn's next API request,
    /// so the transcript has no row for one until then — a tool call in
    /// flight can hold it back for minutes.
    private(set) var deliveringMessages: [DeliveringMessage] = []

    private(set) var sentMessages: [OptimisticSentMessage] = []
    /// What the user sent since the last turn that succeeded, images and all
    /// and without host messages, for Start New Chat to hand back. A resume
    /// that finds no transcript never succeeds, so nothing retires these.
    var unansweredMessages: [[UserContentBlock]] { unanswered.compactMap(\.userBlocks) }
    var queuedUserMessages: [[UserContentBlock]] {
        queue.compactMap { $0.isPlumesOwn ? nil : $0.parts.userBlocks }
    }
    /// What the user wrote that closing the session would lose.
    var messagesLostByClosing: [[UserContentBlock]] {
        if startFailure?.remedy == .startNewChat { return unansweredMessages + queuedUserMessages }
        let reading = Set(deliveringMessages.filter { $0.state != .absorbed && !$0.isStopped }.map(\.id))
        let unread = unanswered.filter { $0.turn != nil && (!hasReportedModeAndModel || reading.contains($0.id)) }
        return unread.compactMap(\.userBlocks) + queuedUserMessages
    }
    /// Each line written since the last turn that succeeded. One that goes back
    /// to the queue, or is withdrawn, leaves this list.
    private var unanswered: [UnansweredLine] = []
    /// How long after a turn ends its sent messages wait for the transcript
    /// read that settles them. One still unsettled after that never will be:
    /// its line is on disk in a form the match misses, or not at all, as for
    /// some slash commands.
    @ObservationIgnored var sentSettleGrace: Duration = .seconds(2)
    @ObservationIgnored private var retiringSentIDs: Set<String> = []
    @ObservationIgnored private var retiringFirstMessage = false
    @ObservationIgnored private(set) var sentRetirement: Task<Void, Never>?

    /// Claude Code proposes plans through `ExitPlanMode`.
    let supportsPlanApproval = true

    private var process: AgentProcess?
    /// Bumped whenever `process` changes hands, so an exit reported by a
    /// process this session already let go of changes nothing.
    private var processGeneration = 0
    private var pendingControlRequests: [String: PendingControlRequest] = [:]
    private var permissionModeRequests = PermissionModeRequests()
    private var modelRequests = ModelRequests()
    private var nextRequestNumber = 0

    /// Decides when to ask the CLI to name this conversation.
    private var titleRequester = SessionTitleRequester()

    /// Supplies the tab facts the title policy needs — the transport and the
    /// task's user-given name. Set by whoever owns the session, so this type
    /// keeps its distance from SwiftData, the same way `TitleStore` does.
    @ObservationIgnored
    var titleContextProvider: ((UUID) -> (transport: AgentTransport, userTaskName: String?)?)?

    /// The first thing the user said, kept as the text a title is drawn from.
    /// Captured here rather than read back from the transcript, which the
    /// opening turn has not been written to yet.
    private(set) var openingMessage: String?

    /// Whether the user has sent anything to this process yet.
    ///
    /// A tab is resumed the moment it becomes visible, with no message behind
    /// it, so a resume that fails fails a turn the user never started. The
    /// chat shows that as a `ChatStartFailure` in place of the conversation;
    /// a notification saying the agent stopped would blame the user's own
    /// launch for stopping something that never ran.
    private(set) var hasUserSubmitted = false
    /// Whether the composer held a draft when this session failed.
    private var failedOverADraft = false
    /// Whether a failed fork stays on screen, with its composer and Reconnect,
    /// rather than giving way to the failure. Nothing the user does to the
    /// draft afterwards changes the answer.
    var keepsFailedFork: Bool { hasUserSubmitted || failedOverADraft }

    /// Plume's own MCP tools, served over the control plane. Set before
    /// `start`, because the `initialize` request names the server.
    @ObservationIgnored var mcpServer: PlumeMCPServer?
    /// What the user allowed from the permission prompt, by the tool use id of
    /// the `start_session` call, until the coordinator takes it.
    @ObservationIgnored private var userApprovedStarts: [String: ChildSessionPermissions.Terms] = [:]
    @ObservationIgnored private let startApprovals = StartApprovals()
    /// Told at the end of every turn, once the session has moved on to
    /// whatever comes next.
    @ObservationIgnored var onTurnFinished: ((AgentTurnOutcome) -> Void)?
    /// Read as a message the user wrote is sent, which carries its wire text
    /// in front. A withdrawn message hands it back through
    /// `onHostMessagesReturned`.
    @ObservationIgnored var userMessagePreamble: (() -> HostMessage?)?
    /// Read in its place for a turn that holds no word of the user's, such as
    /// the message that resumes a stopped turn with no user there.
    @ObservationIgnored var recoveryPreamble: (() -> HostMessage?)?
    /// Preambles already taken for a message that never reached the CLI,
    /// which the next one the user writes carries instead.
    @ObservationIgnored private var unsentPreamble: [HostMessage] = []
    /// Handed host messages the user took off the queue or withdrew, which
    /// never reach the composer.
    @ObservationIgnored var onHostMessagesReturned: (([HostMessage], HostMessageReturn) -> Void)?
    /// Handed host messages `discardDeliveringMessage` dropped, once the
    /// model can no longer read them.
    @ObservationIgnored var onHostMessagesDiscarded: (([HostMessage]) -> Void)?
    /// Handed host messages the turn ended without taking, before
    /// `onTurnFinished`. The CLI never got them.
    @ObservationIgnored var onHostMessagesMissedTurn: (([HostMessage]) -> Void)?
    /// Told when host messages, preambles included, are written to the CLI.
    @ObservationIgnored var onHostMessagesWritten: (([HostMessage]) -> Void)?
    /// Told when host messages go back to wait for a later write, whether or
    /// not an earlier one reached the CLI.
    @ObservationIgnored var onHostMessagesParked: (([HostMessage]) -> Void)?
    /// Handed what the user wrote that may have reached the CLI unanswered, or
    /// that they stopped before it got there, for the composer.
    @ObservationIgnored var onUserMessagesReturned: (([QueuedMessage]) -> Void)?
    /// How this process was asked to start its conversation, set even when the
    /// launch was refused.
    @ObservationIgnored var launch: ClaudeLaunch?
    /// The launch to repeat rather than resume: `init` never came, so nothing
    /// is saved under the id it would have created.
    var unstartedLaunch: ClaudeLaunch? {
        guard !hasReportedModeAndModel, let launch, launch.createsNamedSession else { return nil }
        return launch
    }
    /// Host messages the running turn carries.
    @ObservationIgnored private var turnHostMessages = HostMessageTally()
    /// Host messages still on their way in when a held turn end stopped
    /// waiting for them, so the turn the CLI begins next answers them.
    @ObservationIgnored private var hostMessagesAwaitingTurn = HostMessageTally()
    /// The host messages of a stopped turn `turnRecovery` offers to continue.
    /// The continue's turn finishes their work, so its end reports to whoever
    /// sent them.
    @ObservationIgnored private var hostMessagesToContinue = HostMessageTally()
    /// Delivering messages whose withdrawal drops them for good.
    @ObservationIgnored private var discardedMessageIDs: Set<String> = []
    /// Steered while no tool call was open.
    @ObservationIgnored private(set) var hostMessagesAwaitingToolCall: [HostMessage] = []

    @ObservationIgnored private let statusEngine: StatusEngine
    @ObservationIgnored private let quotaStore: QuotaStore
    @ObservationIgnored private let usagePoller: ClaudeUsagePoller
    @ObservationIgnored private let backgroundTasks: BackgroundTaskTracker
    @ObservationIgnored private let transcriptRetention: TranscriptRetentionModel

    /// `initialEffort` seeds the displayed value from the tab's last-known
    /// effort, so a resumed session's control shows it immediately instead of
    /// the "Effort" placeholder. It only sets the property directly — never
    /// through `setEffort(_:)`, which submits a real turn to the CLI.
    init(
        tabID: UUID,
        taskID: UUID,
        initialEffort: AgentEffort? = nil,
        statusEngine: StatusEngine = .shared,
        quotaStore: QuotaStore = .shared,
        usagePoller: ClaudeUsagePoller = .shared,
        backgroundTasks: BackgroundTaskTracker = .shared,
        claudeRemoteControlDefault: ClaudeRemoteControlDefault = .shared,
        transcriptRetention: TranscriptRetentionModel = .shared
    ) {
        self.tabID = tabID
        self.taskID = taskID
        self.effort = initialEffort
        self.statusEngine = statusEngine
        self.quotaStore = quotaStore
        self.usagePoller = usagePoller
        self.backgroundTasks = backgroundTasks
        self.claudeRemoteControlDefault = claudeRemoteControlDefault
        self.transcriptRetention = transcriptRetention
        turnRecovery.onSchedule = { [weak self] in
            guard let self, !isWorking else { return }
            reportStatus(.monitoring)
        }
        turnRecovery.onLetGo = { [weak self] in
            guard let self, !isWorking else { return }
            let own = self.statusEngine.ownStatus(forTab: self.tabID)
            guard own == .error || own == .monitoring else { return }
            reportStatus(.awaitingReply, notifiable: false)
        }
        turnRecovery.send = { [weak self] text in
            self?.submit(QueuedMessage(parts: [.plume([.text(text)])], isRecoveryContinue: true))
        }
    }

    #if DEBUG
    func debugMarkAsFork(cut: String? = nil) {
        didRequestFork = true
        launchCut = cut
    }

    func debugExit(status: Int32, errorLine: String?) {
        handleExit(status: status, errorLine: errorLine)
    }

    func debugSendInitialize() {
        sendInitialize()
    }

    /// Answers `initialize` as a running CLI would, for a session with no process.
    func debugAnswerInitialize() {
        let requestID = nextRequestID()
        pendingControlRequests[requestID] = .initialize
        handle(.controlResponse(ControlResponse(requestID: requestID, subtype: "success", payload: [:], errorMessage: nil)))
    }

    /// Starts a turn with nothing sent, as the CLI's own turns do, so an
    /// injected end finds the state a real turn leaves.
    func debugBeginTurn() {
        beginUnpromptedTurn()
    }

    /// Kills the process mid-turn, which its exit then reports. `terminate()`
    /// would not do: a process it ends never reports its exit.
    func debugKillMidTurn() -> AgentProcess? {
        guard let process, let pid = process.processIdentifier else { return nil }
        beginUnpromptedTurn()
        kill(pid, SIGKILL)
        return process
    }

    /// Feeds the live-text path without a process, so `SmokeHarness` can
    /// stream into a chat rendered from a transcript on disk.
    func debugStream(text delta: String, restart: Bool = false) {
        if restart || streamingMessageID == nil {
            streamingText = ""
            streamingMessageID = "debug-\(UUID().uuidString)"
        }
        streamingText += delta
    }
    #endif

    // MARK: - Lifecycle

    typealias Spawn = (
        _ process: AgentProcess, _ arguments: [String], _ workingDirectory: String?, _ environment: [String: String]
    ) throws -> Void

    static let spawnAgent: Spawn = { process, arguments, workingDirectory, environment in
        try process.start(arguments: arguments, workingDirectory: workingDirectory, environment: environment)
    }

    /// False when no new process started: one is already running, or the
    /// spawn failed.
    @discardableResult
    func start(
        workingDirectory: String?,
        permissionMode: PermissionMode?,
        resumeSessionID: String?,
        settingsPath: String?,
        model: AgentModel? = nil,
        isModelExplicitlyChosen: Bool = true,
        effort launchEffort: AgentEffort? = nil,
        environment: [String: String] = [:],
        fork: HeadlessCommand.Fork? = nil,
        sessionID: String? = nil,
        addDirectories: [String] = [],
        spawn: Spawn = HeadlessSession.spawnAgent
    ) -> Bool {
        guard process == nil else { return false }
        launchAdditionalDirectories = addDirectories
        didRequestFork = fork != nil
        launchCut = fork?.cutAfterMessageUUID
        launchDirectory = workingDirectory
        self.permissionMode = permissionMode
        permissionModeRequests.confirm(HeadlessCommand.launchPermissionMode(permissionMode))
        if let model { self.model = model }
        requestedModelID = model?.id
        followsDefaultModel = false
        modelRequests.confirm(ModelRequests.Selection(
            model: self.model, requestedID: model?.id, isUserChosen: model != nil && isModelExplicitlyChosen
        ))
        if let launchEffort { effort = launchEffort }
        let arguments = HeadlessCommand.arguments(
            resumeSessionID: resumeSessionID,
            permissionMode: permissionMode,
            settingsPath: settingsPath,
            model: model,
            isModelExplicitlyChosen: isModelExplicitlyChosen,
            effort: launchEffort,
            fork: fork,
            sessionID: sessionID,
            addDirectories: addDirectories,
            systemPromptRulePath: AgentPromptRule.formattingPath
        )
        processGeneration += 1
        let generation = processGeneration
        let handler = AgentProcess(
            label: "claude",
            onLine: { [weak self] line in
                guard let message = StreamJSONDecoder.decode(line: line) else {
                    Log.agent.error("Undecodable claude line: \(StreamJSONDecoder.undecodableSummary(of: line), privacy: .public)")
                    return
                }
                Task { @MainActor in self?.handle(message) }
            },
            onExit: { [weak self] status, errorLine in
                Task { @MainActor in
                    guard let self, self.processGeneration == generation else { return }
                    self.handleExit(status: status, errorLine: errorLine)
                }
            }
        )
        do {
            try spawn(handler, arguments, workingDirectory, environment)
        } catch {
            Log.agent.error("Headless launch failed: \(error.localizedDescription, privacy: .public)")
            lastError = error.localizedDescription
            hasExited = true
            return false
        }
        process = handler
        neverLaunched = false
        // A failed launch's error would otherwise stay until the next turn.
        if statusEngine.ownStatus(forTab: tabID) == .error { reportStatus(.awaitingReply, notifiable: false) }
        // A new process runs nothing yet, whatever a resumed transcript says
        // the last one left running.
        backgroundTasks.replaceLive(tabID: tabID, entries: [])
        endSubagentWakeHold()
        sendInitialize()
        return true
    }

    /// Registers this host as a capable client, and returns the session's
    /// slash commands.
    private func sendInitialize() {
        let requestID = nextRequestID()
        pendingControlRequests[requestID] = .initialize
        guard send(StreamJSONEncoder.initialize(
            requestID: requestID,
            sdkMcpServers: mcpServer.map { [$0.name] } ?? []
        )) else {
            pendingControlRequests[requestID] = nil
            Log.agent.error("Could not send initialize for tab \(self.tabID, privacy: .public)")
            return
        }
    }

    /// The running agent's pid, or nil when this session has none.
    var processIdentifier: pid_t? { process?.processIdentifier }

    func stop() {
        close()?.terminate()
    }

    /// Keeps the banner and its pending continue through `close`, for a
    /// relaunch whose new session inherits them.
    func carryTurnRecoveryToRelaunch() {
        carriesTurnRecovery = true
    }

    /// Stops the process for a restart. The caller waits on the returned
    /// process's exit before resuming, so the two never share the transcript.
    ///
    /// The session stays live rather than exited, and stays registered until
    /// the new one replaces it: a send in the gap queues here for the new
    /// process instead of launching a second `--resume`. Messages the CLI had
    /// not yet taken join the front of that queue. It keeps recording intent,
    /// because a Remote Control toggle in the gap still targets it, but no
    /// reply from the stopping process counts as an answer to the latest
    /// request: a refusal may come from the shutdown itself.
    func stopForRestart() -> AgentProcess? {
        if isWorking { turnRecovery.recordTurnInFlight(nil) }
        isRestarting = true
        latestRemoteControlRequestID = nil
        keepUndelivered(deliveringMessages.filter { $0.state != .absorbed })
        turnHostMessages = HostMessageTally()
        hostMessagesAwaitingTurn = HostMessageTally()
        let stopping = close(markingExited: false, detachingIntent: false)
        stopping?.terminate()
        return stopping
    }

    private func failPendingWorkingDirectoryRequests() {
        let completions = pendingControlRequests.values.compactMap { request -> ((ChangeDirectoryOutcome) -> Void)? in
            if case .setWorkingDirectory(let completion) = request { completion } else { nil }
        }
        pendingControlRequests = pendingControlRequests.filter {
            if case .setWorkingDirectory = $0.value { false } else { true }
        }
        for completion in completions {
            completion(.failed("claude exited before changing the folder."))
        }
    }

    private func close(markingExited: Bool = true, detachingIntent: Bool = true) -> AgentProcess? {
        endSubagentWakeHold()
        endBackgroundTaskWakeHold()
        isClosed = true
        clearPendingRestart()
        if markingExited && !carriesTurnRecovery { turnRecovery.clear() } else { turnRecovery.suspend() }
        mcpServer?.cancelAllCalls()
        startApprovals.withdrawAll()
        if detachingIntent {
            onRemoteControlIntentChanged = nil
            onModelReverted = nil
        }
        let closing = process
        process = nil
        processGeneration += 1
        failPendingWorkingDirectoryRequests()
        if markingExited { hasExited = true }
        dropSentMessages()
        // Forgotten rather than emptied, so a tab switched to the terminal
        // transport reads its tasks from the transcript again.
        backgroundTasks.forget(tabID: tabID)
        endDeliveryHold()
        return closing
    }

    /// Records a failure found before any process was spawned — a failed
    /// pre-flight — in the same fields a died-on-launch process writes, so
    /// the chat has one path for reporting a chat that never started.
    func failToLaunch(reason: String, reportsStatus: Bool = true) {
        lastError = reason
        hasExited = true
        failedOverADraft = DraftStore.shared.hasDraft(forTab: tabID)
        exitStatus = nil
        if reportsStatus { reportStatus(.error, notifiable: hasUserSubmitted) }
    }

    /// A pre-flight failure the caller has already worded, for a refusal no
    /// stderr line describes.
    func failToLaunch(failure: ChatStartFailure, reportsStatus: Bool = true) {
        preflightFailure = failure
        failToLaunch(reason: failure.detail ?? failure.title, reportsStatus: reportsStatus)
    }

    /// Why this conversation never started, or nil while it is healthy. Only
    /// meaningful before any transcript exists: a session that ran and later
    /// exited has its history on disk to explain itself.
    var startFailure: ChatStartFailure? {
        // A resume that finds no transcript says so before the process exits.
        if !didRequestFork, lastError.map(ChatStartFailure.isMissingSession) == true { return .missingChat }
        guard hasExited else { return nil }
        if let preflightFailure { return preflightFailure }
        // The generic classification would call a fork that died a chat that
        // would not start.
        guard let generic = ChatStartFailure.classify(error: lastError, exitStatus: exitStatus)
        else { return nil }
        return didRequestFork ? ChatStartFailure.forkRefusal(error: lastError) : generic
    }

    // MARK: - Sending

    func submit(text: String) {
        submit(blocks: [.text(text)])
    }

    /// Whether the text went to the agent now or is waiting its turn. A
    /// caller cannot tell by reading `isWorking` afterwards, because sending
    /// starts a turn and so always leaves it true.
    typealias Delivery = AgentDelivery

    @discardableResult
    func submit(blocks: [UserContentBlock]) -> Delivery {
        submit(blocks: blocks, midTurn: queuedMessageDelivery())
    }

    /// A message Plume writes on another session's behalf. It queues like a
    /// user's message, showing `display` while it waits, and the turn that
    /// carries it reports as host-driven. `origin` goes back to the host if
    /// the user takes the message off the queue.
    @discardableResult
    func submitFromHost(
        blocks: [UserContentBlock],
        display: [UserContentBlock]? = nil,
        origin: HostMessageOrigin? = nil
    ) -> Delivery {
        let wire = blocks.normalized
        guard wire.hasContent else { return .queued }
        let shown = display?.normalized.hasContent == true ? display!.normalized : wire
        let message = HostMessage(display: shown, wire: wire, origin: origin)
        return submit(QueuedMessage(parts: [.host(message)]), midTurn: queuedMessageDelivery())
    }

    /// Submits a message carried over from another session, keeping any
    /// host message in it whole.
    @discardableResult
    func submit(_ message: QueuedMessage) -> Delivery {
        submit(message, midTurn: queuedMessageDelivery())
    }

    /// The turn `messages` make, with the preamble decided only as it is sent.
    private func outgoing(_ messages: [QueuedMessage]) -> OutgoingTurn {
        var turn = OutgoingTurn(parts: messages.flatMap(\.parts))
        turn.isRecoveryContinue = messages.allSatisfy(\.isRecoveryContinue)
        turn.isSettingsCommand = messages.allSatisfy(\.isSettingsCommand)
        turn.opensChat = messages.contains(where: \.opensChat)
        // A note in front of a slash command would stop the CLI reading it as one.
        guard turn.userBlocks != nil,
              !turn.body.plainText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/")
        else { return turn }
        guard turn.parts.areUserWritten else {
            turn.preamble = [recoveryPreamble?()].compactMap(\.self).filter { $0.wire.hasContent }
            return turn
        }
        // Always asked, so the host learns the user is sending and newer notes ride along.
        turn.preamble = (unsentPreamble + [userMessagePreamble?()].compactMap(\.self)).filter { $0.wire.hasContent }
        unsentPreamble = []
        return turn
    }

    /// Puts a turn the CLI never took back in the queue, as one message.
    /// Its host messages keep their wire form and marker. `sent` is the turn
    /// as the CLI was sent it, when some of its parts went elsewhere.
    private func requeue(_ turn: OutgoingTurn, atFront: Bool, sentAs sent: OutgoingTurn? = nil) {
        let message = QueuedMessage(
            parts: turn.parts, isRecoveryContinue: turn.isRecoveryContinue,
            isSettingsCommand: turn.isSettingsCommand, opensChat: turn.opensChat
        )
        if atFront {
            queue.insert(message, at: 0)
        } else {
            queue.append(message)
        }
        onHostMessagesParked?(turn.preamble + turn.hosts)
        restorePreamble(of: sent ?? turn)
    }

    /// The preamble of a turn the user wrote waits for the next one they
    /// write. No other turn reads `unsentPreamble`, so theirs go back to the
    /// host.
    private func restorePreamble(of turn: OutgoingTurn) {
        if turn.parts.areUserWritten {
            unsentPreamble = turn.preamble + unsentPreamble
        } else {
            returnToHost(turn.preamble, .undelivered)
        }
    }

    /// Host messages queued or sent into a turn that the CLI has not taken in.
    var unreadHostMessages: [HostMessage] {
        deliveringMessages.filter { $0.state != .absorbed }.flatMap(\.turn.hosts) + queue.flatMap(\.parts.hosts)
    }

    /// Every host message that would go with a chat whose transcript is gone.
    var hostMessagesLostWithChat: [HostMessage] {
        let delivering = Set(deliveringMessages.filter { $0.state != .absorbed }.map(\.id))
        return unanswered.filter { !delivering.contains($0.id) }.flatMap(\.hosts) + unsentPreamble + unreadHostMessages
    }

    private func recordUnanswered(_ turn: OutgoingTurn, id: String, continuing: HostMessageTally = HostMessageTally()) {
        unanswered.append(UnansweredLine(
            // Plume's own messages are not something the user wrote.
            id: id, userBlocks: turn.isRecoveryContinue || turn.isSettingsCommand ? nil : turn.userBlocks, hosts: turn.preamble + turn.hosts,
            turn: turn, continuing: continuing
        ))
    }

    private enum UnreadOutcome {
        case nothing, requeued, returnedToComposer
        /// Held for an explicit retry, though the CLI may have read it.
        case heldForRetry
    }

    /// Finds a place for what was written to a process that exited before its
    /// conversation began. A CLI that printed nothing read nothing, so the
    /// message waits to be sent again. One that did print may have read it, so
    /// the user decides: what they wrote goes back to the composer, and the
    /// rest waits in the queue for a retry.
    private func settleUnread() -> UnreadOutcome {
        guard !hasReportedModeAndModel, !(hasStarted && startFailure?.remedy == .startNewChat) else { return .nothing }
        let unread = unanswered.filter { $0.turn != nil }
        guard !unread.isEmpty else { return .nothing }
        unanswered.removeAll { $0.turn != nil }
        var returned: [QueuedMessage] = []
        var unreturnable: [UnansweredLine] = []
        for line in unread.reversed() {
            guard let sent = line.turn, !sent.isSettingsCommand else { continue }
            var turn = sent
            if turn.isRecoveryContinue, !wasInterrupted {
                hostMessagesToContinue = line.continuing
            } else if hasStarted || wasInterrupted, let message = turn.userMessage {
                if onUserMessagesReturned == nil {
                    unreturnable.insert(UnansweredLine(id: line.id, userBlocks: line.userBlocks, hosts: []), at: 0)
                } else if !turn.isRecoveryContinue {
                    returned.insert(message, at: 0)
                }
                turn = turn.withoutUserParts
                guard !turn.parts.isEmpty else {
                    onHostMessagesParked?(turn.preamble)
                    restorePreamble(of: sent)
                    continue
                }
            }
            requeue(turn, atFront: true, sentAs: sent)
        }
        unanswered += unreturnable
        if wasInterrupted { returnToHost(queue.takeUnasked(), .undelivered) }
        if !returned.isEmpty {
            forgetOpening(in: returned)
            onUserMessagesReturned?(returned)
            if hasStarted || queue.isEmpty { return .returnedToComposer }
        }
        guard !queue.isEmpty else { return .nothing }
        return hasStarted ? .heldForRetry : .requeued
    }

    /// The user may reword what they send next, so the title waits for that.
    private func forgetOpening(in returned: [QueuedMessage]) {
        if returned.contains(where: { $0.display.plainText == openingMessage }) { openingMessage = nil }
    }

    private func reportMissedTurn(_ messages: [HostMessage]) {
        guard !messages.isEmpty else { return }
        onHostMessagesMissedTurn?(messages)
    }

    private func returnToHost(_ messages: [HostMessage], _ reason: HostMessageReturn) {
        guard !messages.isEmpty else { return }
        onHostMessagesReturned?(messages, reason)
    }

    /// Starts a turn carrying `messages`. False puts them back in the queue,
    /// merged, for a process that could not take the line.
    @discardableResult
    private func startTurn(carrying messages: [QueuedMessage], requeueAtFront: Bool = true) -> Bool {
        // The previous turn's reply may still be unread, and `beginTurn` forgets it.
        let liveMessageID = streamingMessageID
        // No turn can start after an exit, so the reason for it, the recovery
        // banner and the cut-off turn all wait with the message.
        if !hasExited {
            turnRecovery.messageSent(isContinue: messages.allSatisfy(\.isRecoveryContinue))
            beginTurn()
        }
        let turn = outgoing(messages)
        // The CLI writes the prompt row under this uuid, which is how a fork learns it.
        let uuid = UUID().uuidString.lowercased()
        guard send(StreamJSONEncoder.userTurn(blocks: turn.wire, uuid: uuid)) else {
            requeue(turn, atFront: requeueAtFront)
            isWorking = false
            if hasExited {
                reportStatus(.error, notifiable: false)
            } else {
                turnRecovery.recordTurnInFlight(nil)
            }
            return false
        }
        // A slash command may write no row under the uuid.
        if !turn.wire.plainText.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/") {
            forkCutPoint.promptSent(uuid)
        }
        let continuing = turn.isRecoveryContinue ? hostMessagesToContinue : HostMessageTally()
        recordUnanswered(turn, id: uuid, continuing: continuing)
        recordSent(turn, uuid: uuid, liveMessageID: liveMessageID)
        turnHostMessages += HostMessageTally(turn.hosts) + continuing
        hostMessagesToContinue = HostMessageTally()
        onHostMessagesWritten?(turn.preamble + turn.hosts)
        return true
    }

    private func submit(blocks: [UserContentBlock], midTurn delivery: QueuedMessageDelivery) -> Delivery {
        let normalized = blocks.normalized
        guard normalized.hasContent else { return .queued }
        return submit(QueuedMessage(parts: [.user(normalized)]), midTurn: delivery)
    }

    private func submit(_ message: QueuedMessage, midTurn delivery: QueuedMessageDelivery) -> Delivery {
        guard !isRestarting else {
            queue.append(message)
            return .queued
        }
        guard !isWorking else {
            queue.append(message)
            if delivery == .afterToolCall, sendQueueIntoRunningTurn() { return .sent }
            return .queued
        }
        return startTurn(carryingQueue: [message], requeueAtFront: false)
    }

    private func startTurn(carryingQueue messages: [QueuedMessage], requeueAtFront: Bool) -> Delivery {
        // Plume's own message is not the user speaking, so it never titles the tab.
        if !messages.allSatisfy(\.isPlumesOwn) {
            if openingMessage == nil { openingMessage = messages.map(\.display).mergedIntoOneTurn.plainText }
            hasUserSubmitted = true
        }
        // A failed send keeps the message queued, so a restart can still
        // deliver it instead of dropping what the user typed.
        guard startTurn(carrying: messages, requeueAtFront: requeueAtFront) else {
            if lastError == nil { lastError = "claude is not running; the message was not sent" }
            return .queued
        }
        requestTitleIfDue()
        return .sent
    }

    /// Removes the queued message at `index` and returns what the user wrote
    /// in it, for the composer to edit. A host message in it goes back to
    /// the host instead. Nil when the index is out of range or the message
    /// holds nothing the user wrote.
    @discardableResult
    func removeQueuedMessage(at index: Int, _ reason: HostMessageReturn) -> [UserContentBlock]? {
        guard queue.indices.contains(index) else { return nil }
        let removed = queue.remove(at: index)
        queueWithdrawals.record(removed.display, reason)
        returnToHost(removed.parts.hosts, reason)
        return removed.parts.userBlocks
    }

    /// Only what the user wrote can be edited.
    func canEditQueuedMessage(at index: Int) -> Bool {
        queue.indices.contains(index) && queue[index].parts.userBlocks != nil
    }

    /// Mid-turn, the merged message joins the running turn rather than
    /// interrupting it, because an interrupt can also stop background
    /// subagents. After an exit the queue merges into one message, for the
    /// resume that delivers it.
    func sendNow(appending blocks: [UserContentBlock]) {
        let normalized = blocks.normalized
        if normalized.hasContent { queue.append(QueuedMessage(parts: [.user(normalized)])) }
        guard !queue.isEmpty, !isRestarting else { return }
        guard !hasExited else {
            queue = [queue.merged]
            return
        }
        guard isWorking else {
            let messages = queue
            queue = []
            startTurn(carryingQueue: messages, requeueAtFront: true)
            return
        }
        sendQueueIntoRunningTurn()
    }

    /// Writes the whole queue as one `priority: "next"` line. False leaves
    /// the queue as it was, for a process that could not take the line. The
    /// CLI runs a settings command only on its own, so one waits its turn.
    @discardableResult
    private func sendQueueIntoRunningTurn() -> Bool {
        let waiting = queue.filter(\.isSettingsCommand)
        let messages = waiting.count == queue.count ? queue : queue.filter { !$0.isSettingsCommand }
        queue = waiting.count == queue.count ? [] : waiting
        return sendIntoRunningTurn(messages, requeueAtFront: true)
    }

    @discardableResult
    private func sendIntoRunningTurn(_ messages: [QueuedMessage], requeueAtFront: Bool) -> Bool {
        let turn = outgoing(messages)
        guard writeIntoRunningTurn(turn) else {
            requeue(turn, atFront: requeueAtFront)
            return false
        }
        return true
    }

    /// Sends one host message into the running turn, where the model reads it
    /// after its current tool call, and leaves the queue alone. False when no
    /// turn can take it.
    ///
    /// The CLI runs a message that misses the turn's last request as a turn
    /// of its own. The message is therefore written only while a tool call is
    /// open, since another request should follow it, and goes back to the
    /// host if the turn ends without one.
    func steer(_ message: HostMessage) -> Bool {
        guard isWorking, !isRestarting, !hasExited, !wasInterrupted, heldResult == nil, message.wire.hasContent
        else { return false }
        guard forkCutPoint.hasOpenToolCall else {
            hostMessagesAwaitingToolCall.append(message)
            return true
        }
        return writeIntoRunningTurn(OutgoingTurn(parts: [.host(message)]))
    }

    private func steerMessagesAwaitingToolCall() {
        guard !hostMessagesAwaitingToolCall.isEmpty, forkCutPoint.hasOpenToolCall else { return }
        let messages = takeMessagesAwaitingToolCall()
        reportMissedTurn(messages.filter { !steer($0) })
    }

    /// Changes the host messages the model hasn't read. One that `rewrite`
    /// returns nil for is dropped without going back to the host, and one it
    /// leaves unable to start a turn leaves the queue for the host. One the
    /// CLI has already taken in stays read.
    func rewriteUnreadHostMessages(_ rewrite: (HostMessage) -> HostMessage?) {
        let awaiting = hostMessagesAwaitingToolCall.compactMap(rewrite)
        if awaiting != hostMessagesAwaitingToolCall { hostMessagesAwaitingToolCall = awaiting }
        let preamble = unsentPreamble.compactMap(rewrite)
        if preamble != unsentPreamble { unsentPreamble = preamble }
        let held = queue.rewriteHostMessages(rewrite)
        for message in deliveringMessages where message.state != .absorbed && message.isHostOnly {
            let hosts = message.turn.hosts.map(rewrite)
            if hosts.allSatisfy({ $0 == nil }) {
                discardDeliveringMessage(id: message.id)
            } else if hosts.contains(where: { $0?.mayStartTurn == false }),
                      let index = deliveringMessages.firstIndex(where: { $0.id == message.id }) {
                // The CLI has the text, so only what may follow from it changes.
                let parts = zip(message.turn.hosts, hosts).map { QueuedMessage.Part.host($1 ?? $0) }
                guard parts != message.turn.parts else { continue }
                deliveringMessages[index].turn = OutgoingTurn(parts: parts, preamble: message.turn.preamble)
            }
        }
        returnToHost(held, .undelivered)
    }

    private func takeMessagesAwaitingToolCall() -> [HostMessage] {
        defer { if !hostMessagesAwaitingToolCall.isEmpty { hostMessagesAwaitingToolCall = [] } }
        return hostMessagesAwaitingToolCall
    }

    private func writeIntoRunningTurn(_ turn: OutgoingTurn) -> Bool {
        let message = DeliveringMessage(id: UUID().uuidString.lowercased(), turn: turn)
        guard send(StreamJSONEncoder.userTurn(blocks: turn.wire, priority: .next, uuid: message.id)) else { return false }
        recordUnanswered(turn, id: message.id)
        turnHostMessages += HostMessageTally(turn.hosts)
        deliveringMessages.append(message)
        onHostMessagesWritten?(turn.preamble + turn.hosts)
        return true
    }

    /// Only a turn carrying what the user wrote gets a row: a host message
    /// alone renders as an event, which a prose row would only stand in for
    /// badly.
    private func recordSent(_ turn: OutgoingTurn, uuid: String, liveMessageID: String?) {
        guard turn.userBlocks != nil else { return }
        guard let sent = OptimisticSentMessage.recording(
            turn.display, tabID: tabID, transcript: transcriptMessages, transcriptID: uuid,
            liveMessageID: liveMessageID
        ) else { return }
        sentMessages.append(sent)
    }

    private var transcriptMessages: [ChatMessage] {
        InheritedForkHistory.shared.messages(forTab: tabID)
            + (TranscriptStore.shared.transcript(forTab: tabID)?.messages ?? [])
    }

    func settleSentMessages(against transcript: [ChatMessage]) {
        let remaining = OptimisticSentMessage.unsettled(sentMessages, in: transcript)
        if remaining != sentMessages { sentMessages = remaining }
    }

    /// Retires the messages the ended turn carried once the transcript has
    /// had `sentSettleGrace` to show them. A message sent after this call
    /// belongs to a later turn and waits for that one's end.
    private func retireSentMessagesAfterGrace(retiringFirstMessage retireFirst: Bool) {
        retiringSentIDs.formUnion(sentMessages.map(\.id))
        if retireFirst, PendingFirstMessageStore.shared.message(forTab: tabID) != nil {
            retiringFirstMessage = true
        }
        guard !retiringSentIDs.isEmpty || retiringFirstMessage else { return }
        sentRetirement?.cancel()
        sentRetirement = Task { [weak self, grace = sentSettleGrace] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, let self else { return }
            self.sentRetirement = nil
            self.settleSentMessages(against: self.transcriptMessages)
            let retiring = self.retiringSentIDs
            self.retiringSentIDs = []
            if self.sentMessages.contains(where: { retiring.contains($0.id) }) {
                self.sentMessages.removeAll { retiring.contains($0.id) }
            }
            if self.retiringFirstMessage {
                self.retiringFirstMessage = false
                if self.startFailure == nil {
                    PendingFirstMessageStore.shared.forget(tabID: self.tabID)
                }
            }
        }
    }

    /// Once no process holds them, a row would claim a delivery nothing can
    /// confirm any more. Requeuing one instead could send it twice, since
    /// the line may be on disk under a form a text match misses, so a
    /// message the transcript never shows is simply gone.
    private func dropSentMessages() {
        sentRetirement?.cancel()
        sentRetirement = nil
        retiringSentIDs = []
        retiringFirstMessage = false
        if !sentMessages.isEmpty { sentMessages = [] }
    }

    /// Keeps what the ending process never took for the next one. A message
    /// that may not start a turn goes back to the host, as does one the user
    /// stopped, because the resume submits the whole queue.
    private func keepUndelivered(_ messages: [DeliveringMessage]) {
        let waiting = takeMessagesAwaitingToolCall()
        let startingATurn = wasInterrupted ? [] : waiting.filter(\.mayStartTurn)
        queue.insert(contentsOf: startingATurn.map { QueuedMessage(parts: [.host($0)]) }, at: 0)
        requeue(delivering: messages)
        returnToHost(waiting.filter { !startingATurn.contains($0) }, .undelivered)
        if wasInterrupted { returnToHost(queue.takeUnasked(), .undelivered) }
    }

    /// Finds a place for what was written into the turn that the process
    /// exited in. What the model already has is never sent again. Before the
    /// conversation began, `settleUnread` keeps the rest with the message
    /// that opened the turn.
    private func keepDelivering() {
        let running = deliveringMessages.filter {
            !$0.isStopped && $0.mayStartTurn && !discardedMessageIDs.contains($0.id)
        }
        let leftInPlace = hasReportedModeAndModel ? running.filter { $0.state == .absorbed } : running
        let leftIDs = Set(leftInPlace.map(\.id))
        keepUndelivered(deliveringMessages.filter { !leftIDs.contains($0.id) })
        guard hasReportedModeAndModel, let onUserMessagesReturned else { return }
        let returned = leftInPlace.filter { !$0.turn.isSettingsCommand }.compactMap(\.turn.userMessage)
        guard !returned.isEmpty else { return }
        for index in unanswered.indices where leftIDs.contains(unanswered[index].id) { unanswered[index].userBlocks = nil }
        onUserMessagesReturned(returned)
    }

    private func requeue(delivering messages: [DeliveringMessage]) {
        var stopped: [HostMessage] = []
        let discarded = messages.filter { discardedMessageIDs.contains($0.id) }
        for message in messages.reversed() where !discardedMessageIDs.contains(message.id) {
            if message.isStopped || !message.mayStartTurn {
                stopped = message.turn.hosts + stopped
            } else {
                requeue(message.turn, atFront: true)
            }
        }
        // Already dealt with here, so a late reply must not return them again.
        let settled = discardedMessageIDs.union(messages.filter { $0.isStopped || !$0.mayStartTurn }.map(\.id))
        pendingControlRequests = pendingControlRequests.filter {
            if case .withdraw(let message, _) = $0.value { !settled.contains(message.id) } else { true }
        }
        deliveringMessages = []
        discardedMessageIDs = []
        let returned = Set(messages.map(\.id))
        unanswered.removeAll { returned.contains($0.id) }
        returnToHost(discarded.flatMap(\.turn.preamble) + stopped, .undelivered)
        reportDiscarded(discarded.filter { $0.state != .absorbed }.flatMap(\.turn.hosts))
    }

    /// Asks the CLI to drop a delivering message before the model sees it.
    /// `completion` gets what the user wrote in it once it is withdrawn, or
    /// nil when it held nothing the user wrote, or the CLI had already taken
    /// it in, refused, or exited first. A host message in it goes back to
    /// the host.
    func withdrawDeliveringMessage(id: String, completion: @escaping ([UserContentBlock]?) -> Void = { _ in }) {
        guard let index = deliveringMessages.firstIndex(where: { $0.id == id }),
              deliveringMessages[index].state == .delivering
        else {
            completion(nil)
            return
        }
        let requestID = nextRequestID()
        pendingControlRequests[requestID] = .withdraw(deliveringMessages[index], completion: completion)
        guard send(StreamJSONEncoder.cancelAsyncMessage(messageUUID: id, requestID: requestID)) else {
            pendingControlRequests[requestID] = nil
            completion(nil)
            return
        }
        deliveringMessages[index].state = .withdrawing
    }

    /// Withdraws a message for good: what it holds never goes back to the
    /// host or the queue, even when the process exits first.
    func discardDeliveringMessage(id: String) {
        discardedMessageIDs.insert(id)
        withdrawDeliveringMessage(id: id)
    }

    private func reportDiscarded(_ messages: [HostMessage]) {
        if !messages.isEmpty { onHostMessagesDiscarded?(messages) }
    }

    private func applyWithdrawal(
        _ response: ControlResponse,
        of message: DeliveringMessage,
        completion: ([UserContentBlock]?) -> Void
    ) {
        let index = deliveringMessages.firstIndex { $0.id == message.id }
        guard !response.isError, let cancelled = response.payload["cancelled"]?.boolValue else {
            Log.agent.error("Withdrawing a message failed: \(response.errorMessage ?? "no cancelled field", privacy: .public)")
            if let index { deliveringMessages[index].state = .delivering }
            expireStoppedMessage(id: message.id)
            completion(nil)
            return
        }
        guard cancelled else {
            // Left listed until the request that carries it clears it, so a
            // held turn end still waits for the turn the message starts.
            if let index { deliveringMessages[index].state = .absorbed }
            expireStoppedMessage(id: message.id)
            completion(nil)
            return
        }
        if let index { deliveringMessages.remove(at: index) }
        unanswered.removeAll { $0.id == message.id }
        let isDiscarded = discardedMessageIDs.remove(message.id) != nil
        // A request may have recorded it as sent before the reply arrived.
        sentMessages.removeAll { $0.transcriptID == message.id }
        let withdrawn = HostMessageTally(message.turn.hosts)
        let awaiting = HostMessageTally.min(withdrawn, hostMessagesAwaitingTurn)
        hostMessagesAwaitingTurn -= awaiting
        turnHostMessages -= withdrawn - awaiting
        returnToHost(message.turn.preamble + (isDiscarded ? [] : message.turn.hosts), .withdrawnByUser)
        if isDiscarded { reportDiscarded(message.turn.hosts) }
        completion(message.turn.userBlocks)
        // Nothing is left for the CLI to run after the `result` it already sent.
        if deliveringMessages.isEmpty, let held = heldResult {
            endDeliveryHold()
            finishTurn(held)
        }
    }

    /// Forgets a stopped message the CLI kept, once the turn it could have
    /// started is overdue. Otherwise it would stop some later turn. During a
    /// turn, that turn's own end does this.
    private func expireStoppedMessage(id: String) {
        guard !isWorking, deliveringMessages.contains(where: { $0.id == id && $0.isStopped }) else { return }
        Task { [weak self, grace = deliveryGrace] in
            try? await Task.sleep(for: grace)
            guard let self, let index = self.deliveringMessages.firstIndex(where: { $0.id == id }) else { return }
            let expired = self.deliveringMessages.remove(at: index)
            self.hostMessagesAwaitingTurn -= HostMessageTally(expired.turn.hosts)
        }
    }

    /// Ends the turn in flight but keeps the session alive, unlike a signal.
    ///
    /// Between turns it stops background subagents instead. The CLI answers
    /// that with no `result`, since no turn was running to end.
    func interrupt() {
        startApprovals.withdrawAll()
        if isWorking {
            wasInterrupted = true
            stopDeliveringHostMessages()
            sendInterrupt()
            return
        }
        guard hasWorkingSubagents else { return }
        stopDeliveringHostMessages()
        guard sendInterrupt() else { return }
        // The user stopped the work in progress, so the subagents settling
        // afterwards is no turn ending worth announcing.
        reportStatus(.interrupted)
        turnRecovery.cancelAutoContinue()
    }

    /// Withdraws what no one asked for, so the CLI doesn't run it as a turn
    /// after the interrupt. The CLI reads its input in order, so this goes
    /// out first. What the user or the parent session sent still runs.
    private func stopDeliveringHostMessages() {
        for index in deliveringMessages.indices
        where deliveringMessages[index].isUnasked {
            deliveringMessages[index].isStopped = true
            withdrawDeliveringMessage(id: deliveringMessages[index].id)
        }
    }

    @discardableResult
    private func sendInterrupt() -> Bool {
        let requestID = nextRequestID()
        pendingControlRequests[requestID] = .interrupt
        guard send(StreamJSONEncoder.interrupt(requestID: requestID)) else {
            pendingControlRequests[requestID] = nil
            return false
        }
        return true
    }

    private var hasUnansweredInterrupt: Bool {
        pendingControlRequests.values.contains { if case .interrupt = $0 { true } else { false } }
    }

    /// Ends a turn the CLI started on messages the user's interrupt was too
    /// late to withdraw. An interrupt still unanswered ends it by itself.
    private func stopTurnOnStoppedMessages() {
        wasInterrupted = true
        if !hasUnansweredInterrupt { sendInterrupt() }
    }

    var hasWorkingSubagents: Bool {
        statusEngine.hasWorkingSubagents(tabID: tabID)
    }

    /// What a restart would cut short or get wrong, in the order a waiting
    /// restart names them.
    enum RestartBlocker: Equatable {
        case turn
        case unstartedFork
        case unsettledRewind
        /// A message sent into the turn that the CLI has yet to take.
        case delivery
        case subagents
        case sideQuestion
        case backgroundTasks

        /// Whether the user may stop it to restart sooner. A turn ends only
        /// by interrupt, and the other two would resume the wrong conversation.
        /// A forced restart resends an undelivered message to the new process.
        var canBeCutShort: Bool {
            switch self {
            case .delivery, .subagents, .sideQuestion, .backgroundTasks: true
            case .turn, .unstartedFork, .unsettledRewind: false
            }
        }
    }

    var restartBlockers: [RestartBlocker] {
        var blockers: [RestartBlocker] = []
        if isWorking { blockers.append(.turn) }
        if isUnstartedFork { blockers.append(.unstartedFork) }
        if hasUnsettledRewind { blockers.append(.unsettledRewind) }
        if deliveringMessages.contains(where: { $0.state != .absorbed }) { blockers.append(.delivery) }
        if hasWorkingSubagents { blockers.append(.subagents) }
        if hasUnansweredSideQuestion { blockers.append(.sideQuestion) }
        if hasRunningBackgroundTasks || backgroundTaskWakeHold != nil { blockers.append(.backgroundTasks) }
        return blockers
    }

    var isBusy: Bool { !restartBlockers.isEmpty }

    var hasRunningBackgroundTasks: Bool {
        !backgroundTasks.inFlight(tabID: tabID).isEmpty
    }

    var isUnstartedFork: Bool {
        didRequestFork && !hasCompletedTurn
    }

    private var hasUnansweredSideQuestion: Bool {
        sideQuestions.contains { question in
            switch question.state {
            case .pending, .running: true
            case .answered, .failed: false
            }
        }
    }

    /// Runs `restart` as soon as the session is idle. A waiting restart
    /// never holds a message back: one sent meanwhile goes to this process,
    /// unless it queues behind a turn, whose end hands the queue to the new
    /// process.
    func restartWhenIdle(_ restart: @escaping () -> Bool) {
        pendingRestart = restart
        isRestartPending = true
        hasFailedRestart = false
        firePendingRestartIfIdle()
    }

    /// Anything still queued goes to this process, since no restart will
    /// carry it over now.
    func cancelPendingRestart() {
        clearPendingRestart()
        if !isWorking, !hasExited { sendNextQueuedMessage() }
    }

    private func clearPendingRestart() {
        pendingRestart = nil
        isRestartPending = false
        hasFailedRestart = false
    }

    /// Fails any side question still waiting, for a restart the user forces
    /// rather than waits for.
    func abandonUnansweredSideQuestions() {
        failUnansweredSideQuestions()
    }

    /// Whatever the old process's state makes busy — a turn ending, a
    /// subagent finishing, the background task list emptying — re-runs this
    /// through observation, so no single event has to remember to.
    ///
    /// A restart that fails to launch stays pending, and the next time the
    /// session goes busy and idle again retries it.
    @discardableResult
    private func firePendingRestartIfIdle() -> Bool {
        guard let restart = pendingRestart else { return false }
        if !isBusy {
            if restart() {
                clearPendingRestart()
                return true
            }
            hasFailedRestart = true
        }
        guard !isObservingForRestart else { return false }
        isObservingForRestart = true
        withObservationTracking {
            _ = isBusy
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                isObservingForRestart = false
                firePendingRestartIfIdle()
            }
        }
        return false
    }

    /// Carries over what only the old process held. A side question still
    /// waiting would never be answered here, so only settled ones move.
    func inherit(from previous: HeadlessSession) {
        sideQuestions = previous.sideQuestions.filter { question in
            switch question.state {
            case .answered, .failed: true
            case .pending, .running: false
            }
        } + sideQuestions
        openingMessage = openingMessage ?? previous.openingMessage
        unanswered = previous.unanswered.map(\.fromEarlierProcess) + unanswered
        if unsentPreamble.isEmpty { unsentPreamble = previous.unsentPreamble }
        titleRequester = previous.titleRequester
        hasUserSubmitted = hasUserSubmitted || previous.hasUserSubmitted
        rewoundBeforeMessageID = rewoundBeforeMessageID ?? previous.rewoundBeforeMessageID
        sessionCostUSD = sessionCostUSD ?? previous.sessionCostUSD
        contextWindow = contextWindow ?? previous.contextWindow
        contextUsedTokens = contextUsedTokens ?? previous.contextUsedTokens
        if previous.restartedAtTurnEnd { requestTitleIfDue() }
        hostMessagesToContinue = previous.hostMessagesToContinue
        // A repeated fork can have its cut refused too.
        if onCutRefused == nil { onCutRefused = previous.onCutRefused }
        turnRecovery.inherit(from: previous.turnRecovery, canContinue: !hasExited)
        // A cancel after the old session closed could not report itself.
        if !isWorking, !hasExited, turnRecovery.autoContinueAt == nil, statusEngine.ownStatus(forTab: tabID) == .monitoring {
            reportStatus(.awaitingReply, notifiable: false)
        }
    }

    /// The mode the CLI last confirmed, which decides Plume's own tool
    /// permissions. `permissionMode` moves before the CLI agrees, and keeps
    /// the last recognized mode when the CLI reports one Plume doesn't know.
    var confirmedPermissionMode: ReportedPermissionMode {
        permissionModeRequests.reported ?? .known(HeadlessCommand.launchPermissionMode(permissionMode))
    }

    private func recordReportedMode(_ token: String) {
        permissionModeRequests.confirm(reported: token)
        if let mode = PermissionMode.recognizing(token) { permissionMode = mode }
    }

    func setPermissionMode(_ mode: PermissionMode) {
        permissionMode = mode
        let requestID = nextRequestID()
        pendingControlRequests[requestID] = .setPermissionMode(mode)
        permissionModeRequests.didRequest(id: requestID)
        guard send(StreamJSONEncoder.setPermissionMode(mode.token, requestID: requestID)) else {
            pendingControlRequests[requestID] = nil
            return
        }
    }

    func setModel(_ newModel: AgentModel) {
        setModel(newModel, isUserChosen: true)
    }

    func setModel(_ newModel: AgentModel, isUserChosen: Bool) {
        model = newModel
        requestedModelID = newModel.id
        followsDefaultModel = false
        let requestID = nextRequestID()
        // With no process to ask, the pick stands for the next launch.
        guard send(StreamJSONEncoder.setModel(newModel.token, requestID: requestID)) else {
            modelRequests.didFailToRequest()
            return
        }
        modelRequests.didRequest(id: requestID)
        pendingControlRequests[requestID] = .setModel(newModel, isUserChosen: isUserChosen)
    }

    /// Moves to the default `token` names. `model` follows once the reply
    /// says what it resolved to.
    func setDefaultModel(token: String) {
        let requestID = nextRequestID()
        guard send(StreamJSONEncoder.setModel(token, requestID: requestID)) else {
            modelRequests.didFailToRequest()
            return
        }
        requestedModelID = token
        followsDefaultModel = true
        modelRequests.didRequest(id: requestID)
        pendingControlRequests[requestID] = .setDefaultModel(token: token)
    }

    /// Asks the CLI to name the conversation.
    ///
    /// The reply is what delivers the title. The CLI may also write an
    /// `ai-title` line for a session's first title — but only the first, and
    /// not every session gets one at all — so a re-title reaches the UI
    /// through the reply here or not at all.
    func requestSessionTitle(description: String) {
        let requestID = nextRequestID()
        pendingControlRequests[requestID] = .generateSessionTitle
        guard send(StreamJSONEncoder.generateSessionTitle(
            description: description,
            requestID: requestID
        )) else {
            pendingControlRequests[requestID] = nil
            return
        }
    }

    /// Publishes this conversation to claude.ai/code, or tears that down.
    ///
    /// `name` labels the session in the web UI. Set optimistically, the same
    /// way `model` and `permissionMode` are, and corrected by the reply — a
    /// disable is acknowledged with a bare success, so nothing corrects it
    /// and the optimistic value stands.
    ///
    /// `userChosen` is false for an enable Plume sends on its own, at launch
    /// or to follow Claude Code. The user's request records its intent when
    /// sent, and off if it is refused. An automatic enable records on only
    /// when it succeeds, so a tab nobody chose for never persists a bridge
    /// that was refused. Its refusal records nothing, since it may be
    /// transient: a tab already on keeps retrying on every resume.
    func setRemoteControl(enabled: Bool, name: String? = nil, userChosen: Bool = true) {
        enablesRemoteControlIfClaudeDefaultsOn = false
        if enabled { remoteControlName = name }
        let chosen: RemoteControlIntent? = userChosen ? (enabled ? .on : .off) : nil
        updateRemoteControl(enabled ? .connecting : .disconnected, chosen: chosen)
        let requestID = nextRequestID()
        latestRemoteControlRequestID = requestID
        pendingControlRequests[requestID] = .remoteControl(enabled: enabled, userChosen: userChosen)
        guard send(StreamJSONEncoder.remoteControl(
            enabled: enabled,
            name: name,
            requestID: requestID
        )) else {
            pendingControlRequests[requestID] = nil
            updateRemoteControl(enabled ? .failed("claude is not running.") : .disconnected)
            return
        }
    }

    /// Turns Remote Control on once the `initialize` reply says Claude Code's
    /// own setting is on. The user turning it on or off first wins.
    func enableRemoteControlIfClaudeDefaultsOn() {
        enablesRemoteControlIfClaudeDefaultsOn = true
    }

    /// Asks a side question, answered from main context without disturbing
    /// the main conversation. Follows the run entered here so its state can
    /// be corrected by the reply, the same way `setRemoteControl` does.
    func askSideQuestion(_ question: String) {
        let requestID = nextRequestID()
        sideQuestions.append(SideQuestion(id: requestID, question: question, askedAt: Date()))
        pendingControlRequests[requestID] = .sideQuestion(id: requestID)
        guard send(StreamJSONEncoder.sideQuestion(
            question: question,
            requestID: requestID
        )) else {
            pendingControlRequests[requestID] = nil
            updateSideQuestion(id: requestID) { $0.state = .failed("claude is not running.") }
            return
        }
    }

    /// Cuts the conversation back to just before `messageID` so it can be
    /// asked again, and puts the old text back in the composer to edit.
    ///
    /// `lastSeenMessageID` is the newest user message on screen; the CLI
    /// refuses the cut without it. A refusal is reported rather than
    /// swallowed: `turn_running` and `prompt_pending` mean "not right now",
    /// which the user can act on, not that anything went wrong.
    func rewindConversation(to messageID: String, lastSeenMessageID: String) {
        let requestID = nextRequestID()
        pendingControlRequests[requestID] = .rewind(targetID: messageID)
        guard send(StreamJSONEncoder.rewindConversation(
            targetMessageUUID: messageID,
            lastSeenMessageUUID: lastSeenMessageID,
            requestID: requestID
        )) else {
            pendingControlRequests[requestID] = nil
            rewindFailure = "claude is not running."
            return
        }
    }

    func setWorkingDirectory(
        _ path: String,
        trustedDirectory: String? = nil,
        completion: @escaping (ChangeDirectoryOutcome) -> Void
    ) {
        let requestID = nextRequestID()
        pendingControlRequests[requestID] = .setWorkingDirectory(completion: completion)
        guard send(StreamJSONEncoder.setWorkingDirectory(
            path: path,
            trustedDirectory: trustedDirectory,
            requestID: requestID
        )) else {
            pendingControlRequests[requestID] = nil
            completion(.failed("claude is not running."))
            return
        }
    }

    func requestContextUsage() {
        let requestID = nextRequestID()
        pendingControlRequests[requestID] = .contextUsage
        guard send(StreamJSONEncoder.getContextUsage(requestID: requestID)) else {
            pendingControlRequests[requestID] = nil
            return
        }
    }

    func dismissRewindFailure() {
        rewindFailure = nil
    }

    func refuseRestart(_ refusal: HeadlessRestart.Refusal) {
        restartRefusal = refusal
    }

    func dismissRestartRefusal() {
        restartRefusal = nil
    }

    private func applyRewind(in response: ControlResponse, targetID: String) {
        if response.isError {
            rewindFailure = response.errorMessage ?? "The conversation could not be rewound."
            return
        }
        guard response.payload["rewound"]?.boolValue == true else {
            let reason = response.payload["reason"]?.stringValue
            // The CLI's own word for it, which the wording shown to the user
            // deliberately does not repeat. A reason this does not recognize
            // reaches the user as a generic refusal, so without this there is
            // nothing to tell one apart from another.
            Log.agent.error("Rewind refused: \(reason ?? "no reason given", privacy: .public)")
            rewindFailure = Self.rewindRefusal(reason)
            return
        }
        // A refusal the user already saw would otherwise stay on screen
        // beside the rewind that did work.
        rewindFailure = nil
        rewoundBeforeMessageID = targetID
        hasUnsettledRewind = true
        sentMessages = []
        // The retained reply is the newest one, which the cut just dropped;
        // the transcript will never carry it, so nothing else retires it.
        streamingText = ""
        streamingThinking = ""
        streamingMessageID = nil
        streamingWrittenAt = nil
        // Straight into the draft rather than left for the view to consume:
        // the composer reads `DraftStore` for its text already, and a tab the
        // user has switched away from still gets its message back.
        if let prefill = response.payload["prefillText"]?.stringValue, !prefill.isEmpty {
            DraftStore.shared.setDraft(prefill, forTab: tabID)
        }
    }

    /// The CLI names the refusal rather than explaining it, and the ones a
    /// user can actually do something about are worth saying plainly.
    private static func rewindRefusal(_ reason: String?) -> String {
        switch reason {
        case "turn_running": "Wait for the current turn to finish."
        case "prompt_pending", "commands_queued": "Wait for the queued message to be sent."
        case "target_not_found": "That message is no longer part of this conversation."
        case "stale_target": "The conversation moved on. Try again."
        case "target_splits_tool_call": "That message can't be split from its tool call."
        default: "The conversation could not be rewound."
        }
    }

    func dismissRemoteControlNotice() {
        remoteControlNoticeDismissal?.cancel()
        remoteControlNotice = nil
    }

    private func updateSideQuestion(id: String, mutate: (inout SideQuestion) -> Void) {
        guard let index = sideQuestions.firstIndex(where: { $0.id == id }) else { return }
        mutate(&sideQuestions[index])
    }

    /// Nothing times out a control request, so a side question outstanding
    /// when the process dies would otherwise spin forever with no answer
    /// coming.
    private func failUnansweredSideQuestions() {
        for index in sideQuestions.indices {
            switch sideQuestions[index].state {
            case .pending, .running:
                sideQuestions[index].state = .failed("claude stopped before answering.")
            case .answered, .failed:
                continue
            }
        }
    }

    private func applyClaudeRemoteControlDefault(in response: ControlResponse) {
        let autoEnable = ClaudeRemoteControlDefault.autoEnable(inInitializeReply: response.payload)
        if let autoEnable { claudeRemoteControlDefault.record(autoEnable) }
        guard enablesRemoteControlIfClaudeDefaultsOn else { return }
        enablesRemoteControlIfClaudeDefaultsOn = false
        if autoEnable == true { setRemoteControl(enabled: true, userChosen: false) }
    }

    /// The one way `remoteControl` moves, so every change raises its notice.
    ///
    /// `chosen` is the intent to record, recorded even when the state
    /// doesn't move. `notify` is false only when the process dies: the tab
    /// already reports that, and a toast saying Remote Control turned off
    /// would blame the wrong thing.
    private func updateRemoteControl(
        _ new: RemoteControlState,
        chosen: RemoteControlIntent? = nil,
        notify: Bool = true
    ) {
        if let intent = chosen {
            onRemoteControlIntentChanged?(intent, intent == .on ? remoteControlName : nil)
        }
        guard new != remoteControl else { return }
        remoteControl = new
        remoteControlNoticeDismissal?.cancel()
        guard notify else {
            remoteControlNotice = nil
            return
        }
        remoteControlNotice = new
        // A failure stays until something else happens to it. Missing "it
        // worked" costs nothing; missing why it didn't leaves no trace.
        guard new.dismissesOnItsOwn else { return }
        remoteControlNoticeDismissal = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            self?.remoteControlNotice = nil
        }
    }

    /// No control request sets effort, so this rides `submit(text:)`
    /// as an ordinary user turn — the same path a typed `/effort` command
    /// would take — which is why changing effort is visible as a message in
    /// the chat. The value is tracked here regardless, so the composer's
    /// control reflects it immediately rather than waiting on that turn. With
    /// no process to tell, the relaunch passes it as `--effort`.
    func setEffort(_ newEffort: AgentEffort) {
        effort = newEffort
        pickedEffort = newEffort
        guard !hasExited else { return }
        let command: [UserContentBlock] = [.text(ModelEffortCommand.setEffort(newEffort))]
        _ = submit(QueuedMessage(parts: [.plume(command)], isSettingsCommand: true), midTurn: queuedMessageDelivery())
    }

    func resolve(_ permission: PendingPermission, with decision: PermissionDecision) {
        pendingPermissions.removeAll { $0.id == permission.id }
        if StartApprovals.raised(permission) {
            startApprovals.settle(permission.id, decision)
            reportPendingPermissions()
            return
        }
        if case .allow = decision, permission.toolName == PlumeMCPTool.startSession.qualifiedName,
           let toolUseID = permission.toolUseID {
            userApprovedStarts[toolUseID] = permission.startTerms
        }
        send(StreamJSONEncoder.permissionResponse(requestID: permission.id, decision: decision))
        reportPendingPermissions()
    }

    /// Allows the call and applies `suggestion`. The CLI applies a mode or
    /// folder grant without reporting it until the next `init`, so the
    /// session records both here: the composer shows the new mode at once,
    /// and a granted folder joins the tab's list so a restart keeps it.
    func resolve(_ permission: PendingPermission, accepting suggestion: PermissionSuggestion) {
        resolve(permission, with: .allow(updatedInput: permission.input, updatedPermissions: [suggestion.raw]))
        switch suggestion.kind {
        case .setMode(let token):
            recordReportedMode(token)
        case .addDirectories(let directories):
            grantDirectories(directories)
        case .allowRules:
            break
        }
    }

    /// Whether the user allowed this `start_session` call from the
    /// permission prompt. Each approval answers once.
    func takeUserApproval(ofStart toolUseID: String?) -> ChildSessionPermissions.Terms? {
        toolUseID.flatMap { userApprovedStarts.removeValue(forKey: $0) }
    }

    /// Approves an `ExitPlanMode` call. Allowing the call only answers the
    /// tool; the CLI has no field on that response for changing mode
    /// (`docs/headless-protocol.md`), so leaving plan mode takes the separate
    /// `set_permission_mode` request the TUI's Shift+Tab sends on this same
    /// action. Without it the session stays in `plan` and never starts work.
    func approvePlan(_ permission: PendingPermission) {
        resolve(permission, with: .allow(updatedInput: permission.input))
        setPermissionMode(.auto)
    }

    /// Approves the plan and sends `feedback` as an ordinary user turn.
    ///
    /// The note cannot ride the permission response: `ExitPlanMode` declares
    /// no input fields — it reads the plan from `planFilePath` — so an extra
    /// key on `updatedInput` is dropped without a diagnostic, and there is no
    /// allow-with-message on the wire (`docs/headless-protocol.md`). A user
    /// turn is the only path that reliably reaches the model. Mid-turn it goes
    /// alone as a `next` line, whatever `queuedMessageDelivery` says, so the
    /// main agent reads it as it starts on the plan. A subagent's plan never
    /// sees it. Messages already queued stay queued, since the user approved
    /// rather than sent them.
    func approvePlan(_ permission: PendingPermission, feedback: String) {
        approvePlan(permission)
        let blocks = [UserContentBlock.text(feedback)].normalized
        guard blocks.hasContent else { return }
        let message = QueuedMessage(parts: [.user(blocks)])
        guard isWorking, !isRestarting else {
            submit(message, midTurn: .endOfTurn)
            return
        }
        sendIntoRunningTurn([message], requeueAtFront: false)
    }

    /// Answers an `AskUserQuestion`, keyed by question text to chosen labels.
    func answer(_ permission: PendingPermission, answers: [String: String]) {
        let input = StreamJSONEncoder.answeredQuestionInput(
            original: permission.input,
            answers: answers
        )
        resolve(permission, with: .allow(updatedInput: input))
    }

    // MARK: - Receiving

    /// `internal` rather than `private` so tests can feed it a decoded
    /// message directly, without a real process.
    func handle(_ message: StreamJSONMessage) {
        hasStarted = true
        switch message {
        case .rateLimit(let info):
            quotaStore.record(info)

        case .initialized(let info):
            if !info.sessionID.isEmpty { sessionID = info.sessionID }
            hasReportedModeAndModel = true
            recordTools(info.tools)
            adoptReportedDirectories(info.additionalDirectories)
            if let reported = info.model, let recognized = AgentModel.recognizing(reported) {
                // A `model` setting of "default" is reported back unresolved.
                model = reported == "default" ? modelCatalog?.defaultModel ?? recognized : recognized
                modelRequests.confirm(running: model)
            }
            if let reported = info.permissionMode { recordReportedMode(reported) }

        case .status(let status, let reportedMode):
            if let reportedMode { recordReportedMode(reportedMode) }
            // Only the main thread reports this, and a notification-woken
            // turn reports it seconds before its first envelope — long enough
            // for its subagent's finish to read as the task settling.
            guard status == "requesting", !hasExited else { break }
            // A request carries everything queued before it, so whatever
            // `sendNow` wrote is in front of the model from here, and its
            // chip becomes a row until the transcript writes the line.
            let taken = deliveringMessages
            if !taken.isEmpty {
                for message in taken {
                    recordSent(message.turn, uuid: message.id, liveMessageID: streamingMessageID)
                }
                deliveringMessages = []
            }
            if !isWorking || heldResult != nil {
                if let heldResult, !taken.isEmpty, taken.allSatisfy(\.isUnasked) {
                    beginTurn(on: taken, after: heldResult)
                } else {
                    beginUnpromptedTurn()
                }
                if !taken.isEmpty, taken.allSatisfy(\.isStopped) { stopTurnOnStoppedMessages() }
            }

        case .bridgeState(let bridge):
            let new = remoteControl.applying(bridge)
            let recoverable = if case .failed = new { true } else { false }
            updateRemoteControl(new, chosen: recoverable ? RemoteControlState.impliedIntent(for: bridge) : nil)

        case .controlRequestProgress(let requestID):
            updateSideQuestion(id: requestID) { $0.state = .running }

        case .backgroundTasksChanged(let tasks):
            // An event decoded before the process exited can land after it.
            guard !hasExited else { break }
            let now = Date()
            let hadBackgroundTasks = hasRunningBackgroundTasks
            backgroundTasks.replaceLive(tabID: tabID, entries: tasks.compactMap { task in
                task.trackedKind.map {
                    BackgroundTaskTracker.Entry(
                        id: task.id,
                        kind: $0,
                        description: task.description,
                        startedAt: task.startTime ?? now,
                        expiresAt: nil,
                        parentAgentID: task.parentTaskID,
                        derivesOutputPath: task.derivesOutputPath
                    )
                }
            })
            reportLiveSubagents(running: tasks.contains(where: \.isSubagent))
            if hadBackgroundTasks, !hasRunningBackgroundTasks, !isWorking { beginBackgroundTaskWakeHold() }

        case .streamEvent(let event):
            // A turn can produce several messages: answering a question or
            // approving a tool resumes the same turn with a fresh one. Each
            // starts the live text over, or the earlier message stays stuck in
            // front of it and never matches what the transcript writes.
            if event.eventType == "message_start" {
                streamingText = ""
                streamingThinking = ""
                streamingMessageID = event.messageID
                streamingWrittenAt = nil
            }
            if let delta = event.textDelta { streamingText += delta }
            if let delta = event.thinkingDelta { streamingThinking += delta }

        case .assistant(let envelope):
            // History comes from the transcript file, which the parser already
            // renders. The envelope only marks that the turn is producing
            // content — but a task notification starts a turn with no host
            // input, so this is the only thing that reports one at all.
            //
            // A background subagent streams its own envelopes between the
            // main agent's turns, and no `result` follows them.
            guard envelope.parentToolUseID == nil else { break }
            forkCutPoint.assistant(envelope)
            if !isWorking, !hasExited { beginUnpromptedTurn() }
            steerMessagesAwaitingToolCall()
            if let id = envelope.raw["id"]?.stringValue {
                if id == streamingMessageID { streamingWrittenAt = Date() }
                lastAssistantMessageID = id
                if envelope.raw["content"]?.arrayValue?.contains(where: { $0["type"]?.stringValue == "text" }) == true {
                    lastReplyMessageID = id
                }
            }
            if permissionMode == .plan, let runs = model,
               let observation = PlanModeModel.observation(replyModel: envelope.raw["model"]?.stringValue, runs: runs) {
                observedPlanModel = observation
            }

        case .user(let envelope):
            if envelope.parentToolUseID == nil { forkCutPoint.user(envelope) }

        case .result(let result):
            forkCutPoint.turnEnded()
            endTurn(result)

        case .controlRequest(let request):
            handle(request)

        case .controlResponse(let response):
            handle(response)

        case .controlCancel(let requestID):
            // The CLI no longer needs an answer; drop any UI for it.
            pendingPermissions.removeAll { $0.id == requestID }
            reportPendingPermissions()

        case .unknown:
            break
        }
    }

    private func handle(_ request: ControlRequest) {
        // Plume sends no work secret, so the bridge should never ask for a
        // fresher one. If it does, a bare success says "nothing to offer" —
        // dropping the request would leave the CLI waiting on its timeout.
        if request.subtype == "remote_control_work_secret" {
            send(StreamJSONEncoder.controlSuccess(requestID: request.requestID))
            return
        }
        if request.subtype == "mcp_message" {
            handleMCPMessage(request)
            return
        }
        guard request.subtype == "can_use_tool" else { return }
        if let server = mcpServer, let tool = request.toolName,
           let decision = server.decision(toolName: tool, input: request.input, permissionMode: confirmedPermissionMode.known) {
            send(StreamJSONEncoder.permissionResponse(requestID: request.requestID, decision: decision))
            return
        }
        let name = request.toolName ?? "Tool"
        let startTerms = mcpServer?.startTerms(toolName: name, input: request.input)
        pendingPermissions.append(PendingPermission(
            id: request.requestID,
            toolName: name,
            displayName: MCPToolLabel(toolName: name, serverName: request.mcpServerName)?.title ?? request.displayName ?? name,
            input: request.input,
            description: request.description,
            decisionReason: startTerms?.reason ?? request.decisionReason,
            toolUseID: request.toolUseID,
            agentID: request.agentID,
            interactive: InteractiveToolPayload.decoding(name: name, input: request.input),
            suggestions: request.permissionSuggestions,
            mcpServerName: request.mcpServerName,
            startTerms: startTerms
        ))
        reportPendingPermissions()
    }

    /// The CLI sends the first of these before it answers `initialize`, so
    /// they are answered whatever state the handshake is in.
    private func handleMCPMessage(_ request: ControlRequest) {
        guard let server = mcpServer, request.serverName == server.name, let message = request.message else {
            send(StreamJSONEncoder.mcpResponse(
                requestID: request.requestID,
                message: PlumeMCPServer.unknownServerReply(to: request.message, named: request.serverName)
            ))
            return
        }
        Task { [weak self] in
            let reply = await server.handle(message)
            self?.send(StreamJSONEncoder.mcpResponse(requestID: request.requestID, message: reply))
        }
    }

    /// Tells the status engine what the tab is waiting on, derived from every
    /// request still outstanding rather than from whichever arrived last.
    ///
    /// With nothing left pending the tab reports the turn it is actually in,
    /// so answering the last prompt resumes `working` mid-turn but answering
    /// a stale one after the turn ended does not claim work that stopped. A
    /// process that has already exited keeps whatever `handleExit` decided.
    private func reportPendingPermissions() {
        guard !hasExited else { return }
        let resting: TaskStatus = isWorking ? .working : statusUnlessContinuing(.awaitingReply)
        let status = Self.attentionStatus(for: pendingPermissions, hasPendingOffer: !pendingOffers.isEmpty) ?? resting
        reportStatus(status)
    }

    func setOffer(_ toolUseID: String, waitsForUser: Bool) {
        if waitsForUser {
            if pendingOffers.insert(toolUseID).inserted { reportPendingPermissions() }
            return
        }
        guard pendingOffers.remove(toolUseID) != nil else { return }
        reportWithdrawn(.questionAsked)
    }

    func askToStart(_ permission: PendingPermission) async -> StartApproval {
        let answer = await startApprovals.answer(to: permission.id) {
            pendingPermissions.append(permission)
            reportPendingPermissions()
        }
        if answer == .withdrawn, pendingPermissions.contains(permission) {
            pendingPermissions.removeAll { $0.id == permission.id }
            reportWithdrawn(.permissionNeeded)
        }
        return answer
    }

    /// Reports the status after something of Plume's own that kept the tab at
    /// `status` stopped waiting for the user.
    private func reportWithdrawn(_ status: TaskStatus) {
        guard !hasExited else { return }
        if Self.attentionStatus(for: pendingPermissions, hasPendingOffer: !pendingOffers.isEmpty) != nil || isWorking {
            reportPendingPermissions()
            return
        }
        // A turn that ended meanwhile reported its own status over this one,
        // as an interrupt does, and that status stands.
        guard statusEngine.ownStatus(forTab: tabID) == status else { return }
        reportStatus(statusUnlessContinuing(.awaitingReply), notifiable: false)
    }

    /// What the tab is waiting on, or nil when it is waiting on nothing.
    ///
    /// More than one request can be outstanding at once, so this ranks them:
    /// a plan gate decides the most and an ordinary tool call the least.
    static func attentionStatus(for pending: [PendingPermission], hasPendingOffer: Bool = false) -> TaskStatus? {
        var status: TaskStatus? = hasPendingOffer ? .questionAsked : nil
        for permission in pending {
            let candidate: TaskStatus = switch permission.interactive {
            case .plan: .planApproval
            case .questions: .questionAsked
            case nil: .permissionNeeded
            }
            if candidate.priority > (status?.priority ?? -1) { status = candidate }
        }
        return status
    }

    private func handle(_ response: ControlResponse) {
        guard let pending = pendingControlRequests.removeValue(forKey: response.requestID) else { return }
        switch pending {
        case .initialize:
            applyReportedCommands(in: response)
            modelCatalog = ClaudeModelCatalog(payload: response.payload)
            applyClaudeRemoteControlDefault(in: response)
        case .setModel(let requested, let isUserChosen):
            applyModelReply(response, requested: ModelRequests.Selection(
                model: requested, requestedID: requested.id, isUserChosen: isUserChosen
            ))
        case .setDefaultModel(let token):
            let reported = response.payload["model"]?.stringValue.flatMap(AgentModel.recognizing)
            if followsDefaultModel, !response.isError, let reported { model = reported }
            applyModelReply(response, requested: ModelRequests.Selection(
                model: reported, requestedID: token, followsDefault: true
            ))
        case .remoteControl(let enabled, let userChosen):
            let isLatest = response.requestID == latestRemoteControlRequestID
            let chosen: RemoteControlIntent? = if !isLatest {
                nil
            } else if userChosen {
                response.isError ? .off : nil
            } else {
                !response.isError && enabled ? .on : nil
            }
            updateRemoteControl(RemoteControlState.applying(
                response: response,
                enabled: enabled,
                current: remoteControl
            ), chosen: chosen)
        case .generateSessionTitle:
            applyGeneratedTitle(in: response)
        case .setPermissionMode(let mode):
            applyPermissionModeReply(response, requested: mode)
        case .sideQuestion(let id):
            applySideQuestionAnswer(in: response, id: id)
        case .rewind(let targetID):
            applyRewind(in: response, targetID: targetID)
        case .withdraw(let message, let completion):
            applyWithdrawal(response, of: message, completion: completion)
        case .interrupt:
            break
        case .setWorkingDirectory(let completion):
            completion(ChangeDirectoryOutcome(response: response))
        case .contextUsage:
            if response.isError {
                Log.agent.error("Context usage request failed: \(response.errorMessage ?? "unknown", privacy: .public)")
            }
            contextBreakdown = response.isError ? nil : ContextUsageBreakdown(payload: response.payload)
        }
    }

    private func applyModelReply(_ response: ControlResponse, requested: ModelRequests.Selection) {
        if response.isError {
            Log.agent.error("Model change refused: \(response.errorMessage ?? "unknown", privacy: .public)")
        }
        guard let accepted = modelRequests.applyReply(
            requestID: response.requestID, selection: requested, isError: response.isError
        ) else { return }
        model = accepted.model
        requestedModelID = accepted.requestedID
        followsDefaultModel = accepted.followsDefault
        onModelReverted?(accepted)
    }

    private func applyPermissionModeReply(_ response: ControlResponse, requested mode: PermissionMode) {
        if response.isError {
            Log.agent.error("Permission mode change refused: \(response.errorMessage ?? "unknown", privacy: .public)")
        }
        let outcome = permissionModeRequests.applyReply(
            requestID: response.requestID,
            mode: mode,
            isError: response.isError
        )
        if case .revert(let confirmed) = outcome { permissionMode = confirmed }
    }

    private func applySideQuestionAnswer(in response: ControlResponse, id: String) {
        if response.isError {
            updateSideQuestion(id: id) {
                $0.state = .failed(response.errorMessage ?? "The side chat failed to answer.")
            }
            return
        }
        guard let answer = response.payload["response"]?.stringValue else {
            updateSideQuestion(id: id) { $0.state = .failed("No answer was returned.") }
            return
        }
        updateSideQuestion(id: id) {
            $0.state = .answered(answer)
            $0.answeredAt = .now
        }
    }

    /// Titling is best-effort. A description the CLI will not title is
    /// answered with a null title rather than an error, so both outcomes
    /// mean the same thing here: keep whatever the tab is already called.
    private func applyGeneratedTitle(in response: ControlResponse) {
        if response.isError {
            Log.agent.error("Session title request failed: \(response.errorMessage ?? "unknown", privacy: .public)")
            return
        }
        guard let title = response.payload["title"]?.stringValue,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }
        TitleStore.shared.setTitle(title, forTab: tabID, source: .reply)
    }

    private func recordTools(_ names: [String]) {
        guard names != toolNames else { return }
        toolNames = names
        Log.agent.info("Tools for tab \(self.tabID.uuidString, privacy: .public) (\(names.count)): \(names.joined(separator: ", "), privacy: .public)")
    }

    private func applyReportedCommands(in response: ControlResponse) {
        let commands = response.payload["commands"]?.arrayValue ?? []
        guard !commands.isEmpty else { return }
        slashCommands = commands.compactMap { value in
            guard let object = value.objectValue, let name = object["name"]?.stringValue else { return nil }
            return SlashCommand(
                name: name,
                description: object["description"]?.stringValue ?? "",
                argumentHint: object["argumentHint"]?.stringValue ?? ""
            )
        }
        // Matches what `ChatComposer` reads back: wherever the tab is now,
        // else where it started.
        SlashCommandMemory.shared.remember(
            slashCommands,
            inDirectory: TabDirectoryStore.shared.directory(forTab: tabID) ?? launchDirectory
        )
    }

    private func beginTurn() {
        streamingText = ""
        streamingThinking = ""
        streamingMessageID = nil
        streamingWrittenAt = nil
        beginUnpromptedTurn()
    }

    /// A turn nothing here asked for, so the streamed text stays put: a
    /// `message_start` clears it, and clearing it now would drop the previous
    /// turn's reply before the transcript has caught up with it.
    private func beginUnpromptedTurn() {
        endDeliveryHold()
        lastReplyMessageID = nil
        turnHostMessages += hostMessagesAwaitingTurn
        hostMessagesAwaitingTurn = HostMessageTally()
        isWorking = true
        lastError = nil
        turnRecovery.turnBegan()
        wasInterrupted = false
        // A background subagent's request may still wait for the user.
        reportStatus(Self.attentionStatus(for: pendingPermissions) ?? .working)
        endSubagentWakeHold()
        endBackgroundTaskWakeHold()
    }

    private func endDeliveryHold() {
        deliveryHold?.cancel()
        deliveryHold = nil
        heldResult = nil
    }

    /// The CLI lists a subagent from launch, well before the turn that
    /// spawned it reports its `result`, so this keeps that turn's end from
    /// reading as settled while the transcript scan catches up.
    ///
    /// A finished background subagent wakes the main agent, whose turn starts
    /// about a tenth of a second after the list drops it. Between turns the
    /// drop is held for `subagentWakeGrace`, so that gap never reads as the
    /// turn being over; the woken turn starting ends the hold early.
    private func reportLiveSubagents(running: Bool) {
        if running || isWorking {
            endSubagentWakeHold(running: running)
            return
        }
        guard statusEngine.hasLiveSubagents(tabID: tabID), subagentWakeHold == nil else { return }
        subagentWakeHold = Task { [weak self, grace = subagentWakeGrace] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled else { return }
            self?.endSubagentWakeHold()
        }
    }

    /// A closed session's tab may already belong to the session replacing it.
    private func endSubagentWakeHold(running: Bool = false) {
        subagentWakeHold?.cancel()
        subagentWakeHold = nil
        guard !isClosed else { return }
        statusEngine.setLiveSubagentActivity(tabID: tabID, working: running)
    }

    /// A finished background task wakes the main agent with a
    /// `<task-notification>` turn, so a restart waits out the same gap that
    /// `subagentWakeGrace` covers for subagents.
    private func beginBackgroundTaskWakeHold() {
        backgroundTaskWakeHold?.cancel()
        let id = UUID()
        let cancel = wakeGraceScheduler.schedule(after: subagentWakeGrace) { [weak self] in
            Task { @MainActor in
                guard let self, self.backgroundTaskWakeHold?.id == id else { return }
                self.backgroundTaskWakeHold = nil
            }
        }
        backgroundTaskWakeHold = WakeHold(id: id, cancel: cancel)
    }

    private func endBackgroundTaskWakeHold() {
        backgroundTaskWakeHold?.cancel()
        backgroundTaskWakeHold = nil
    }

    private func adoptReportedDirectories(_ reported: [String]) {
        let known = Set(
            (launchAdditionalDirectories + [launchDirectory].compactMap { $0 } + declinedDirectories())
                .compactMap { AdditionalDirectories.normalized($0) }
        )
        var adopted: [String] = []
        for path in reported {
            guard let normalized = AdditionalDirectories.normalized(path),
                  !known.contains(normalized), !adopted.contains(normalized)
            else { continue }
            adopted.append(normalized)
        }
        guard !adopted.isEmpty else { return }
        launchAdditionalDirectories += adopted
        onAdoptDirectories?(adopted)
    }

    /// Unlike an adoption, a grant is the user's own choice, so it reaches
    /// folders they once removed from the tab.
    private func grantDirectories(_ paths: [String]) {
        let known = Set(
            (launchAdditionalDirectories + [launchDirectory].compactMap { $0 })
                .compactMap { AdditionalDirectories.normalized($0) }
        )
        var granted: [String] = []
        for path in paths {
            guard let normalized = AdditionalDirectories.normalized(path),
                  !known.contains(normalized), !granted.contains(normalized)
            else { continue }
            granted.append(normalized)
        }
        guard !granted.isEmpty else { return }
        launchAdditionalDirectories += granted
        onGrantDirectories?(granted)
    }

    /// Puts messages back in the queue without sending them, for a restart
    /// whose new process failed to launch: a reconnect delivers them.
    func requeue(_ messages: [QueuedMessage]) {
        queue.append(contentsOf: messages)
        dropSettingsCommands()
        if queue.contains(where: { !$0.isRecoveryContinue }) { hasUserSubmitted = true }
    }

    /// The next launch passes the setting itself.
    private func dropSettingsCommands() {
        if queue.contains(where: \.isSettingsCommand) { queue.removeAll(where: \.isSettingsCommand) }
    }

    /// Shown for an error result that carries no text, until the CLI's own
    /// stderr explains it as the process exits.
    static let unexplainedTurnFailure = "The turn failed."

    private func endTurn(_ result: TurnResult) {
        usagePoller.turnEnded()
        if let cost = result.totalCostUSD { sessionCostUSD = max(cost, sessionCostUSD ?? 0) }
        if let window = result.contextWindow { contextWindow = window }
        if let used = result.contextUsedTokens { contextUsedTokens = used }
        guard deliveringMessages.isEmpty else {
            holdTurnEnd(result)
            return
        }
        finishTurn(result)
    }

    /// The turn reads as still running through the hold, so the gap before
    /// the CLI's next turn neither announces a finished turn nor sends the
    /// next queued message into it.
    private func holdTurnEnd(_ result: TurnResult) {
        endDeliveryHold()
        heldResult = result
        deliveryHold = Task { [weak self, grace = deliveryGrace] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, let self, let held = self.heldResult else { return }
            self.deliveryHold = nil
            self.heldResult = nil
            self.deliveringMessages.removeAll { $0.isStopped && $0.state != .withdrawing }
            let unread = HostMessageTally(self.deliveringMessages.flatMap(\.turn.hosts))
            self.turnHostMessages -= unread
            self.hostMessagesAwaitingTurn += unread
            self.finishTurn(held)
        }
    }

    /// The running turn's outcome, from the messages counted for it so far.
    private func outcome(of result: TurnResult) -> AgentTurnOutcome {
        AgentTurnOutcome(
            text: result.text,
            isError: result.isError && !wasInterrupted,
            wasInterrupted: wasInterrupted,
            isHostDriven: turnHostMessages.all > 0,
            isParentDriven: turnHostMessages.fromParent > 0,
            replyID: (result.isError && !wasInterrupted) || (result.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil : lastReplyMessageID
        )
    }

    /// Begins the turn the CLI runs on `messages`, which missed the turn
    /// `held` ended. That turn reports by itself, or the reply to messages no
    /// one asked for would stand in for its report. The queue stays put,
    /// since the CLI is already working.
    private func beginTurn(on messages: [DeliveringMessage], after held: TurnResult) {
        let missed = HostMessageTally(messages.flatMap(\.turn.hosts))
        turnHostMessages -= missed
        let outcome = outcome(of: held)
        turnHostMessages = missed
        beginUnpromptedTurn()
        onTurnFinished?(outcome)
    }

    private func finishTurn(_ result: TurnResult) {
        retireSentMessagesAfterGrace(retiringFirstMessage: !result.isError && startFailure == nil)
        // Before the queue moves on, so they can ride its next message.
        reportMissedTurn(takeMessagesAwaitingToolCall())
        if wasInterrupted { returnToHost(queue.takeUnasked(), .undelivered) }
        var outcome = outcome(of: result)
        let endedHostMessages = turnHostMessages
        turnHostMessages = HostMessageTally()
        // Last, so a message the observer sends finds the queue already moved on.
        defer { onTurnFinished?(outcome) }
        isWorking = false
        if result.isError, !wasInterrupted { lastError = result.text ?? result.missingSessionError ?? Self.unexplainedTurnFailure }
        if !result.isError {
            unanswered = []
            transcriptRetention.claudeTurnFinished()
        }
        // Before the status, which says whether Claude will continue on its own.
        turnRecovery.turnEnded(result, wasInterrupted: wasInterrupted, rejectedLimit: quotaStore.rejectedLimit(at: Date()), error: lastError)
        keepHostMessagesToContinue(endedHostMessages)
        // The streamed text is not cleared here — see its declaration.
        if wasInterrupted {
            // The turn ends as an error because it was cut short, but the user
            // is who cut it — blaming the agent would send them looking for a
            // failure that never happened.
            reportStatus(.interrupted)
        } else if result.isError {
            reportStatus(statusUnlessContinuing(.error), notifiable: hasUserSubmitted)
        } else {
            // The transcript read that would report this lands after the
            // status, so a quit in between would store the previous message.
            if let id = lastAssistantMessageID {
                TranscriptStore.shared.streamReportedLatestMessage(tabID: tabID, messageID: id)
            }
            // A background subagent's request may still wait for the user.
            reportStatus(Self.attentionStatus(for: pendingPermissions) ?? statusUnlessContinuing(.awaitingReply))
        }
        lastAssistantMessageID = nil
        wasInterrupted = false
        hasCompletedTurn = true
        hasUnsettledRewind = false
        restartedAtTurnEnd = pendingRestart != nil && !isBusy
        if firePendingRestartIfIdle() { return }
        restartedAtTurnEnd = false
        requestTitleIfDue()
        // With no transcript to resume, a queued message would only fail too.
        if result.missingSessionError == nil {
            outcome.askedTurnFollows = sendNextQueuedMessage()
        }
    }

    /// Called when the opening message is sent, and again at the end of
    /// every turn — the second call is what catches a plan naming the work
    /// better than the opening message did, since a plan usually is not
    /// written yet when the turn that produces it begins.
    private func requestTitleIfDue() {
        guard let tab = titleContextProvider?(tabID) else { return }
        let plan = TranscriptStore.shared.transcript(forTab: tabID)?.planFilePath
        let context = SessionTitleRequester.Context(
            transport: tab.transport,
            userTaskName: tab.userTaskName,
            openingMessage: openingMessage,
            planFilePath: plan,
            planTitle: plan.flatMap(Self.planHeading(atPath:)),
            hasExistingTitle: hasGeneratedTitle
        )
        guard let description = titleRequester.descriptionForTitleRequest(context) else { return }
        requestSessionTitle(description: description)
    }

    /// Whether this conversation has already been named by a model, as
    /// opposed to labelled with the first user message: either the
    /// transcript carries an `ai-title` of its own, or `TitleStore` already
    /// ranks this tab's title as `.transcript` or `.reply`.
    private var hasGeneratedTitle: Bool {
        switch TitleStore.shared.source(forTab: tabID) {
        case .transcript, .reply, .custom: return true
        case .fallback, nil: break
        }
        // Reads the whole transcript on the main actor, so only for a tab
        // with no title yet, whose transcript is short.
        guard let path = TranscriptStore.shared.watchedPath(forTab: tabID) else { return false }
        return SessionJSONLReader.latestAITitle(atPath: path) != nil
    }

    /// What a plan calls itself, for titling from the plan rather than the
    /// opening message. Nil while the file is empty or has no heading yet,
    /// which is the ordinary state early in a plan the agent is still writing.
    private static func planHeading(atPath path: String) -> String? {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        return PlanSummary.title(of: contents)
    }

    /// Whether the turn it began carries a message someone asked for.
    @discardableResult
    private func sendNextQueuedMessage() -> Bool {
        guard !queue.isEmpty else { return false }
        let next = queue.removeFirst()
        return startTurn(carrying: [next]) && next.parts.areAskedFor
    }

    private func handleExit(status: Int32, errorLine: String?) {
        hasExited = true
        restartRefusal = nil
        let unfinished = isWorking && !isClosed
        let carried = turnHostMessages
        turnHostMessages = HostMessageTally()
        hostMessagesAwaitingTurn = HostMessageTally()
        // The next launch reads the tab's list anyway.
        clearPendingRestart()
        isWorking = false
        endDeliveryHold()
        keepDelivering()
        dropSentMessages()
        streamingText = ""
        streamingThinking = ""
        streamingMessageID = nil
        streamingWrittenAt = nil
        exitStatus = status
        process = nil
        failedOverADraft = DraftStore.shared.hasDraft(forTab: tabID)
        if let errorLine, lastError == Self.unexplainedTurnFailure {
            lastError = errorLine
        } else if status != 0, lastError == nil {
            lastError = errorLine ?? "claude exited with status \(status)"
        }
        let refusedCut = launchCut != nil && !hasCompletedTurn && status != 0
            && ChatStartFailure.refusesCut(error: errorLine)
        // Anything still pending will never be answered now.
        mcpServer?.cancelAllCalls()
        startApprovals.withdrawAll()
        pendingPermissions.removeAll()
        failUnansweredSideQuestions()
        for case .withdraw(_, let completion) in pendingControlRequests.values { completion(nil) }
        failPendingWorkingDirectoryRequests()
        if pendingControlRequests.values.contains(where: { if case .generateSessionTitle = $0 { true } else { false } }) {
            titleRequester.requestWentUnanswered()
        }
        pendingControlRequests.removeAll()
        // The CLI reports nothing on its way out, and a task it orphans is
        // beyond anything Plume can see.
        if !isClosed { backgroundTasks.replaceLive(tabID: tabID, entries: []) }
        endSubagentWakeHold()
        endBackgroundTaskWakeHold()
        // The bridge cannot outlive the process that served it.
        updateRemoteControl(.disconnected, notify: false)
        // First, so a relaunch without the cut carries them too.
        let unread = settleUnread()
        dropSettingsCommands()
        if refusedCut, onCutRefused?() == true {
            Log.agent.info("The CLI refused the fork's cut for tab \(self.tabID, privacy: .public); relaunched without it")
            return
        }
        if status == 0 {
            switch unread {
            case .requeued: preflightFailure = .exitedUnread
            case .returnedToComposer where !wasInterrupted: preflightFailure = .exitedUnanswered
            case .heldForRetry where !wasInterrupted: preflightFailure = .exitedUnfinished
            case .returnedToComposer, .heldForRetry, .nothing: break
            }
        }
        if lastError == nil { lastError = preflightFailure?.detail }
        // A process the user stopped exits non-zero, which is not a failure
        // worth reporting as one.
        let reported: TaskStatus = if status == 0, unread == .nothing {
            .awaitingReply
        } else if wasInterrupted {
            .interrupted
        } else {
            .error
        }
        turnRecovery.processExited(
            midTurn: unfinished && !wasInterrupted && hasReportedModeAndModel,
            afterStarting: hasStarted,
            error: lastError
        )
        reportStatus(statusUnlessContinuing(reported), notifiable: reported != .error || hasUserSubmitted)
        if unfinished {
            keepHostMessagesToContinue(carried)
            onTurnFinished?(AgentTurnOutcome(
                text: lastError ?? "claude exited with status \(status)",
                isError: !wasInterrupted,
                wasInterrupted: wasInterrupted,
                isHostDriven: carried.all > 0,
                isParentDriven: carried.fromParent > 0,
                exitedMidTurn: true
            ))
        }
    }

    private func keepHostMessagesToContinue(_ ended: HostMessageTally) {
        // A continue that waits to be sent again still holds its own.
        guard !queue.contains(where: \.isRecoveryContinue) else { return }
        hostMessagesToContinue = turnRecovery.reason?.offersContinue == true ? ended : HostMessageTally()
    }

    private func statusUnlessContinuing(_ status: TaskStatus) -> TaskStatus {
        turnRecovery.autoContinueAt == nil ? status : .monitoring
    }

    private func reportStatus(_ status: TaskStatus, notifiable: Bool = true) {
        guard !isClosed else { return }
        statusEngine.setStatus(status, taskID: taskID, tabID: tabID, notifiable: notifiable)
    }

    #if DEBUG
    /// Stands in for the process in tests, so a request reaches the wire and
    /// its reply can be correlated without spawning `claude`.
    @ObservationIgnored var debugLineSink: ((String) -> Void)?
    #endif

    @discardableResult
    private func send(_ line: String?) -> Bool {
        #if DEBUG
        if let line, let debugLineSink {
            debugLineSink(line)
            return true
        }
        #endif
        guard let line, let process else { return false }
        return process.send(line: line)
    }

    private func nextRequestID() -> String {
        nextRequestNumber += 1
        return "plume-\(nextRequestNumber)"
    }

    /// A request whose reply carries something Plume acts on, remembered by
    /// id until it arrives. Replies to everything else are ignored.
    private enum PendingControlRequest {
        case initialize
        case setModel(AgentModel, isUserChosen: Bool)
        case setDefaultModel(token: String)
        case remoteControl(enabled: Bool, userChosen: Bool)
        case generateSessionTitle
        case setPermissionMode(PermissionMode)
        case sideQuestion(id: String)
        case rewind(targetID: String)
        case contextUsage
        case interrupt
        case withdraw(DeliveringMessage, completion: ([UserContentBlock]?) -> Void)
        case setWorkingDirectory(completion: (ChangeDirectoryOutcome) -> Void)
    }
}

/// A message written into the running turn with `priority: "next"`, named by
/// the `uuid` its line carried so `cancel_async_message` can withdraw it.
struct DeliveringMessage: Identifiable, Equatable {
    enum State: Equatable {
        case delivering
        /// A withdrawal is in flight.
        case withdrawing
        /// The CLI refused a withdrawal because the model already has it.
        case absorbed
    }

    let id: String
    var turn: OutgoingTurn
    var state = State.delivering
    /// The user interrupted before the CLI took it in.
    var isStopped = false

    init(id: String, turn: OutgoingTurn) {
        self.id = id
        self.turn = turn
    }

    /// What the chip shows: the queued messages, merged.
    var blocks: [UserContentBlock] { turn.display }

    /// Only what the user wrote can be edited.
    var isEditable: Bool { turn.userBlocks != nil }

    var isHostOnly: Bool { turn.userBlocks == nil }

    /// Holds nothing the user or the parent session sent.
    var isUnasked: Bool { !turn.parts.areAskedFor }

    /// Whether the message may run as a turn of its own.
    var mayStartTurn: Bool { !isHostOnly || turn.hosts.contains(where: \.mayStartTurn) }
}

/// A message `submitFromHost` queued: what the queue shows, and what is sent.
struct HostMessage: Equatable {
    let display: [UserContentBlock]
    let wire: [UserContentBlock]
    var origin: HostMessageOrigin?

    var isSessionNote: Bool {
        InjectedContent.splittingSessionNotes(wire.plainText) != nil
    }

    /// False for a quiet note, which only ever rides another message's turn.
    var mayStartTurn: Bool {
        if case .outsideNotes(_, let wakes) = origin { wakes } else { true }
    }

    var isFromParent: Bool {
        if case .fromParent = origin { true } else { false }
    }
}

private struct UnansweredLine {
    let id: String
    var userBlocks: [UserContentBlock]?
    let hosts: [HostMessage]
    /// Nil for a line an earlier process was sent, which that one may have read.
    var turn: OutgoingTurn?
    /// The stopped turn's host messages, when this is a continue.
    var continuing = HostMessageTally()

    var fromEarlierProcess: Self {
        var line = self
        line.turn = nil
        return line
    }
}

/// How many host messages a turn carries, and how many of them its parent
/// session sent.
struct HostMessageTally: Equatable {
    var all = 0
    var fromParent = 0

    init() {}

    init(_ messages: [HostMessage]) {
        all = messages.count
        fromParent = messages.count(where: \.isFromParent)
    }

    static func min(_ a: Self, _ b: Self) -> Self {
        var tally = Self()
        tally.all = Swift.min(a.all, b.all)
        tally.fromParent = Swift.min(a.fromParent, b.fromParent)
        return tally
    }

    static func + (lhs: Self, rhs: Self) -> Self {
        var tally = lhs
        tally += rhs
        return tally
    }

    static func += (lhs: inout Self, rhs: Self) {
        lhs.all += rhs.all
        lhs.fromParent += rhs.fromParent
    }

    /// Floors at zero.
    static func - (lhs: Self, rhs: Self) -> Self {
        var tally = Self()
        tally.all = max(0, lhs.all - rhs.all)
        tally.fromParent = max(0, lhs.fromParent - rhs.fromParent)
        return tally
    }

    static func -= (lhs: inout Self, rhs: Self) {
        lhs = lhs - rhs
    }
}

/// One entry in the queue. A turn the CLI never took comes back as one
/// entry holding every part it carried, so each keeps its own role.
struct QueuedMessage: Identifiable, Equatable {
    enum Part: Equatable {
        case user([UserContentBlock])
        /// Plume's words, sent as the user's.
        case plume([UserContentBlock])
        case host(HostMessage)

        var display: [UserContentBlock] {
            switch self {
            case .user(let blocks), .plume(let blocks): blocks
            case .host(let message): message.display
            }
        }

        var wire: [UserContentBlock] {
            switch self {
            case .user(let blocks), .plume(let blocks): blocks
            case .host(let message): message.wire
            }
        }

        var isAskedFor: Bool {
            switch self {
            case .user, .plume: true
            case .host(let message): message.isFromParent
            }
        }
    }

    let id: UUID
    let parts: [Part]
    /// A continue `TurnRecovery` sent, whose turn doesn't reset its cap.
    var isRecoveryContinue = false
    /// Sets one of the session's settings, which a relaunch passes itself.
    var isSettingsCommand = false
    /// The chat's first message, which `PendingFirstMessageStore` shows until
    /// the transcript has it.
    var opensChat = false

    init(
        id: UUID = UUID(), parts: [Part], isRecoveryContinue: Bool = false,
        isSettingsCommand: Bool = false, opensChat: Bool = false
    ) {
        self.id = id
        self.parts = parts
        self.isRecoveryContinue = isRecoveryContinue
        self.isSettingsCommand = isSettingsCommand
        self.opensChat = opensChat
    }

    var display: [UserContentBlock] { parts.map(\.display).mergedIntoOneTurn }
    /// Written by neither the user nor another session.
    var isPlumesOwn: Bool { isRecoveryContinue || isSettingsCommand }
}

extension [QueuedMessage] {
    /// The whole queue as one message.
    var merged: QueuedMessage {
        QueuedMessage(
            parts: flatMap(\.parts), isRecoveryContinue: !isEmpty && allSatisfy(\.isRecoveryContinue),
            opensChat: contains(where: \.opensChat)
        )
    }
}

extension [QueuedMessage.Part] {
    var hosts: [HostMessage] {
        compactMap { if case .host(let message) = $0 { message } else { nil } }
    }

    /// What goes as the user's words, merged, or nil when none of it does.
    var userBlocks: [UserContentBlock]? {
        let written = compactMap { part -> [UserContentBlock]? in
            switch part {
            case .user(let blocks), .plume(let blocks): blocks
            case .host: nil
            }
        }
        return written.isEmpty ? nil : written.mergedIntoOneTurn
    }

    /// Whether the user wrote any of it.
    var areUserWritten: Bool { contains { if case .user = $0 { true } else { false } } }

    /// Whether the user or the parent session sent any of them, rather than
    /// only another agent or Plume.
    var areAskedFor: Bool { contains(where: \.isAskedFor) }
}

/// One user turn as the queue shows it and as the CLI gets it.
struct OutgoingTurn: Equatable {
    let parts: [QueuedMessage.Part]
    /// Host text carried in front of what the user wrote.
    var preamble: [HostMessage] = []
    var isRecoveryContinue = false
    var isSettingsCommand = false
    var opensChat = false

    /// Only what the user wrote, as a message of its own.
    var userMessage: QueuedMessage? {
        userBlocks.map { QueuedMessage(parts: [.user($0)], opensChat: opensChat) }
    }

    var withoutUserParts: Self {
        OutgoingTurn(parts: hosts.map { .host($0) }, preamble: preamble)
    }

    var display: [UserContentBlock] { parts.map(\.display).mergedIntoOneTurn }
    /// The wire form, before any preamble.
    var body: [UserContentBlock] { parts.map(\.wire).mergedIntoOneTurn }
    var hosts: [HostMessage] { parts.hosts }
    var userBlocks: [UserContentBlock]? { parts.userBlocks }

    /// The turn as a provider that echoes no user message records it. A note
    /// from another session keeps its wire form, whose footer the chat draws
    /// the sender from.
    var transcriptBlocks: [UserContentBlock] {
        let notes = preamble.filter(\.isSessionNote).map(\.wire)
        let written = parts.map { part in
            if case .host(let message) = part, message.isSessionNote { return message.wire }
            return part.display
        }
        return (notes + written).mergedIntoOneTurn
    }

    var wire: [UserContentBlock] {
        guard !preamble.isEmpty else { return body }
        return (preamble.map(\.wire) + [body]).mergedIntoOneTurn
    }
}

/// How a turn ended, for whoever watches a session from outside its tab.
struct AgentTurnOutcome: Equatable {
    /// The turn's final reply, or its error.
    let text: String?
    let isError: Bool
    let wasInterrupted: Bool
    /// Whether a message from `submitFromHost` was part of the turn.
    let isHostDriven: Bool
    /// Whether the turn carried the parent session's brief or a message it
    /// sent, possibly merged with what the user wrote.
    var isParentDriven = false
    /// The process exited with the turn still running; `text` is why.
    var exitedMidTurn = false
    /// A queued message from the user or the parent session began the next
    /// turn before this outcome was reported.
    var askedTurnFollows = false
    /// The chat message that holds `text`, whenever `text` is a reply rather
    /// than an error, interrupted turns included, since the report quotes it.
    var replyID: String?
}
