import SwiftData
import Foundation
import GhosttyTerminal
import os

/// Starts an agent in a tab, over whichever transport the tab selects.
///
/// An agent tab has no process until this runs — the plan's "launch on first
/// message" rule, so no idle `claude` processes sit around.
@MainActor
enum AgentLauncher {
    /// Tab beats task beats app default: a tab reopens in the mode the user
    /// last saw it in, and the app default only fills in for a tab that has
    /// never had one, so changing the default never retroactively moves an
    /// existing conversation.
    static func resolvedPermissionMode(
        tab: PermissionMode?,
        task: PermissionMode?,
        appDefault: PermissionMode?
    ) -> PermissionMode? {
        tab ?? task ?? appDefault
    }

    /// The mode a Claude Code tab would launch in.
    static func launchPermissionMode(of tab: TaskTab) -> PermissionMode {
        HeadlessCommand.launchPermissionMode(resolvedPermissionMode(
            tab: tab.permissionMode,
            task: tab.task?.permissionMode,
            appDefault: AppSettings.shared.resolvedDefaultPermissionMode
        ))
    }

    /// The profile a Codex tab launches with when it records none of its own.
    static func defaultCodexProfile(of tab: TaskTab) -> AgentPermissionPreset {
        tab.isChildSession ? .codexWorkspace : AppSettings.shared.defaultCodexPermissionProfile
    }

    /// Resolves the ACP mode ID to pass when starting an Antigravity session:
    /// an explicit tab mode wins; fresh top-level tabs inherit the app default;
    /// resumed sessions with no explicit override pass `nil` to preserve their
    /// server mode.
    static func resolvedAntigravityModeID(
        tabModeRaw: String?,
        resumeSessionID: String?,
        isChildSession: Bool = false,
        isUnusedSession: Bool = false,
        appDefault: AgentPermissionPreset
    ) -> String? {
        if let raw = tabModeRaw, !raw.isEmpty {
            return raw
        }
        let hasResumeID = resumeSessionID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        guard !hasResumeID || isUnusedSession else { return nil }
        return isChildSession ? AgentPermissionPreset.antigravityDefault.id : appDefault.id
    }

    static func launch(
        message: String?,
        task: WorkTask,
        tab: TaskTab,
        resumeSessionID: String? = nil,
        isOpening: Bool = false
    ) {
        launch(
            blocks: message.map { [.text($0)] } ?? [], task: task, tab: tab, resumeSessionID: resumeSessionID,
            isOpening: isOpening
        )
    }

    /// `fork` branches the resumed conversation into a new session instead of
    /// continuing it, and `sessionID` names a new conversation up front. Both
    /// are honoured on Claude Code's headless transport only — no other path
    /// has a way to pass them through.
    ///
    /// `isOpening` marks a resume that only shows the chat. A missing folder
    /// then leaves the tab's status alone, since nothing asked for has failed.
    static func launch(
        blocks: [UserContentBlock],
        task: WorkTask,
        tab: TaskTab,
        resumeSessionID: String? = nil,
        fork: HeadlessCommand.Fork? = nil,
        sessionID: String? = nil,
        isOpening: Bool = false,
        preflight: ClaudePreflight = .live
    ) {
        let normalized = blocks.normalized
        let text = normalized.plainText
        switch (tab.provider, tab.transport) {
        case (.claudeCode, .headless):
            launchClaudeHeadless(
                blocks: normalized, task: task, tab: tab, resumeSessionID: resumeSessionID, fork: fork,
                sessionID: sessionID, isOpening: isOpening, preflight: preflight
            )
        case (.claudeCode, .terminal):
            launchClaudeTerminal(
                message: text.isEmpty ? nil : text, task: task, tab: tab, resumeSessionID: resumeSessionID,
                preflight: preflight
            )
        case (.codex, .headless):
            launchCodexHeadless(blocks: normalized, task: task, tab: tab, resumeSessionID: resumeSessionID)
        case (.codex, .terminal):
            launchCodexTerminal(message: text.isEmpty ? nil : text, task: task, tab: tab, resumeSessionID: resumeSessionID)
        case (.antigravity, .headless), (.antigravity, .terminal):
            launchAntigravityHeadless(blocks: normalized, task: task, tab: tab, resumeSessionID: resumeSessionID)
        }
    }

    /// Ends the tab's current process and relaunches it on the other
    /// transport, resuming the same Claude Code session when one exists.
    ///
    /// The tab's `agentSessionID` is what makes this a continuation rather
    /// than a fresh conversation — both transports write it, and both accept
    /// it as `--resume`, so switching transport doesn't have to switch
    /// conversation.
    ///
    /// What the user wrote and no transcript will hold goes into the tab's
    /// draft, which shows once the tab is headless again.
    static func switchTransport(task: WorkTask, tab: TaskTab, preflight: ClaudePreflight = .live) {
        let newTransport = AgentTabMenu.targetTransport(switchingFrom: tab.transport)
        switch tab.transport {
        case .headless:
            saveUnsentMessages(of: tab)
            if let claude = AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession {
                persistLiveSettings(
                    of: claude, to: tab, settings: preflight.settings,
                    inheritedMode: preflight.settings.terminalDefaultPermissionMode
                )
            }
            AgentSessionManager.shared.closeSession(for: tab.id)
        case .terminal:
            SurfaceManager.shared.closeSession(for: tab.id)
            saveUnresolvedTerminalMode(of: tab, settings: preflight.settings)
        }
        tab.transport = newTransport
        if newTransport == .terminal {
            // A `.reply` only ever comes from the headless control plane,
            // which switching off means for good — left in place, it would
            // outrank and block every `ai-title` the TUI writes from here on.
            TitleStore.shared.demoteSource(forTab: tab.id, to: .transcript)
            if tab.titleSource == .reply {
                tab.titleSource = .transcript
            }
        }
        launch(blocks: [], task: task, tab: tab, resumeSessionID: tab.agentSessionID, preflight: preflight)
    }

