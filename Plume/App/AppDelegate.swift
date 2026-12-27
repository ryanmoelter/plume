import AppKit
import Observation
import os

/// Confirms quitting while an agent is still working, since terminating kills
/// every PTY child outright — there is no graceful shutdown to wait for.
///
/// A system-initiated quit (logout, restart, shutdown) is distinguished from
/// a user-initiated one (⌘Q, Quit menu item) because `AppSettings` lets each
/// be confirmed independently — the system case defaults off, since AppKit
/// blocks the OS's own shutdown sequence on `applicationShouldTerminate`'s
/// return, and `NSAlert.runModal()` can wait indefinitely for a user who may
/// not be at the machine.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusEngine: StatusEngine = .shared
    var settings: AppSettings = .shared

    /// Latched by `NSWorkspace.willPowerOffNotification`, which fires ahead
    /// of the logout/restart/shutdown Apple Event in some cases. Kept as a
    /// belt-and-suspenders alongside the Apple Event's quit reason, which is
    /// the primary signal.
    private var isPoweringOff = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleWillPowerOff),
            name: NSWorkspace.willPowerOffNotification,
            object: nil
        )

        // One `git` call per remembered folder, so it stays off the main
        // thread; nothing on screen reads the list before it settles.
        Task.detached(priority: .utility) {
            RecentFolders.migrateWorktreesToProjectsOnce()
        }

        // App-lifetime, so it cannot leak or double-install the way a
        // per-tab monitor would across tab and task switches.
        TerminalShortcutMonitor.shared.install()
        TerminalInteractionMonitor.shared.install()

        startApplyingShortcutBindings()

        UpdateController.shared.start()

        ClaudeUsagePoller.shared.start()
        AntigravityUsagePoller.shared.start()

        CommandLineHelper.repointLegacyLinks()

        OrphanedAgentReaper.shared.start()

        BundledSkillsStatus.shared.start()

        #if DEBUG
        LinkClickHarness.runIfRequested()
        ControlServer.shared.startIfEnabled()
        #endif

        applyTheme()
        startApplyingTheme()
    }

    /// Applies the app appearance at launch and again whenever Settings reloads the theme.
    private func startApplyingTheme() {
        Task { @MainActor in
            for await _ in Observations({ GhosttyRuntime.shared.resolvedThemeDefinitions }) {
                applyTheme()
            }
        }
    }

    private func applyTheme() {
        AppAppearance.apply(AppAppearance.decision())
    }

    @objc private func handleWillPowerOff() {
        isPoweringOff = true
    }

    /// Keeps the menu's rebindable chords in step with the setting, for as
    /// long as the app runs. `ShortcutMenuApplier` documents why the menu
    /// SwiftUI built cannot be left to update itself.
    ///
    /// The first pass waits for the main menu, which SwiftUI installs after
    /// this delegate callback returns.
    private func startApplyingShortcutBindings() {
        Task { @MainActor in
            while NSApp.mainMenu == nil, !Task.isCancelled {
                await Task.yield()
            }
            for await bindings in settings.shortcutBindingsStream {
                guard let menu = NSApp.mainMenu else { continue }
                ShortcutMenuApplier.apply(bindings, to: menu)
            }
        }
    }

    /// Transparent titlebar plus an explicit background color makes the
    /// titlebar read as part of the tinted window instead of a separate gray
    /// strip. SwiftUI gives the main window `.fullSizeContentView`, so its
    /// content runs under the titlebar whether or not it is tinted.
    ///
    /// The tint resolves its own light/dark variant per draw, so only a
    /// theme reload needs to set it again.
    static func tintTitlebar(of window: NSWindow) {
        guard let tint = ThemeChrome.titlebarBackground() else {
            window.titlebarAppearsTransparent = false
            window.backgroundColor = nil
            return
        }
        window.titlebarAppearsTransparent = true
        window.backgroundColor = tint
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard MarkdownUnsavedChanges.confirmQuit() else { return .terminateCancel }
        let agentsWorking = Self.shouldConfirmQuit(
            statuses: statusEngine.effectiveTabStatuses,
            isSystemInitiated: isSystemInitiatedQuit,
            confirmUserQuit: settings.confirmQuitWhileWorking,
            confirmSystemQuit: settings.confirmSystemInitiatedQuit
        )
        let vms = VMManager.shared
        let runningVMs = vms.runningCount
        let confirmVMs = runningVMs > 0 && (!isSystemInitiatedQuit || settings.confirmSystemInitiatedQuit)
        if let text = Self.quitAlertText(agentsWorking: agentsWorking, runningVMs: confirmVMs ? runningVMs : 0) {
            let alert = NSAlert()
            alert.messageText = text.title
            alert.informativeText = text.message
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            alert.alertStyle = .warning
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
        }
        guard runningVMs > 0 else { return .terminateNow }
        return terminateStoppingVMs(vms)
    }

    /// One alert for everything a quit would interrupt, or nil when nothing needs confirming.
    static func quitAlertText(agentsWorking: Bool, runningVMs: Int) -> (title: String, message: String)? {
        let agents = "One or more tasks have an agent still working or waiting on you. "
            + "Quitting now ends those processes without saving any in-progress response."
        let vms = "Plume's VMs stop when it quits. Their clones stay, so the next boot is warm."
        let vmNoun = runningVMs == 1 ? "the Running VM" : "\(runningVMs) Running VMs"
        switch (agentsWorking, runningVMs > 0) {
        case (true, true):
            return ("Quit While Agents Are Working and Stop \(vmNoun)?", agents + "\n\n" + vms)
        case (true, false):
            return ("Quit While Agents Are Working?", agents)
        case (false, true):
            return ("Quit and Stop \(vmNoun)?", vms)
        case (false, false):
            return nil
        }
    }

    /// A VM's guest gets a real shutdown, which needs the app alive, so the quit waits for it and
    /// then for the forced stop that follows, up to `VMManager.terminationDeadline` in all.
    /// Blocking in `applicationWillTerminate` instead would starve the main-actor work the stops
    /// wait on.
    private func terminateStoppingVMs(_ vms: VMManager) -> NSApplication.TerminateReply {
        Task { @MainActor in
            await vms.stopAllForTermination()
            self.replyToTerminateOnce()
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(VMManager.terminationDeadline))
            self.replyToTerminateOnce()
        }
        return .terminateLater
    }

    private var repliedToTerminate = false

    private func replyToTerminateOnce() {
        guard !repliedToTerminate else { return }
        repliedToTerminate = true
        NSApp.reply(toApplicationShouldTerminate: true)
    }

    /// Headless agents are children of this process, and closing their stdin
    /// is what tells them to exit. Without this they outlive the app until
    /// they notice the pipe has gone.
    func applicationWillTerminate(_ notification: Notification) {
        // Logged because its *absence* is the interesting case: AppKit skips
        // this path when the process is signalled rather than quit, and an
        // agent that outlives the app goes on writing a transcript the next
        // run resumes from.
        Log.app.info("Terminating, closing \(AgentSessionManager.shared.activeSessionCount, privacy: .public) agent session(s)")
        TaskOpenStamps.shared.flush()
        // Before teardown, whose statuses describe the quit rather than the work.
        StatusPersistence.current?.flush()
        WebCookieJar.flushForQuit()
        LastOpenTask.shared.flush()
        SlashCommandMemory.existing?.flush()
        ReviewDraftStore.shared.flushNow()
        AgentSessionManager.shared.moveHeldMessagesToDrafts()
        DraftStore.shared.flush()
        HomeDestinationStore.shared.flush()
        CodexTerminalMonitor.shared.stopAll()
        TerminalHistoryStore.shared.captureForTermination(SurfaceManager.shared.recordingSessions)
        AgentSessionManager.shared.closeAll()
        DeviceLeaseCoordinator.shared.dropRemoteLeasesForTermination()
        // The test host shares the installed app's ledger.
        DeviceSessionManager.shared.terminateAll(sweepsLedger: NSClassFromString("XCTestCase") == nil)
        AgentProcess.awaitTerminations()
        DeviceSessionManager.awaitTerminations()

        KeepAwakeCoordinator.shared.releaseForTermination()
        CLIServer.shared.stop()
        #if DEBUG
        ControlServer.shared.stop()
        #endif
    }

    /// True when the current terminate request originated from the OS
    /// (logout, restart, shutdown) rather than ⌘Q or the Quit menu item.
    ///
    /// The system sends `applicationShouldTerminate` inside a `kAEQuitApplication`
    /// Apple Event carrying a `kAEQuitReason` parameter (`kAELogOut`,
    /// `kAEShowRestartDialog`, `kAEShowShutdownDialog`, `kAERestart`,
    /// `kAEShutDown`, `kAEReallyLogOut`); a plain ⌘Q has no such parameter.
    /// `willPowerOffNotification` is a corroborating latch for cases where it
    /// fires before the event is checked.
    private var isSystemInitiatedQuit: Bool {
        if isPoweringOff { return true }
        guard
            let event = NSAppleEventManager.shared().currentAppleEvent,
            event.eventClass == kCoreEventClass,
            event.eventID == kAEQuitApplication
        else {
            return false
        }
        return event.paramDescriptor(forKeyword: kAEQuitReason) != nil
    }

    /// Split out for testing: true when any tab is still working or needs
    /// the user's attention, and the setting for this quit's origin
    /// (user-initiated vs. system-initiated) has confirmation turned on.
    static func shouldConfirmQuit(
        statuses: some Sequence<TaskStatus>,
        isSystemInitiated: Bool,
        confirmUserQuit: Bool,
        confirmSystemQuit: Bool
    ) -> Bool {
        let confirmationEnabled = isSystemInitiated ? confirmSystemQuit : confirmUserQuit
        guard confirmationEnabled else { return false }
        return interruptedTabCount(statuses: statuses) > 0
    }

    /// Tabs a quit would interrupt: still working, directly or through
    /// subagents, or waiting on the user.
    static func interruptedTabCount(statuses: some Sequence<TaskStatus>) -> Int {
        statuses.filter { $0.isActive || $0.wantsAttention }.count
    }
}
