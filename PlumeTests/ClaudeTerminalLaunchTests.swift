import Foundation
import GhosttyTerminal
import Observation
import Testing
@testable import Plume

/// A Claude Code tab on the terminal transport starts with the tab's own
/// permission mode, model and effort, as a headless one does.
@Suite(.hangGuard)
@MainActor
struct ClaudeTerminalLaunchTests {
    /// Collects what each launch would run, so no terminal or CLI starts.
    private final class Launches {
        var commands: [String] = []
        var headlessArguments: [[String]] = []
    }

    @MainActor
    private struct Fixture {
        let task: WorkTask
        let tab: TaskTab
        let settings: AppSettings
        let claudeSettings: URL
        let launches: Launches
        let preflight: ClaudePreflight

        func launch(resumeSessionID: String? = nil) {
            AgentLauncher.launch(
                blocks: [], task: task, tab: tab, resumeSessionID: resumeSessionID, preflight: preflight
            )
        }

        /// The words of the last terminal command, without the shell quoting.
        func words() throws -> [String] {
            try #require(launches.commands.last)
                .split(separator: " ")
                .map { $0.replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "\\", with: "") }
        }

        func followClaudeCode(defaultMode: String) throws {
            try #"{ "permissions": { "defaultMode": "\#(defaultMode)" } }"#
                .write(to: claudeSettings, atomically: true, encoding: .utf8)
            settings.defaultPermissionMode = .followClaudeCode
        }