    /// With no mode anywhere, the terminal CLI got no flag and started in
    /// Manual, where a headless launch would fall back to Accept Edits.
    private static func saveUnresolvedTerminalMode(of tab: TaskTab, settings: AppSettings) {
        guard tab.provider == .claudeCode,
              resolvedPermissionMode(
                  tab: tab.permissionMode,
                  task: tab.task?.permissionMode,
                  appDefault: settings.resolvedDefaultPermissionMode
              ) == nil
        else { return }
        tab.permissionMode = .manual
    }

    static func saveUnsentMessages(of tab: TaskTab) {
        let unsent = AgentSessionManager.shared.existingSession(for: tab.id)?.messagesLostByClosing ?? []
        if !unsent.isEmpty { returnToEmptyChat(unsent, of: tab) }
    }

    /// Ends the tab's process and starts a new one on the same transport,
    /// resuming the same conversation, so the CLI rereads its settings,
    /// skills and MCP servers. A running session that couldn't start again
    /// keeps running, and says why.
    static func refresh(task: WorkTask, tab: TaskTab, preflight: ClaudePreflight = .live) {
        switch (tab.provider, tab.transport) {
        case (.claudeCode, .headless):
            let running = AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession
            switch restartHeadless(
                task: task, tab: tab, isTrusted: preflight.isTrusted, isCLIAvailable: preflight.isCLIAvailable
            ) {
            case .restarting: break
            case .nothingToResume: relaunchHeadless(task: task, tab: tab, preflight: preflight)
            case .refused(let refusal): running?.refuseRestart(refusal)
            }
        case (.antigravity, .headless):
            let running = AgentSessionManager.shared.existingSession(for: tab.id) as? AntigravitySession
            switch restartHeadless(task: task, tab: tab) {
            case .restarting: break
            case .nothingToResume: relaunchHeadless(task: task, tab: tab)
            case .refused(let refusal): running?.refuseRestart(refusal)
            }
        case (.codex, .headless):
            relaunchHeadless(task: task, tab: tab)
        case (_, .terminal):
            SurfaceManager.shared.closeSession(for: tab.id)
            launch(blocks: [], task: task, tab: tab, resumeSessionID: tab.agentSessionID, preflight: preflight)
        }
    }

    /// Replaces the tab's headless session with a new process resuming the
    /// same conversation. Unsent messages, side chats and the title policy
    /// live only in the old session, so they move across.
    ///
    /// For a session that has exited, or none at all. A running one goes
    /// through `restartHeadless`, which waits for its process to exit.
    /// When no session can be made, `unsent` goes to the composer after the
    /// queue.
    @discardableResult
    static func relaunchHeadless(
        task: WorkTask,
        tab: TaskTab,
        requiresEmptyQueue: Bool = false,
        returning unsent: [UserContentBlock] = [],
        preflight: ClaudePreflight = .live
    ) -> (any AgentSession)? {
        let previous = AgentSessionManager.shared.existingSession(for: tab.id)
        if let antigravity = previous as? AntigravitySession,
           !antigravity.hasExited,
           antigravity.isReady,
           !antigravity.agentCapabilities.loadSession,
           !antigravity.agentCapabilities.supportsResume,
           !antigravity.isConversationUnused {
            antigravity.refuseRestart(.cannotReopenConversation)
            return antigravity
        }
        if previous?.startFailure?.remedy == .installCLI {
            ClaudeCLILocator.invalidate()
        }
        let queued = queue(of: previous)
        guard !requiresEmptyQueue || queued.isEmpty else { return nil }
        let antigravityState = (previous as? AntigravitySession)?.capturedInheritedState()
        let codexQueueState = (previous as? CodexSession)?.capturedQueueState()
        if let previous = previous as? HeadlessSession {
            persistLiveSettings(of: previous, to: tab)
            previous.carryTurnRecoveryToRelaunch()
        }
        if let previous = previous as? AntigravitySession { persistLiveSettings(of: previous, to: tab) }
        if let antigravity = previous as? AntigravitySession {
            let savedReturned = antigravity.onHostMessagesReturned
            antigravity.onHostMessagesReturned = nil
            AgentSessionManager.shared.closeSession(for: tab.id)
            antigravity.onHostMessagesReturned = savedReturned
        } else if previous != nil {
            AgentSessionManager.shared.closeSession(
                for: tab.id,
                keepsCutOffTurn: (previous as? HeadlessSession)?.neverLaunched == true
            )
        }
        let resumed = resume(
            task: task,
            tab: tab,
            inheriting: previous,
            antigravityState: antigravityState,
            codexQueueState: codexQueueState,
            queued: queued,
            returning: unsent
        ) {
            if let unstarted = (previous as? HeadlessSession)?.unstartedLaunch, !hasTranscript(tab) {
                launch(
                    blocks: [], task: task, tab: tab, resumeSessionID: unstarted.resumeSessionID,
                    fork: unstarted.fork, sessionID: unstarted.sessionID, preflight: preflight
                )
            } else {
                launch(
                    blocks: [], task: task, tab: tab, resumeSessionID: tab.agentSessionID,
                    preflight: preflight
                )
            }
        }
        // The new session already holds the unsent messages. Only now tell
        // the parent the previous turn stopped, so wake checks see the queue.
        (previous as? CodexSession)?.reportInterruptedParentTurn()
        return resumed
    }

    /// Relaunches a session that has exited, sending its queue and then
    /// `draft` as one message.
    static func sendNowAfterExit(
        _ session: any AgentSession,
        appending draft: [UserContentBlock],
        task: WorkTask,
        tab: TaskTab,
        preflight: ClaudePreflight = .live
    ) {
        if let claude = session as? HeadlessSession {
            // The resume carries the queue, so a host message in it keeps its own role.
            claude.sendNow(appending: draft)
            relaunchHeadless(task: task, tab: tab, preflight: preflight)
            return
        }
        let opensChat = session.holdsOpeningMessage
        let isUserWritten = draft.hasContent || queue(of: session).contains(where: \.parts.areUserWritten)
        var messages: [[UserContentBlock]] = []
        while !session.queuedMessages.isEmpty {
            if let queued = session.removeQueuedMessage(at: 0, .undelivered) { messages.append(queued) }
        }
        let merged = (messages + [draft]).mergedIntoOneTurn
        guard !merged.isEmpty else { return }
        let message = QueuedMessage(parts: [isUserWritten ? .user(merged) : .plume(merged)], opensChat: opensChat)
        let resumed = relaunchHeadless(task: task, tab: tab, returning: merged, preflight: preflight)
        if let codex = resumed as? CodexSession {
            codex.submit(message)
        } else if let antigravity = resumed as? AntigravitySession {
            antigravity.submit(message)
        } else {
            resumed?.submit(blocks: merged)
        }
    }

