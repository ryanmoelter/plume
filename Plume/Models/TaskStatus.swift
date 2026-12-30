import Foundation

/// Status of an agent tab, and (aggregated) of a task.
///
/// The vocabulary is working or not working, and every not-working state that
/// wants the user names what it wants. There is no general "needs attention":
/// a summons that cannot say why is worse than none, so the only unnamed one
/// is `needsTerminalInput`, which exists because the terminal transport's hook
/// genuinely cannot say more.
nonisolated enum TaskStatus: String, CaseIterable, Sendable {
    /// No agent has run, or none is running after a relaunch. Distinct from
    /// `awaitingReply`, which claims a turn actually ended.
    case notStarted
    case working
    /// The agent's own turn is over but subagents or child sessions it
    /// started are still working. Not `working`, which would tell the user they cannot reply
    /// yet, and not `awaitingReply`, which would call the task settled.
    case waitingOnSubagents
    /// The agent's turn is over but work it started, such as a backgrounded
    /// command or a `Workflow`, is still running, so the agent isn't done.
    /// Derived for display by `StatusEngine.status(forTab:)` from
    /// `BackgroundTaskTracker`; no event ever sets it. Ranks just below
    /// `waitingOnSubagents`, and never shows the unread dot.
    case waitingOnBackgroundTasks
    /// The agent's turn is over and its only running work is `Monitor`s,
    /// which start new turns when something happens rather than finishing
    /// work the agent waits on. Derived like `waitingOnBackgroundTasks`,
    /// which outranks it. A session also reports it while a stopped turn is
    /// due to continue on its own (`TurnRecovery`).
    case monitoring
    /// The one resting state: the agent's turn is over and it is the user's
    /// move. Covers a finished turn and a cleanly exited process alike, which
    /// read the same to someone scanning the sidebar.
    case awaitingReply
    /// Finished for good, with no one expected to reply. Only a subagent
    /// reaches this: it is spawned to do one thing and then it is over. An
    /// agent tab never does — a turn ending hands the conversation back to the
    /// user, and calling that "done" would claim a decision only the user can
    /// make by archiving the task.
    case done
    /// A resting or interrupted tab whose composer holds an unsent message.
    /// Derived for display by `StatusEngine.status(forTab:)` from
    /// `DraftStore`; no event ever sets it.
    case drafted
    case planApproval
    case questionAsked
    case permissionNeeded
    /// The terminal transport wants the user but cannot say why: its hook
    /// reports only that Claude Code asked for someone.
    case needsTerminalInput
    /// Stopped mid-turn because the user said so. Distinct from
    /// `awaitingReply`, which claims the work reached an end, and from
    /// `error`, which blames the agent.
    case interrupted
    /// Was waiting on the user when the app quit, so the answer was never
    /// given. Distinct from `interrupted`, which the user chose: this one
    /// still wants them.
    case interruptedByRestart
    case error

    /// For a reader rather than for code: accessibility text and control values.
    var label: String {
        switch self {
        case .notStarted: "Not started"
        case .working: "Working"
        case .waitingOnSubagents: "Waiting on subagents"
        case .waitingOnBackgroundTasks: "Waiting on background tasks"
        case .monitoring: "Monitoring"
        case .awaitingReply: "Awaiting reply"
        case .done: "Done"
        case .drafted: "Unsent draft"
        case .planApproval: "Plan ready for review"
        case .questionAsked: "Asked a question"
        case .permissionNeeded: "Wants permission"
        case .needsTerminalInput: "Waiting for terminal input"
        case .interrupted: "Interrupted"
        case .interruptedByRestart: "Interrupted by restart"
        case .error: "Stopped with an error"
        }
    }

    /// Higher wins when aggregating tab statuses into a task status.
    ///
    /// - An error tops the ladder: the agent is stuck until the user acts.
    /// - Every named summons outranks `working`, because a tab stalled on a
    ///   question is more worth surfacing than one still busy; the more
    ///   consequential the answer, the higher.
    /// - The blue states follow, then a draft, which resolves an interruption
    ///   and so outranks it.
    /// - `needsTerminalInput` sits with the resting states, because the
    ///   terminal hook that reports it also fires when a turn simply ends.
    var priority: Int {
        switch self {
        case .notStarted: 0
        case .done: 1
        case .awaitingReply: 2
        case .needsTerminalInput: 3
        case .monitoring: 4
        case .interrupted: 5
        case .interruptedByRestart: 6
        case .drafted: 7
        case .waitingOnBackgroundTasks: 8
        case .waitingOnSubagents: 9
        case .working: 10
        case .permissionNeeded: 11
        case .questionAsked: 12
        case .planApproval: 13
        case .error: 14
        }
    }

    /// Whether a child session in this status still has its parent waiting
    /// on it: it is working or wants something before it can finish. An
    /// error ends the child's work, so it does not.
    var keepsParentWaiting: Bool {
        switch self {
        case .working, .waitingOnSubagents, .waitingOnBackgroundTasks, .permissionNeeded, .questionAsked, .planApproval:
            true
        case .notStarted, .done, .awaitingReply, .needsTerminalInput, .monitoring, .interrupted, .interruptedByRestart,
             .drafted, .error:
            false
        }
    }

    /// Whether a badge counts up the current stretch of work.
    var showsElapsed: Bool {
        isActive || hidesUnread
    }

    /// Delegated work still running, drawn blue in place of the unread dot.
    /// The dot shows once the work ends and the tab drops to `awaitingReply`.
    var hidesUnread: Bool {
        self == .waitingOnSubagents || self == .waitingOnBackgroundTasks
    }

    /// Whether the agent has stopped and wants a specific answer.
    var wantsAttention: Bool {
        switch self {
        case .planApproval, .questionAsked, .permissionNeeded, .needsTerminalInput:
            true
        case .notStarted, .working, .waitingOnSubagents, .waitingOnBackgroundTasks, .monitoring, .awaitingReply, .done,
             .drafted, .interrupted, .interruptedByRestart, .error:
            false
        }
    }

    /// Whether nothing more happens until the user acts: a summons, an error,
    /// or a turn that quitting cut off.
    var awaitsUser: Bool {
        wantsAttention || self == .error || self == .interruptedByRestart
    }

    /// How a snapshot of this status reads once the app has restarted.
    ///
    /// Quitting kills every agent, so a status that claimed something was
    /// happening is describing a process that no longer exists. What survives
    /// is whether the work reached an end:
    ///
    /// - `interrupted`, `interruptedByRestart`, `error` and `done` already
    ///   describe an outcome rather than a process, so they stay as they are.
    /// - A tab that was waiting on an answer never got one, and quitting is
    ///   what stopped it. That reads as `interruptedByRestart` — the question
    ///   or plan is still there in the transcript, unanswered.
    /// - A stored `monitoring` is a stopped turn that was due to continue,
    ///   which quitting drops, so it reads as `interruptedByRestart` too.
    /// - `working`, `waitingOnSubagents`, `waitingOnBackgroundTasks` and
    ///   `awaitingReply` claimed a live process and say nothing that outlives
    ///   it, so they read as `notStarted`.
    /// - `drafted` reads as `notStarted` too: the draft is persisted on its
    ///   own, and `StatusEngine` derives `drafted` from it again.
    var afterRelaunch: TaskStatus {
        switch self {
        case .interrupted, .interruptedByRestart, .error, .done: self
        case .planApproval, .questionAsked, .permissionNeeded, .needsTerminalInput, .monitoring: .interruptedByRestart
        case .notStarted, .working, .waitingOnSubagents, .waitingOnBackgroundTasks, .awaitingReply, .drafted:
            .notStarted
        }
    }

    /// Whether an agent is doing something right now, directly or through
    /// its subagents.
    var isActive: Bool {
        self == .working || self == .waitingOnSubagents
    }

    static func aggregate(_ statuses: some Sequence<TaskStatus>) -> TaskStatus {
        statuses.max { $0.priority < $1.priority } ?? .notStarted
    }

    /// Reads a snapshot written before the vocabulary was split, so an
    /// existing store keeps its meaning.
    ///
    /// A persisted `needsInput` becomes `needsTerminalInput` whatever the
    /// transport: the reason lived only in the running session, so a snapshot
    /// can say that the agent wanted the user but never why.
    init(migratingRawValue raw: String) {
        if let known = TaskStatus(rawValue: raw) {
            self = known
            return
        }
        switch raw {
        case "unset": self = .notStarted
        case "idle": self = .awaitingReply
        case "needsInput": self = .needsTerminalInput
        default: self = .notStarted
        }
    }
}