        func value(after flag: String) throws -> String? {
            let words = try words()
            return words.firstIndex(of: flag).map { words[$0 + 1] }
        }
    }

    /// Feeds hook events through a monitor wired to the tab as `MainWindow`
    /// wires the app's. Each call appends, as the hooks do.
    private func deliver(_ events: [String], to fixture: Fixture, isReplay: Bool = false) throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "mode-\(UUID().uuidString).jsonl")
        try Data(events.map { $0 + "\n" }.joined().utf8).write(to: url)
        let monitor = AgentEventMonitor(statusEngine: StatusEngine())
        monitor.onPermissionModeReported = { tabID, reported in
            guard tabID == fixture.tab.id else { return }
            AgentLauncher.recordReportedPermissionMode(reported, on: fixture.tab, settings: fixture.settings)
        }
        defer { try? FileManager.default.removeItem(at: url) }
        monitor.drain(url: url, taskID: fixture.task.id, tabID: fixture.tab.id, isReplay: isReplay)
    }

    private func hook(_ mode: String, agentID: String? = nil) -> String {
        let agent = agentID.map { #","agent_id":"\#($0)""# } ?? ""
        return #"{"hook_event_name":"PreToolUse","permission_mode":"\#(mode)"\#(agent)}"#
    }

    private func withFixture(_ body: (Fixture) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "terminal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "ClaudeTerminalLaunchTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        // A missing file, so following Claude Code resolves no mode.
        let settings = AppSettings(defaults: defaults, claudeSettingsPath: folder.appending(path: "settings.json").path)
        settings.defaultPermissionMode = .acceptEdits
        settings.defaultClaudeModel = .model(.opus)
        settings.defaultEffort = .low
        let task = WorkTask(title: "T", orderIndex: 0)
        let tab = TaskTab(kind: .agent, orderIndex: 0, task: task)
        task.tabs = [tab]
        tab.workingDirectoryPath = folder.path
        tab.transport = .terminal
        let launches = Launches()
        defer {
            AgentSessionManager.shared.closeSession(for: tab.id)
            StatusEngine.shared.forget(tabID: tab.id, taskID: task.id)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        try body(Fixture(
            task: task, tab: tab, settings: settings,
            claudeSettings: folder.appending(path: "settings.json"), launches: launches,
            preflight: ClaudePreflight(
                isTrusted: { _ in true }, isCLIAvailable: { true }, settings: settings,
                spawn: { _, arguments, _, _ in launches.headlessArguments.append(arguments) },
                hookSettingsPath: { nil },
                openTerminal: { _, options in launches.commands.append(options.command ?? "") }
            )
        ))
    }

    @Test(arguments: [PermissionMode.plan, .manual])
    func theTabsModeIsPassed(mode: PermissionMode) throws {
        try withFixture { fixture in
            fixture.tab.permissionMode = mode

            fixture.launch()

            try #expect(fixture.value(after: "--permission-mode") == mode.token)
        }
    }

    @Test func aTabWithNothingChosenLaunchesWithTheDefaults() throws {
        try withFixture { fixture in
            fixture.launch()

            try #expect(fixture.value(after: "--permission-mode") == "acceptEdits")
            try #expect(fixture.value(after: "--model") == "opus[1m]")
            try #expect(fixture.value(after: "--effort") == "low")
        }
    }

    /// A flag would outrank a stricter project setting, or loosen `dontAsk`.
    @Test(arguments: [("dontAsk", nil), ("default", nil), ("plan", "plan")] as [(String, String?)])
    func followingClaudeCodeLeavesDefaultAndUnofferedModesToTheCLI(configured: String, passed: String?) throws {
        try withFixture { fixture in
            try fixture.followClaudeCode(defaultMode: configured)

            fixture.launch()

            try #expect(fixture.value(after: "--permission-mode") == passed)
            #expect(fixture.tab.permissionMode == nil)
        }
    }

    @Test func switchingToManualFromAModeLeftToTheCLIIsKept() throws {
        try withFixture { fixture in
            try fixture.followClaudeCode(defaultMode: "dontAsk")

            try deliver([hook("default")], to: fixture)

            #expect(fixture.tab.permissionMode == .manual)
        }
    }

    @Test func switchingFromHeadlessKeepsAModeTheTerminalWouldLeaveToTheCLI() throws {
        try withFixture { fixture in
            try fixture.followClaudeCode(defaultMode: "default")
            fixture.tab.transport = .headless
            fixture.launch()

            AgentLauncher.switchTransport(task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            try #expect(fixture.value(after: "--permission-mode") == "manual")
        }
    }

    @Test(arguments: [(AgentTransport.headless, PermissionMode.manual), (.terminal, nil)] as [(AgentTransport, PermissionMode?)])
    func theComposerShowsTheModeTheTransportInherits(transport: AgentTransport, shown: PermissionMode?) throws {
        try withFixture { fixture in
            try fixture.followClaudeCode(defaultMode: "dontAsk")
            fixture.tab.transport = transport

            let composer = ComposerSettings(
                session: nil, tab: fixture.tab, defaults: .resolved(task: fixture.task, settings: fixture.settings)
            )

            #expect(composer.permissionMode == shown)
        }
    }

    @Test func aFreshLaunchPassesTheTabsModelAndEffort() throws {
        try withFixture { fixture in
            fixture.tab.model = .sonnet
            fixture.tab.effort = .high
            fixture.tab.isEffortUserChosen = true

            fixture.launch()

            try #expect(fixture.value(after: "--model") == "sonnet[1m]")
            try #expect(fixture.value(after: "--effort") == "high")
        }
    }

    @Test func aResumeLeavesAnUnchosenModelToTheCLI() throws {
        try withFixture { fixture in
            fixture.tab.model = .sonnet5dot6
            fixture.tab.effort = .max

            fixture.launch(resumeSessionID: "abc")

            try #expect(fixture.value(after: "--resume") == "abc")
            try #expect(fixture.value(after: "--model") == nil)
            try #expect(fixture.value(after: "--effort") == "low")
        }
    }

    @Test func aResumePassesAChosenModel() throws {
        try withFixture { fixture in
            fixture.tab.model = .sonnet
            fixture.tab.isModelUserChosen = true

            fixture.launch(resumeSessionID: "abc")

            try #expect(fixture.value(after: "--model") == "sonnet[1m]")
        }
    }

    /// `claude --help` lists no `ultra`, which a Codex default can be.
    @Test func anEffortClaudeCodeLacksIsNeverPassed() throws {
        try withFixture { fixture in
            fixture.settings.defaultEffort = .ultra
            fixture.tab.effortRaw = "ultra"
            fixture.tab.isEffortUserChosen = true

            fixture.launch()

            try #expect(fixture.value(after: "--effort") == "max")
        }
    }

    @Test func switchingFromHeadlessKeepsTheModeModelAndEffort() throws {
        try withFixture { fixture in
            fixture.tab.transport = .headless
            fixture.tab.agentSessionID = "abc"
            fixture.tab.permissionMode = .manual
            fixture.tab.model = .sonnet
            fixture.tab.isModelUserChosen = true
            fixture.tab.effort = .high
            fixture.tab.isEffortUserChosen = true
            fixture.launch(resumeSessionID: "abc")

            AgentLauncher.switchTransport(task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            try #expect(fixture.value(after: "--resume") == "abc")
            try #expect(fixture.value(after: "--permission-mode") == "manual")
            try #expect(fixture.value(after: "--model") == "sonnet[1m]")
            try #expect(fixture.value(after: "--effort") == "high")
        }
    }

    /// Nothing has saved the mode to the tab while its chat is unmounted.
    @Test func switchingFromHeadlessKeepsAModeOnlyTheSessionHolds() throws {
        try withFixture { fixture in
            fixture.tab.transport = .headless
            fixture.launch()
            let session = try #require(
                AgentSessionManager.shared.existingSession(for: fixture.tab.id) as? HeadlessSession
            )
            session.setPermissionMode(.plan)

            AgentLauncher.switchTransport(task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            try #expect(fixture.value(after: "--permission-mode") == "plan")
        }
    }

    @Test func switchingBackToHeadlessKeepsTheMode() throws {
        try withFixture { fixture in
            fixture.tab.permissionMode = .manual
            fixture.launch()

            AgentLauncher.switchTransport(task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            let arguments = try #require(fixture.launches.headlessArguments.last)
            let flag = try #require(arguments.firstIndex(of: "--permission-mode"))
            #expect(arguments[flag + 1] == "manual")
        }
    }

    @Test func refreshingPassesTheTabsMode() throws {
        try withFixture { fixture in
            fixture.tab.permissionMode = .manual

            AgentLauncher.refresh(task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            try #expect(fixture.value(after: "--permission-mode") == "manual")
        }
    }

    @Test(arguments: [
        (PermissionMode.bypassPermissions, "default", PermissionMode.manual),
        (.plan, "acceptEdits", .acceptEdits),
    ])
    func aModeChangedInTheTUISurvivesARelaunch(
        launched: PermissionMode, reported: String, expected: PermissionMode
    ) throws {
        try withFixture { fixture in
            fixture.tab.permissionMode = launched
            fixture.launch()

            try deliver([hook(reported)], to: fixture)
            AgentLauncher.refresh(task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            #expect(fixture.tab.permissionMode == expected)
            try #expect(fixture.value(after: "--permission-mode") == expected.token)
        }
    }

    @Test func anInheritedModeStaysUnset() throws {
        try withFixture { fixture in
            try deliver([hook("acceptEdits")], to: fixture)
            #expect(fixture.tab.permissionModeRaw == nil)

            fixture.task.permissionMode = .plan
            try deliver([hook("plan")], to: fixture)
            #expect(fixture.tab.permissionModeRaw == nil)

            try deliver([hook("default")], to: fixture)
            #expect(fixture.tab.permissionMode == .manual)
        }
    }

    /// `watch` reads the backlog itself and then follows the file.
    @Test
    func watchReportsOnlyModesWrittenAfterItStarted() async throws {
        let taskID = UUID()
        let tabID = UUID()
        let url = AppPaths.eventsFile(taskID: taskID, tabID: tabID)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((hook("bypassPermissions") + "\n").utf8).write(to: url)
        let monitor = AgentEventMonitor(statusEngine: StatusEngine())
        let (modes, reported) = AsyncStream.makeStream(of: String.self)
        monitor.onPermissionModeReported = { _, mode in reported.yield(mode) }
        defer {
            monitor.stopAll()
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }

        monitor.watch(taskID: taskID, tabID: tabID)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((hook("plan") + "\n").utf8))

        var iterator = modes.makeAsyncIterator()
        let first = await iterator.next()
        #expect(first == "plan")
    }

    @Test(arguments: [true, false])
    func switchingWithNoDefaultNeverLoosensTheCLIsMode(hookArrived: Bool) throws {
        try withFixture { fixture in
            fixture.settings.defaultPermissionMode = .followClaudeCode
            fixture.launch()
            if hookArrived { try deliver([hook("default")], to: fixture) }

            AgentLauncher.switchTransport(task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            let arguments = try #require(fixture.launches.headlessArguments.last)
            let flag = try #require(arguments.firstIndex(of: "--permission-mode"))
            #expect(arguments[flag + 1] == "manual")
        }
    }

    @Test func aReplayedModeIsIgnored() throws {
        try withFixture { fixture in
            fixture.tab.permissionMode = .manual

            try deliver([hook("bypassPermissions")], to: fixture, isReplay: true)

            #expect(fixture.tab.permissionMode == .manual)
        }
    }

    @Test func aSubagentsModeIsIgnored() throws {
        try withFixture { fixture in
            fixture.tab.permissionMode = .manual

            try deliver([hook("bypassPermissions", agentID: "a1")], to: fixture)

            #expect(fixture.tab.permissionMode == .manual)
        }
    }

    @Test(arguments: ["dontAsk", "somethingNew"])
    func aModePlumeDoesNotOfferLeavesTheTabUnchanged(reported: String) throws {
        try withFixture { fixture in
            fixture.tab.permissionMode = .plan

            try deliver([hook(reported)], to: fixture)

            #expect(fixture.tab.permissionMode == .plan)
        }
    }

    @Test(arguments: [
        (AgentProviderKind.claudeCode, AgentTransport.headless), (.codex, .terminal),
    ])
    func onlyATerminalClaudeTabTakesAReportedMode(provider: AgentProviderKind, transport: AgentTransport) throws {
        try withFixture { fixture in
            fixture.tab.provider = provider
            fixture.tab.transport = transport
            fixture.tab.permissionModeRaw = "manual"

            try deliver([hook("bypassPermissions")], to: fixture)

            #expect(fixture.tab.permissionModeRaw == "manual")
        }
    }

    @Test func anEventWithoutAModeLeavesTheTabUnchanged() throws {
        try withFixture { fixture in
            try deliver([#"{"hook_event_name":"Notification"}"#], to: fixture)

            #expect(fixture.tab.permissionModeRaw == nil)
        }
    }

    @Test func anUnchangedModeIsNotWrittenAgain() throws {
        try withFixture { fixture in
            fixture.tab.permissionMode = .manual
            var writes = 0
            withObservationTracking {
                _ = fixture.tab.permissionModeRaw
            } onChange: {
                MainActor.assumeIsolated { writes += 1 }
            }

            try deliver([hook("default")], to: fixture)

            #expect(writes == 0)
        }
    }
}