    private static func hasTranscript(_ tab: TaskTab) -> Bool {
        tab.sessionJSONLPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
    }

    /// Tries again to start a chat that never did. With nothing to send or
    /// resume, the tab returns to its empty state, ready for a message.
    static func retryFailedStart(task: WorkTask, tab: TaskTab, preflight: ClaudePreflight = .live) {
        // Installing the CLI is the fix a failed start may offer.
        ClaudeCLILocator.invalidate()
        let failed = AgentSessionManager.shared.existingSession(for: tab.id)
        let claude = failed as? HeadlessSession
        let resumes = tab.provider == .antigravity && tab.agentSessionID?.isEmpty == false
        guard tab.provider != .codex, queue(of: failed).isEmpty, claude?.unstartedLaunch == nil, !resumes else {
            relaunchHeadless(task: task, tab: tab, preflight: preflight)
            return
        }
        if let unanswered = claude?.unansweredMessages, !unanswered.isEmpty {
            TaskStore.returnToComposer(unanswered, of: tab)
        }
        AgentSessionManager.shared.closeSession(for: tab.id)
        UntrustedDirectoryStore.shared.clear(tabID: tab.id)
        StatusEngine.shared.setStatus(.notStarted, taskID: task.id, tabID: tab.id)
    }

    /// Relaunches a fork whose cut the CLI refused, keeping the whole
    /// conversation instead. The refused launch wrote nothing, so the fork
    /// keeps its session id. Its queue holds the opening turn again by now.
    @discardableResult
    static func relaunchForkWithoutCut(
        task: WorkTask,
        tab: TaskTab,
        resumeSessionID: String,
        newSessionID: String,
        preflight: ClaudePreflight = .live
    ) -> (any AgentSession)? {
        let previous = AgentSessionManager.shared.existingSession(for: tab.id)
        let queued = queue(of: previous)
        (previous as? HeadlessSession)?.carryTurnRecoveryToRelaunch()
        if previous != nil { AgentSessionManager.shared.closeSession(for: tab.id) }
        return resume(task: task, tab: tab, inheriting: previous, queued: queued) {
            launch(
                blocks: [], task: task, tab: tab, resumeSessionID: resumeSessionID,
                fork: HeadlessCommand.Fork(newSessionID: newSessionID, cutAfterMessageUUID: nil),
                preflight: preflight
            )
        }
    }

    /// Restarts a running headless session so it relaunches with the tab's
    /// current settings. The resumed process starts only once the old one
    /// has exited. Any result but `.restarting` leaves the session as it was.
    static func restartHeadless(
        task: WorkTask,
        tab: TaskTab,
        isTrusted: (String) -> Bool = { ClaudeTrustStore.isTrusted($0) },
        isCLIAvailable: () -> Bool = { ClaudeCLILocator.isAvailable() }
    ) -> HeadlessRestart {
        if let previous = AgentSessionManager.shared.existingSession(for: tab.id) as? AntigravitySession,
           !previous.hasExited {
            return restartAntigravityHeadless(previous: previous, task: task, tab: tab)
        }
        guard let previous = AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession,
              !previous.hasExited
        else { return .nothingToResume }
        persistLiveSettings(of: previous, to: tab)
        guard let workingDirectory = claudeLaunchDirectory(for: tab, resumeSessionID: tab.agentSessionID) else {
            return .refused(.noFolder)
        }
        guard TabDirectoryStore.existingFolder(workingDirectory) != nil else {
            return .refused(.missingFolder(path: workingDirectory))
        }
        guard isTrusted(workingDirectory) else { return .refused(.untrustedFolder(path: workingDirectory)) }
        guard isCLIAvailable() else {
            ClaudeCLILocator.invalidate()
            return .refused(.missingCLI)
        }
        guard let sessionID = tab.agentSessionID, !sessionID.isEmpty else { return .nothingToResume }
        let exiting = previous.stopForRestart()
        Task { [weak tab] in
            await exiting?.waitUntilExited()
            // Closing the tab or its session meanwhile cancels the resume.
            guard let tab,
                  AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession === previous
            else { return }
            _ = AgentSessionManager.shared.detachSession(for: tab.id)
            previous.onRemoteControlIntentChanged = nil
            previous.onModelReverted = nil
            resume(task: tab.task ?? task, tab: tab, inheriting: previous, queued: previous.queue)
            ChildSessionCoordinator.shared.childRestarted(tab)
        }
        return .restarting
    }

    private static func restartAntigravityHeadless(
        previous: AntigravitySession,
        task: WorkTask,
        tab: TaskTab
    ) -> HeadlessRestart {
        guard !previous.isRestarting else { return .restarting }
        persistLiveSettings(of: previous, to: tab)
        if let workingDirectory = previous.launchDirectory
            ?? TabDirectoryStore.shared.directory(for: tab)
            ?? TabDirectoryStore.shared.startingDirectory(for: tab, in: task),
           TabDirectoryStore.existingFolder(workingDirectory) == nil {
            return .refused(.missingFolder(path: workingDirectory))
        }
        guard let sessionID = tab.agentSessionID, !sessionID.isEmpty else { return .nothingToResume }
        if previous.isReady
            && !previous.agentCapabilities.loadSession
            && !previous.agentCapabilities.supportsResume
            && !previous.isConversationUnused {
            return .refused(.cannotReopenConversation)
        }
        let exiting = previous.stopForRestart()
        Task { [weak tab] in
            await exiting?.waitUntilExited()
            // Closing the tab or its session meanwhile cancels the resume.
            guard let tab,
                  AgentSessionManager.shared.existingSession(for: tab.id) as? AntigravitySession === previous
            else { return }
            _ = AgentSessionManager.shared.detachSession(for: tab.id)
            let task = tab.task ?? task
            _ = resume(task: task, tab: tab, inheriting: previous, queued: previous.queue)
            ChildSessionCoordinator.shared.childRestarted(tab)
        }
        return .restarting
    }