nonisolated enum TabKind: String, CaseIterable, Sendable {
    case agent
    case terminal
    case device
    /// Views a slot of `VMManager`'s pool; the slot is `TaskTab.vmSlot`.
    case vm
    /// A diff review of the task folder or of one pull request, per `TaskTab.reviewTarget`. Only the Review lab creates one.
    case review
    /// The open pull requests waiting on the user, as the review queue lists them.
    case reviewQueue
    /// Shows one file, `TaskTab.markdownPath`, as `FileTabContent` says. The
    /// raw value is what stores have always held for it.
    case file = "markdown"
    case issueQueue
    case issue
    /// A web page, mainly a claude.ai artifact; `TaskTab.webURL` is the page last shown.
    case web
}

/// What a `.device` tab mirrors. Persisted on `TaskTab.devicePlatformRaw`.
nonisolated enum DevicePlatform: String, Sendable {
    case androidEmulator
    case androidPhysical
    /// A device reserved through Google's Device Streaming; the identifier is the reservation id.
    case androidRemote
    /// The identifier is the simulator's UDID.
    case iosSimulator
}

/// Which coding-agent CLI an agent tab runs. Orthogonal to `AgentTransport`,
/// which picks how Plume talks to it.
nonisolated enum AgentProviderKind: String, CaseIterable, Sendable, Identifiable {
    case claudeCode = "claude-code"
    case codex
    case antigravity

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }

    var menuDisplayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex (Beta)"
        case .antigravity: "Antigravity (Beta)"
        }
    }

    var sectionHeaderTitle: String {
        switch self {
        case .claudeCode: "Claude"
        case .codex: "Codex (Beta)"
        case .antigravity: "Antigravity (Beta)"
        }
    }

    var assetName: String {
        switch self {
        case .claudeCode: "ClaudeLogo"
        case .codex: "ChatGPTLogo"
        case .antigravity: "AntigravityLogo"
        }
    }

    var cliCommand: String {
        switch self {
        case .claudeCode: "claude"
        case .codex: "codex"
        case .antigravity: "agy"
        }
    }

    var models: [AgentModel] {
        switch self {
        case .claudeCode: AgentModel.selectable
        case .codex: AgentModel.codexSelectable
        case .antigravity: AgentModel.antigravitySelectable
        }
    }

    var efforts: [AgentEffort] {
        switch self {
        case .claudeCode: AgentEffort.allCases.filter { $0 != .ultra }
        case .codex: AgentEffort.allCases
        case .antigravity: [.low, .medium, .high, .xhigh]
        }
    }

    var permissionPresets: [AgentPermissionPreset] {
        switch self {
        case .claudeCode: PermissionMode.allCases.map { .init(id: $0.rawValue, label: $0.label) }
        case .codex: AgentPermissionPreset.codexPresets
        case .antigravity: AgentPermissionPreset.antigravityPresets
        }
    }

    /// Transports this CLI can run on.
    var supportedTransports: [AgentTransport] {
        switch self {
        case .claudeCode: AgentTransport.allCases
        case .codex: AgentTransport.allCases
        case .antigravity: [.headless]
        }
    }

    var supportsFork: Bool { self == .claudeCode }
    var supportsDynamicEfforts: Bool { self == .codex || self == .antigravity }
    var supportsAdditionalDirectories: Bool { self == .claudeCode || self == .codex || self == .antigravity }
    var supportsRemoteControl: Bool { self == .claudeCode || self == .codex || self == .antigravity }
    var supportsSendNow: Bool { self != .antigravity }
    var supportsChildSessions: Bool { self == .claudeCode || self == .codex || self == .antigravity }

    func resolvedTransport(preferring preferred: AgentTransport) -> AgentTransport {
        supportedTransports.contains(preferred) ? preferred : supportedTransports[0]
    }
}

/// How an agent tab talks to its CLI. `headless` drives it over a JSON
/// protocol on pipes and always renders as chat; `terminal` keeps the PTY/TUI
/// as the escape hatch and always renders as a terminal.
nonisolated enum AgentTransport: String, CaseIterable, Sendable {
    case headless
    case terminal
}

nonisolated enum WorkspaceKind: String, CaseIterable, Sendable {
    case unset
    case directory
    case worktree
}
