import Foundation
import GhosttyTerminal
import Testing
@testable import Plume

/// A Claude Code tab on the terminal transport starts with the tab's own
/// permission mode, model and effort, as a headless one does.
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

        func value(after flag: String) throws -> String? {
            let words = try words()
            return words.firstIndex(of: flag).map { words[$0 + 1] }
        }
    }

    private func withFixture(_ body: (Fixture) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "terminal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "ClaudeTerminalLaunchTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = AppSettings(defaults: defaults)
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
            task: task, tab: tab, settings: settings, launches: launches,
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
}