    static func queue(of session: (any AgentSession)?) -> [QueuedMessage] {
        if let headless = session as? HeadlessSession { return headless.queue }
        if let codex = session as? CodexSession { return codex.queue }
        if let antigravity = session as? AntigravitySession { return antigravity.queue }
        return (session?.queuedMessages ?? []).map { QueuedMessage(parts: [.user($0)]) }
    }

    /// A launch that fails still leaves a failed session holding the
    /// messages, so the reconnect it offers delivers them.
    @discardableResult
    private static func resume(
        task: WorkTask,
        tab: TaskTab,
        inheriting previous: (any AgentSession)?,
        antigravityState: AntigravitySession.InheritedState? = nil,
        codexQueueState: CodexSession.QueueState? = nil,
        queued: [QueuedMessage],
        returning unsent: [UserContentBlock] = [],
        launching: (() -> Void)? = nil
    ) -> (any AgentSession)? {
        if let launching {
            launching()
        } else {
            launch(message: nil, task: task, tab: tab, resumeSessionID: tab.agentSessionID)
        }
        let resumed = AgentSessionManager.shared.existingSession(for: tab.id)
        if let previous { resumed?.queueWithdrawals = previous.queueWithdrawals }
        if let previous = previous as? HeadlessSession, let resumed = resumed as? HeadlessSession {
            resumed.inherit(from: previous)
        }
        if let resumed = resumed as? HeadlessSession {
            hand(queued, to: resumed)
        } else if let resumed = resumed as? CodexSession {
            for message in queued { resumed.submit(message) }
            if let codexQueueState {
                resumed.inheritQueueState(codexQueueState)
            } else if let previous = previous as? CodexSession {
                resumed.inheritQueueState(from: previous)
            }
        } else if let resumed = resumed as? AntigravitySession {
            if resumed.hasExited {
                resumed.requeue(queued)
            } else {
                for message in queued { resumed.submit(message) }
            }
            if let antigravityState {
                resumed.inherit(antigravityState)
            } else if let previous = previous as? AntigravitySession {
                resumed.inheritQueueState(from: previous)
            }
        } else if let resumed {
            for message in queued { resumed.submit(blocks: message.display) }
        } else if !queued.isEmpty || unsent.hasContent {
            let parts = queued.flatMap(\.parts)
            returnToEmptyChat(queued.compactMap(\.parts.userBlocks) + (unsent.hasContent ? [unsent] : []), of: tab)
            (previous as? HeadlessSession)?.onHostMessagesReturned?(parts.hosts, .undelivered)
            (previous as? CodexSession)?.onHostMessagesReturned?(parts.hosts, .undelivered)
            (previous as? AntigravitySession)?.onHostMessagesReturned?(parts.hosts, .undelivered)
        }
        return resumed
    }

    static func hand(_ queued: [QueuedMessage], to session: HeadlessSession) {
        if session.hasExited {
            session.requeue(queued)
        } else {
            for message in queued { session.submit(message) }
        }
    }

    /// What the session changed on its own, such as leaving plan mode, is
    /// otherwise saved only by a mounted chat view, and the resume reads the tab.
    ///
    /// A model the tab only inherited stays unset, so the tab keeps following
    /// the default rather than pinning today's value.
    static func persistLiveSettings(
        of session: HeadlessSession, to tab: TaskTab, settings: AppSettings = .shared
    ) {
        persistLiveSettings(
            of: session, to: tab, settings: settings, inheritedMode: settings.resolvedDefaultPermissionMode
        )
    }

    /// `inheritedMode` is what the next launch passes for a tab with no mode.
    private static func persistLiveSettings(
        of session: HeadlessSession, to tab: TaskTab, settings: AppSettings, inheritedMode: PermissionMode?
    ) {
        if let sessionID = session.sessionID, !sessionID.isEmpty, tab.agentSessionID == nil {
            recordSessionID(sessionID, on: tab)
        }
        if let mode = session.permissionMode {
            recordLiveMode(mode, on: tab, appDefault: inheritedMode)
        }
        if tab.isModelUserChosen { persistChosenModel(of: session, to: tab) }
        persistEffort(of: session, to: tab)
        // Start Fresh clears the intent and stops the live session recording
        // one, so a bridge turned on since would otherwise not survive this.
        if tab.remoteControlIntent == nil, session.remoteControl.isOnOrConnecting {
            tab.remoteControlIntent = .on
            tab.remoteControlName = session.remoteControlName
        }
    }

    /// Keeps a terminal tab's mode current with what its TUI reports, so a
    /// relaunch doesn't undo a change made there. A headless tab hears its
    /// mode from the session instead.
    static func recordReportedPermissionMode(
        _ reported: String, on tab: TaskTab, settings: AppSettings = .shared
    ) {
        guard tab.provider == .claudeCode, tab.transport == .terminal,
              let mode = PermissionMode.recognizing(reported)
        else { return }
        recordLiveMode(mode, on: tab, appDefault: settings.terminalDefaultPermissionMode)
    }

    /// An inherited mode stays unset, so the tab keeps following the default
    /// rather than pinning today's value.
    private static func recordLiveMode(_ mode: PermissionMode, on tab: TaskTab, appDefault: PermissionMode?) {
        let current = resolvedPermissionMode(
            tab: tab.permissionMode, task: tab.task?.permissionMode, appDefault: appDefault
        )
        if mode != current { tab.permissionMode = mode }
    }

    /// The effort a session started at never replaces the user's pick.
    static func persistEffort(of session: HeadlessSession, to tab: TaskTab) {
        if let picked = session.pickedEffort {
            if tab.effort != picked { tab.effort = picked }
            if !tab.isEffortUserChosen { tab.isEffortUserChosen = true }
        } else if !tab.isEffortUserChosen, let effort = session.effort, tab.effort != effort {
            tab.effort = effort
        }
    }

    private static func persistLiveSettings(of session: AntigravitySession, to tab: TaskTab) {
        if let sessionID = session.sessionID, !sessionID.isEmpty, tab.agentSessionID == nil {
            recordSessionID(sessionID, on: tab)
        }
        if let preset = session.currentModePreset, tab.permissionModeRaw != preset.id {
            tab.permissionModeRaw = preset.id
        }
        if let model = session.model, tab.model != model {
            tab.model = model
        }
        if let effort = session.effort, tab.effort != effort {
            tab.effort = effort
        }
    }

    /// Saves what the user asked for, not what it resolved to, so an alias such
    /// as `haiku` or `opusplan` keeps its plan-mode behavior across a relaunch.
    /// Choosing Default asks for no model of its own, so the resolved model
    /// stands in.
    private static func persistChosenModel(of session: HeadlessSession, to tab: TaskTab) {
        guard let requested = session.requestedModelID else { return }
        if !session.followsDefaultModel {
            if tab.modelRaw != requested { tab.modelRaw = requested }
        } else if let model = session.model, tab.model != model {
            tab.model = model
        }
    }

    /// The composer saves a pick on the tab before the CLI answers, so a
    /// refusal has to take it back or the next launch asks for it again.
    static func keepRefusedModels(of session: HeadlessSession, outOf tab: TaskTab) {
        session.onModelReverted = { [weak tab] accepted in
            guard let tab else { return }
            tab.modelRaw = accepted.isUserChosen ? accepted.requestedID : accepted.model?.id
            tab.isModelUserChosen = accepted.isUserChosen
        }
    }

    /// Records a headless session's id with the transcript it writes, which
    /// the chat watches.
    static func recordSessionID(
        _ sessionID: String, on tab: TaskTab,
        transcriptPath: (String, String) -> String = { SessionJSONLReader.resolvedTranscriptPath(workingDirectory: $0, sessionID: $1) }
    ) {
        tab.agentSessionID = sessionID
        // Only Claude Code keeps a transcript on disk; Codex serves its
        // history over the protocol, so a Codex tab has no path to derive.
        guard tab.provider == .claudeCode, let workingDirectory = TabDirectoryStore.shared.directory(for: tab) else { return }
        tab.sessionJSONLPath = transcriptPath(workingDirectory, sessionID)
    }

    private static func launchClaudeHeadless(
        blocks: [UserContentBlock],
        task: WorkTask,
        tab: TaskTab,
        resumeSessionID: String?,
        fork: HeadlessCommand.Fork? = nil,
        sessionID: String? = nil,
        isOpening: Bool = false,
        preflight: ClaudePreflight
    ) {
        // `claude -p` skips the folder-trust prompt outright rather than
        // blocking on it, so a directory the user never accepted would run
        // unasked. Refuse instead, so the chat can ask the user. Never write
        // the trust flag here — that would grant the very trust the prompt
        // exists to ask for.
        guard let workingDirectory = claudeLaunchDirectory(for: tab, resumeSessionID: resumeSessionID) else {
            // The composer comes back with the control that picks a folder.
            if blocks.hasContent { returnToEmptyChat([blocks], of: tab) }
            return
        }
        let isResuming = resumeSessionID != nil && fork == nil && !blocks.hasContent
        let launch = ClaudeLaunch(resumeSessionID: resumeSessionID, fork: fork, sessionID: sessionID)
        let effort = claudeLaunchEffort(task: task, tab: tab, settings: preflight.settings)
        let refuse = { (fail: (HeadlessSession) -> Void) in
            refuseClaudeLaunch(
                launch, effort: effort, holding: blocks, task: task, tab: tab, isResuming: isResuming,
                preflight: preflight, fail: fail
            )
        }

        guard TabDirectoryStore.existingFolder(workingDirectory) != nil else {
            UntrustedDirectoryStore.shared.clear(tabID: tab.id)
            refuse {
                $0.failToLaunch(
                    failure: .missingDirectory(path: workingDirectory, isFork: fork != nil), reportsStatus: !isOpening
                )
            }
            return
        }

        guard preflight.isTrusted(workingDirectory) else {
            UntrustedDirectoryStore.shared.markUntrusted(tabID: tab.id, path: workingDirectory)
            // Also reported through the session, so a refusal that follows a
            // sent message lands in the conversation beside it. The full-pane
            // state only shows while the conversation is empty, which a
            // just-sent message it never spawned for is not.
            refuse { $0.failToLaunch(failure: .untrustedDirectory(path: workingDirectory)) }
            return
        }
        UntrustedDirectoryStore.shared.clear(tabID: tab.id)

        // Spawning without the CLI present would die on the login shell's own
        // "command not found", which reaches the user only as a dead session.
        // Reporting it before the process exists says the same thing with the
        // remedy attached.
        guard preflight.isCLIAvailable() else {
            refuse { $0.failToLaunch(reason: "claude: command not found") }
            return
        }

        // Instrumentation is best-effort: if the settings file cannot be
        // written, `claude` still launches, just without status reporting.
        let settingsPath = try? HookSettingsWriter.write().path
        if settingsPath == nil {
            Log.agent.error("Could not write hook settings; launching uninstrumented")
        }

        // A launch with no prompt runs no turn, so nothing would end it. A
        // prompt reports `.working` itself once submitted.
        StatusEngine.shared.register(tabID: tab.id, taskID: task.id, status: blocks.hasContent ? .working : .awaitingReply)

        let existing = AgentSessionManager.shared.session(
            for: tab.id,
            taskID: task.id,
            provider: .claudeCode,
            initialEffort: effort
        )
        guard let session = existing as? HeadlessSession else {
            Log.agent.error("Tab \(tab.id, privacy: .public) already holds another CLI's session")
            return
        }
        ChildSessionCoordinator.shared.attach(to: session, task: task, tab: tab)
        session.launch = launch
        returnUserMessages(of: session, to: tab)
        let started = session.start(
            workingDirectory: workingDirectory,
            permissionMode: resolvedPermissionMode(
                tab: tab.permissionMode,
                task: task.permissionMode,
                appDefault: preflight.settings.resolvedDefaultPermissionMode
            ),
            resumeSessionID: resumeSessionID,
            settingsPath: settingsPath,
            model: claudeLaunchModel(of: tab, settings: preflight.settings),
            isModelExplicitlyChosen: tab.isModelUserChosen,
            effort: effort,
            environment: HeadlessCommand.environment
                .merging(LoginShellCommand.plumeEnvironment(taskID: task.id, tabID: tab.cliTabID, isSubagent: tab.isPlumeSubagent)) { current, _ in current },
            fork: fork,
            sessionID: sessionID,
            addDirectories: AdditionalDirectories.list(
                tab.additionalDirectories + ChildSessionCoordinator.launchDirectories(for: tab),
                excluding: workingDirectory
            ),
            spawn: preflight.spawn
        )
        session.onAdoptDirectories = { [weak tab] paths in
            guard let tab else { return }
            AdditionalDirectoryStore.adopt(paths, into: tab)
        }
        session.onGrantDirectories = { [weak tab] paths in
            guard let tab else { return }
            AdditionalDirectoryStore.grant(paths, to: tab)
        }
        session.declinedDirectories = { [weak tab] in tab?.removedAdditionalDirectories ?? [] }
        keepRefusedModels(of: session, outOf: tab)
        session.onRemoteControlIntentChanged = { [weak tab] intent, name in
            tab?.recordRemoteControlIntent(intent, name: name)
        }
        if started, tab.isPlumeSubagent, let path = tab.sessionJSONLPath {
            TranscriptStore.shared.watch(tabID: tab.id, transcriptPath: path)
        }
        if started, !tab.isPlumeSubagent {
            switch remoteControlAtLaunch(
                intent: tab.remoteControlIntent,
                isNewSession: resumeSessionID == nil || fork != nil,
                setting: preflight.settings.newSessionRemoteControl
            ) {
            case .enableNow:
                // The CLI accepts this before it has answered `initialize`.
                session.setRemoteControl(enabled: true, name: tab.remoteControlName, userChosen: false)
            case .enableIfClaudeDefaultsOn:
                session.enableRemoteControlIfClaudeDefaultsOn()
            case .leaveOff:
                break
            }
        }
        attachTurnRecovery(to: session, tab: tab, isResuming: isResuming, preflight: preflight)
        if blocks.hasContent {
            session.submit(QueuedMessage(parts: [.user(blocks)], opensChat: true))
        }
    }

    /// Reports a launch refused before any process started, on a session that
    /// holds `blocks` so the relaunch after the fix sends them.
    private static func refuseClaudeLaunch(
        _ launch: ClaudeLaunch,
        effort: AgentEffort,
        holding blocks: [UserContentBlock],
        task: WorkTask,
        tab: TaskTab,
        isResuming: Bool,
        preflight: ClaudePreflight,
        fail: (HeadlessSession) -> Void
    ) {
        guard let session = AgentSessionManager.shared.session(
            for: tab.id, taskID: task.id, provider: .claudeCode,
            initialEffort: effort
        ) as? HeadlessSession else { return }
        // Its queue can hold a child session's note, which goes back to
        // the coordinator if the user removes it.
        ChildSessionCoordinator.shared.attach(to: session, task: task, tab: tab)
        session.launch = launch
        fail(session)
        attachTurnRecovery(to: session, tab: tab, isResuming: isResuming, preflight: preflight)
        if blocks.hasContent { session.requeue([QueuedMessage(parts: [.user(blocks)], opensChat: true)]) }
    }

    static func returnUserMessages(of session: HeadlessSession, to tab: TaskTab) {
        session.onUserMessagesReturned = { [weak tab] messages in
            guard let tab, !tab.isDeleted else { return }
            TaskStore.returnToComposer(messages.compactMap(\.parts.userBlocks), of: tab)
            let isEmptyChat = TranscriptStore.shared.transcript(forTab: tab.id)?.messages.isEmpty != false
            if isEmptyChat || messages.contains(where: \.opensChat) {
                PendingFirstMessageStore.shared.withdraw(fromTab: tab.id)
            }
        }
    }

    /// For a tab left with no session, whose empty state has the composer.
    private static func returnToEmptyChat(_ written: [[UserContentBlock]], of tab: TaskTab) {
        TaskStore.returnToComposer(written, of: tab)
        PendingFirstMessageStore.shared.forget(tabID: tab.id)
    }

    /// A session that failed to launch needs this too: it can inherit a
    /// banner whose Continue has to relaunch the tab.
    private static func attachTurnRecovery(
        to session: HeadlessSession, tab: TaskTab, isResuming: Bool, preflight: ClaudePreflight
    ) {
        if tab.isPlumeSubagent {
            session.turnRecovery.isEnabled = false
        } else {
            TurnCutOff.attach(to: session, tab: tab, isResuming: isResuming) { tab in
                guard let task = tab.task else { return }
                relaunchHeadless(task: task, tab: tab, preflight: preflight)
            }
        }
    }

    enum RemoteControlAtLaunch: Equatable {
        case enableNow
        /// Only Claude Code's `initialize` reply says what its own setting is.
        case enableIfClaudeDefaultsOn
        case leaveOff
    }

    /// A tab's own intent always wins. The setting decides only for a tab
    /// with none, and only for a new conversation, a fork or a child session
    /// included, so it never republishes a resumed one.
    static func remoteControlAtLaunch(
        intent: RemoteControlIntent?,
        isNewSession: Bool,
        setting: NewSessionRemoteControl
    ) -> RemoteControlAtLaunch {
        switch intent {
        case .on: return .enableNow
        case .off: return .leaveOff
        case nil: break
        }
        guard isNewSession else { return .leaveOff }
        return switch setting {
        case .on: .enableNow
        case .off: .leaveOff
        case .followClaudeCode: .enableIfClaudeDefaultsOn
        }
    }

    /// Codex reports over its own protocol, so this launch carries none of
    /// Claude Code's hook instrumentation or folder-trust check.
    private static func launchCodexTerminal(
        message: String?,
        task: WorkTask,
        tab: TaskTab,
        resumeSessionID: String?
    ) {
        guard SurfaceManager.shared.existingSession(for: tab.id) == nil,
              !CodexTerminalMonitor.shared.isLaunching(tabID: tab.id) else { return }
        guard !AgentSessionManager.shared.isCodexThreadOwnedElsewhere(resumeSessionID, by: tab.id) else {
            Log.agent.error("Refusing to resume a Codex thread already open in another Plume tab")
            StatusEngine.shared.setStatus(.error, taskID: task.id, tabID: tab.id)
            return
        }
        let startup = CodexTerminalMonitor.shared.start(
            tabID: tab.id, taskID: task.id, directory: TabDirectoryStore.shared.directory(for: tab),
            resumeThreadID: resumeSessionID
        ) { [tabID = tab.id] id in
            AgentEventMonitor.shared.onSessionIDDiscovered?(tabID, id)
        }
        Task { [task, tab] in
            do {
                let socket = try await startup.task.value
                guard !tab.isDeleted,
                      CodexTerminalMonitor.shared.isCurrentLaunch(tabID: tab.id, generation: startup.generation),
                      SurfaceManager.shared.existingSession(for: tab.id) == nil else { return }
                let currentTask = tab.task ?? task
                let provider = CodexProvider(remoteSocket: socket)
                let launch = provider.launchCommand(
                    firstMessage: message, resumeSessionID: resumeSessionID,
                    taskID: nil, tabID: nil, permissionMode: nil
                )
                StatusEngine.shared.register(tabID: tab.id, taskID: currentTask.id, status: .notStarted)
                SurfaceManager.shared.session(
                    for: tab.id,
                    options: TerminalSurfaceOptions(
                        workingDirectory: TabDirectoryStore.shared.directory(for: tab),
                        envVars: launch.environment
                            .merging(LoginShellCommand.plumeEnvironment(taskID: currentTask.id, tabID: tab.id)) { current, _ in current },
                        command: launch.command
                    )
                )
            } catch {
                guard !tab.isDeleted,
                      CodexTerminalMonitor.shared.isCurrentLaunch(tabID: tab.id, generation: startup.generation) else { return }
                Log.agent.error("Codex terminal configuration could not be prepared safely")
                StatusEngine.shared.setStatus(.error, taskID: tab.task?.id ?? task.id, tabID: tab.id)
            }
        }
    }

    private static func launchCodexHeadless(
        blocks: [UserContentBlock],
        task: WorkTask,
        tab: TaskTab,
        resumeSessionID: String?
    ) {
        StatusEngine.shared.register(tabID: tab.id, taskID: task.id, status: .working)

        let existing = AgentSessionManager.shared.session(
            for: tab.id,
            taskID: task.id,
            provider: .codex,
            initialEffort: tab.isEffortUserChosen ? tab.effort : nil
        )
        guard let session = existing as? CodexSession else {
            Log.agent.error("Tab \(tab.id, privacy: .public) already holds another CLI's session")
            return
        }
        ChildSessionCoordinator.shared.attach(to: session, tab: tab)
        guard AgentSessionManager.shared.claimCodexThread(resumeSessionID, for: tab.id) else {
            session.failToLaunch(reason: "This Codex conversation is already open in another \(AppIdentity.displayName) tab. Continue there, or close that tab before resuming here.")
            if blocks.hasContent { session.submitOpening(blocks) }
            return
        }
        let workingDirectory = TabDirectoryStore.shared.directory(for: tab)
        var notesDirectories = tab.parentTabID.map { [AppPaths.sideSessionNotesDirectory(parentTabID: $0).path] } ?? []
        if !tab.isPlumeSubagent {
            notesDirectories.append(AppPaths.sideSessionNotesDirectory(parentTabID: tab.id).path)
        }
        let directories = tab.additionalDirectories.filter { !notesDirectories.contains($0) }
        if directories != tab.additionalDirectories { tab.additionalDirectories = directories }
        session.onAdoptDirectories = { [weak tab] paths in
            guard let tab else { return }
            AdditionalDirectoryStore.adopt(paths, into: tab)
        }
        session.declinedDirectories = { [weak tab] in tab?.removedAdditionalDirectories ?? [] }
        if tab.isChildSession {
            session.onThreadAdopted = { [weak tab] id in
                guard let tab, tab.isSessionOpen else { return }
                recordSessionID(id, on: tab)
            }
        }
        session.start(
            workingDirectory: workingDirectory,
            resumeThreadID: resumeSessionID,
            model: resumeSessionID == nil || tab.isModelUserChosen ? tab.model : nil,
            collaborationMode: tab.codexCollaborationMode,
            permissionProfile: tab.permissionModeRaw,
            defaultPermissionProfile: defaultCodexProfile(of: tab).id,
            isChildSession: tab.isChildSession,
            childNotesDirectories: notesDirectories,
            // One app-server runs every headless Codex tab, so the tab's own
            // IDs ride on its thread rather than on the process.
            environment: LoginShellCommand.sharedPlumeEnvironment(),
            threadEnvironment: LoginShellCommand.plumeEnvironment(taskID: task.id, tabID: tab.cliTabID, isSubagent: tab.isPlumeSubagent),
            additionalDirectories: tab.additionalDirectories,
            replaceAdditionalDirectories: !tab.removedAdditionalDirectories.isEmpty
        )
        if blocks.hasContent {
            session.submitOpening(blocks)
        }
    }

    private static func launchAntigravityHeadless(
        blocks: [UserContentBlock],
        task: WorkTask,
        tab: TaskTab,
        resumeSessionID: String?
    ) {
        let newConversation = AntigravitySession.ConversationSettings(
            model: tab.model,
            modeID: Self.resolvedAntigravityModeID(
                tabModeRaw: tab.permissionModeRaw,
                resumeSessionID: nil,
                isChildSession: tab.isChildSession,
                appDefault: AppSettings.shared.defaultAntigravityModePreset
            ),
            effort: tab.isEffortUserChosen
                ? tab.effort : AppSettings.shared.resolvedDefaultEffort(for: .antigravity)
        )
        let resolvedEffort = resumeSessionID == nil || tab.isEffortUserChosen ? newConversation.effort : nil

        let workingDirectory = TabDirectoryStore.shared.directory(for: tab)
            ?? TabDirectoryStore.shared.startingDirectory(for: tab, in: task)
            ?? FileManager.default.homeDirectoryForCurrentUser.path

        StatusEngine.shared.register(tabID: tab.id, taskID: task.id, status: .working)

        let existing = AgentSessionManager.shared.session(
            for: tab.id,
            taskID: task.id,
            provider: .antigravity,
            initialEffort: resolvedEffort
        )
        guard let session = existing as? AntigravitySession else {
            Log.agent.error("Tab \(tab.id, privacy: .public) already holds another CLI's session")
            return
        }

        ChildSessionCoordinator.shared.attach(to: session, tab: tab)

        let isUnusedSession = resumeSessionID != nil
            && tab.unusedAgentSessionID != nil
            && tab.unusedAgentSessionID == resumeSessionID
        let resolvedModeID = Self.resolvedAntigravityModeID(
            tabModeRaw: tab.permissionModeRaw,
            resumeSessionID: resumeSessionID,
            isChildSession: tab.isChildSession,
            isUnusedSession: isUnusedSession,
            appDefault: AppSettings.shared.defaultAntigravityModePreset
        )

        session.start(
            workingDirectory: workingDirectory,
            resumeSessionID: resumeSessionID,
            initialBlocks: blocks,
            model: resumeSessionID == nil || tab.isModelUserChosen ? tab.model : nil,
            modeID: resolvedModeID,
            effort: resolvedEffort,
            additionalDirectories: AdditionalDirectories.list(
                tab.additionalDirectories,
                excluding: workingDirectory
            ),
            cliTabID: tab.cliTabID,
            keepsConversation: resumeSessionID != nil && resumeSessionID != tab.unusedAgentSessionID,
            replacementSettings: resumeSessionID == nil ? nil : newConversation,
            onSessionID: { [weak tab, weak session] id in
                guard let tab, tab.isSessionOpen else { return }
                recordSessionID(id, on: tab)
                tab.unusedAgentSessionID = session?.isConversationUnused == true ? id : nil
            },
            onConversationUsed: { [weak tab] in
                guard let tab, tab.isSessionOpen else { return }
                tab.unusedAgentSessionID = nil
                // A crash before the next autosave would leave a used
                // conversation open to replacement.
                tab.modelContext?.saveOrLog("a conversation's first use")
            },
            onMessagesNotSaved: { [weak tab] written in
                guard let tab, tab.isSessionOpen else { return }
                TaskStore.returnToComposer(written, of: tab)
            }
        )
    }

    private static func claudeLaunchModel(of tab: TaskTab, settings: AppSettings) -> AgentModel? {
        tab.model ?? settings.defaultClaudeModel.pinnedModel
    }

    private static func claudeLaunchEffort(task: WorkTask, tab: TaskTab, settings: AppSettings) -> AgentEffort {
        ComposerSettings(
            session: nil, tab: tab, defaults: .resolved(task: task, settings: settings)
        ).claudeLaunchEffort
    }

    private static func launchClaudeTerminal(
        message: String?,
        task: WorkTask,
        tab: TaskTab,
        resumeSessionID: String?,
        preflight: ClaudePreflight
    ) {
        // Instrumentation is best-effort: if the settings file cannot be
        // written, `claude` still launches, just without status reporting.
        let settingsPath = preflight.hookSettingsPath()
        if settingsPath == nil {
            Log.agent.error("Could not write hook settings; launching uninstrumented")
        }

        let workingDirectory = claudeLaunchDirectory(for: tab, resumeSessionID: resumeSessionID)
        let provider = ClaudeCodeProvider(
            settingsPath: settingsPath,
            additionalDirectories: AdditionalDirectories.list(tab.additionalDirectories, excluding: workingDirectory),
            model: claudeLaunchModel(of: tab, settings: preflight.settings),
            isModelExplicitlyChosen: tab.isModelUserChosen,
            effort: claudeLaunchEffort(task: task, tab: tab, settings: preflight.settings)
        )
        let launch = provider.launchCommand(
            firstMessage: message,
            resumeSessionID: resumeSessionID,
            taskID: settingsPath == nil ? nil : task.id,
            tabID: settingsPath == nil ? nil : tab.id,
            permissionMode: resolvedPermissionMode(
                tab: tab.permissionMode,
                task: task.permissionMode,
                appDefault: preflight.settings.terminalDefaultPermissionMode
            )?.token
        )

        if settingsPath != nil {
            AgentEventMonitor.shared.watch(taskID: task.id, tabID: tab.id)
        }
        StatusEngine.shared.register(tabID: tab.id, taskID: task.id, status: .working)

        preflight.openTerminal(
            tab.id,
            TerminalSurfaceOptions(
                workingDirectory: workingDirectory,
                envVars: launch.environment
                    .merging(LoginShellCommand.plumeEnvironment(taskID: task.id, tabID: tab.id)) { current, _ in current },
                command: launch.command
            )
        )
    }

    static func claudeLaunchDirectory(for tab: TaskTab, resumeSessionID: String?) -> String? {
        ClaudeLaunchFolder(tab: tab, resumeSessionID: resumeSessionID).resolve()
    }

    /// Whether launching `tab` would only report its missing folder.
    static func hasNoFolderToResumeFrom(
        _ tab: TaskTab,
        resolve: @escaping @Sendable (ClaudeLaunchFolder) -> String? = { $0.resolve() }
    ) async -> Bool {
        guard tab.provider == .claudeCode else { return false }
        let folder = ClaudeLaunchFolder(tab: tab, resumeSessionID: tab.agentSessionID)
        return await Task.detached {
            guard let directory = resolve(folder) else { return false }
            return TabDirectoryStore.existingFolder(directory) == nil
        }.value
    }
}

/// The conversation a Claude Code process is started to open or continue.
struct ClaudeLaunch {
    var resumeSessionID: String?
    var fork: HeadlessCommand.Fork?
    var sessionID: String?

    /// Whether the tab records an id that this launch is meant to create.
    var createsNamedSession: Bool { fork != nil || sessionID != nil }
}

/// What starting Claude Code depends on beyond the tab itself.
struct ClaudePreflight {
    var isTrusted: (String) -> Bool
    var isCLIAvailable: () -> Bool
    var settings: AppSettings = .shared
    var spawn: HeadlessSession.Spawn = HeadlessSession.spawnAgent
    var hookSettingsPath: () -> String? = { try? HookSettingsWriter.write().path }
    var openTerminal: (UUID, TerminalSurfaceOptions) -> Void = { tabID, options in
        _ = SurfaceManager.shared.session(for: tabID, options: options)
    }

    static let live = ClaudePreflight(
        isTrusted: { ClaudeTrustStore.isTrusted($0) },
        isCLIAvailable: { ClaudeCLILocator.isAvailable() }
    )
}
