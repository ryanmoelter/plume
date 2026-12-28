import Foundation
import SwiftData
import Testing
@testable import Plume

/// Every way of starting headless Claude Code passes `--effort` with the
/// effort the composer shows: the user's pick, or else Plume's default.
@MainActor
struct ClaudeLaunchEffortTests {
    /// Collects each launch's argv in place of starting `claude`.
    private final class Launches {
        var arguments: [[String]] = []

        var lastEffort: String? { value(after: "--effort") }

        func value(after flag: String) -> String? {
            guard let last = arguments.last, let index = last.firstIndex(of: flag) else { return nil }
            return last[last.index(after: index)]
        }
    }

    @MainActor
    private struct Fixture {
        let task: WorkTask
        let tab: TaskTab
        let settings: AppSettings
        let launches: Launches
        let preflight: ClaudePreflight

        var session: HeadlessSession? {
            AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession
        }

        var composer: ComposerSettings {
            ComposerSettings(session: session, tab: tab, defaults: .resolved(task: task, settings: settings))
        }

        var refusal: ClaudePreflight {
            var refusal = preflight
            refusal.isCLIAvailable = { false }
            return refusal
        }
    }

    private func withFixture(
        default defaultEffort: AgentEffort? = nil, model: AgentModel = .opus5dot6, _ body: (Fixture) throws -> Void
    ) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "effort-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let suite = "ClaudeLaunchEffortTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let settings = AppSettings(defaults: defaults)
        settings.defaultClaudeModel = .model(model)
        if let defaultEffort { settings.defaultEffort = defaultEffort }
        let task = WorkTask(title: "T", orderIndex: 0)
        let tab = TaskTab(kind: .agent, orderIndex: 0, task: task)
        task.tabs = [tab]
        tab.workingDirectoryPath = folder.path
        let launches = Launches()
        defer {
            AgentSessionManager.shared.closeSession(for: tab.id)
            UntrustedDirectoryStore.shared.clear(tabID: tab.id)
            PendingFirstMessageStore.shared.forget(tabID: tab.id)
            StatusEngine.shared.forget(tabID: tab.id, taskID: task.id)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        try body(Fixture(
            task: task, tab: tab, settings: settings, launches: launches,
            preflight: ClaudePreflight(
                isTrusted: { _ in true }, isCLIAvailable: { true }, settings: settings,
                spawn: { _, arguments, _, _ in launches.arguments.append(arguments) }
            )
        ))
    }

    private func pick(_ effort: AgentEffort, on tab: TaskTab) {
        tab.effort = effort
        tab.isEffortUserChosen = true
    }

    @Test func aFirstLaunchPassesTheChosenEffort() throws {
        try withFixture(default: .low) { fixture in
            pick(.high, on: fixture.tab)

            AgentLauncher.launch(
                blocks: [.text("Hello")], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight
            )

            #expect(fixture.launches.lastEffort == "high")
            #expect(fixture.composer.effort == .high)
        }
    }

    @Test func aRelaunchPassesTheChosenEffort() throws {
        try withFixture(default: .low) { fixture in
            pick(.high, on: fixture.tab)
            AgentLauncher.launch(blocks: [], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            AgentLauncher.relaunchHeadless(task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            #expect(fixture.launches.arguments.count == 2)
            #expect(fixture.launches.lastEffort == "high")
            #expect(fixture.composer.effort == .high)
        }
    }

    /// `.medium` is the default of a user who never set one.
    @Test(arguments: [(AgentEffort?.none, "medium"), (.xhigh, "xhigh")])
    func withNothingChosenTheDefaultIsShownAndPassed(stored: AgentEffort?, passed: String) throws {
        try withFixture(default: stored) { fixture in
            #expect(fixture.composer.effort.token == passed)

            AgentLauncher.launch(blocks: [], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            #expect(fixture.launches.lastEffort == passed)
            #expect(fixture.session?.effort?.token == passed)
            #expect(fixture.composer.effort.token == passed)
        }
    }

    /// A Codex default can be `ultra`, which Claude Code has no level for.
    @Test func aDefaultClaudeCodeLacksIsClamped() throws {
        try withFixture(default: .ultra) { fixture in
            #expect(fixture.composer.effort == .max)

            AgentLauncher.launch(blocks: [], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            #expect(fixture.launches.lastEffort == "max")
        }
    }

    /// A chat records the effort it last ran at even when nobody picked it.
    @Test func aResumeFollowsTheDefaultOverARecordedEffort() throws {
        try withFixture(default: .high) { fixture in
            fixture.tab.effort = .low
            #expect(fixture.composer.effort == .high)

            AgentLauncher.launch(
                blocks: [], task: fixture.task, tab: fixture.tab, resumeSessionID: "abc", preflight: fixture.preflight
            )

            #expect(fixture.launches.value(after: "--resume") == "abc")
            #expect(fixture.launches.lastEffort == "high")
            #expect(fixture.composer.effort == .high)
        }
    }

    @Test func aForkPassesTheShownEffort() throws {
        try withFixture { fixture in
            pick(.max, on: fixture.tab)

            AgentLauncher.launch(
                blocks: [], task: fixture.task, tab: fixture.tab, resumeSessionID: "parent",
                fork: .init(newSessionID: "fork", cutAfterMessageUUID: nil), preflight: fixture.preflight
            )

            #expect(fixture.launches.arguments.last?.contains("--fork-session") == true)
            #expect(fixture.launches.lastEffort == "max")
            #expect(fixture.composer.effort == .max)
        }
    }

    @Test func aNewChatInTheSameTabKeepsTheChosenEffort() throws {
        try withFixture { fixture in
            pick(.high, on: fixture.tab)
            AgentLauncher.launch(blocks: [], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            TaskStore.startNewChat(fixture.tab, startingOver: { _ in })
            #expect(fixture.composer.effort == .high)
            AgentLauncher.launch(blocks: [], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            #expect(fixture.launches.arguments.count == 2)
            #expect(fixture.launches.lastEffort == "high")
        }
    }

    @Test func anEffortPickedAfterARefusalWinsOnTheRetry() throws {
        try withFixture(default: .low) { fixture in
            AgentLauncher.launch(
                blocks: [.text("Hello")], task: fixture.task, tab: fixture.tab, sessionID: "new-id",
                preflight: fixture.refusal
            )
            #expect(fixture.launches.arguments.isEmpty)
            #expect(fixture.composer.effort == .low)

            fixture.composer.setEffort(.high)
            AgentLauncher.retryFailedStart(task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            #expect(fixture.launches.value(after: "--session-id") == "new-id")
            #expect(fixture.launches.lastEffort == "high")
            #expect(fixture.composer.effort == .high)
        }
    }

    @Test func aDefaultChangedAfterARefusalWinsOnTheRetry() throws {
        try withFixture(default: .low) { fixture in
            AgentLauncher.launch(
                blocks: [.text("Hello")], task: fixture.task, tab: fixture.tab, preflight: fixture.refusal
            )

            fixture.settings.defaultEffort = .high
            #expect(fixture.composer.effort == .high)
            AgentLauncher.retryFailedStart(task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            #expect(fixture.launches.lastEffort == "high")
            #expect(fixture.composer.effort == .high)
        }
    }

    @Test func anExitedSessionShowsWhatTheRelaunchPasses() throws {
        try withFixture(default: .low) { fixture in
            AgentLauncher.launch(blocks: [], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)
            #expect(fixture.composer.effort == .low)
            fixture.settings.defaultEffort = .high
            #expect(fixture.composer.effort == .low)

            fixture.session?.debugExit(status: 1, errorLine: nil)
            #expect(fixture.composer.effort == .high)
            AgentLauncher.relaunchHeadless(task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            #expect(fixture.launches.lastEffort == "high")
        }
    }

    // MARK: - Models that lack the level

    /// Claude Code ignores the flag on such a model and applies it once
    /// `set_model` reaches one that takes effort.
    @Test func theEffortSurvivesAModelThatTakesNone() throws {
        try withFixture(default: .low, model: .haiku4dot5At200K) { fixture in
            pick(.high, on: fixture.tab)
            #expect(!fixture.composer.takesEffort)
            #expect(fixture.composer.efforts.isEmpty)

            AgentLauncher.launch(blocks: [], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)
            #expect(fixture.launches.lastEffort == "high")
            #expect(!fixture.composer.takesEffort)

            fixture.composer.setModel(.opus5dot6)

            #expect(fixture.composer.takesEffort)
            #expect(fixture.composer.effort == .high)
            #expect(fixture.session?.effort == .high)
        }
    }

    /// The tab records no model, so Plume can't tell what a resume runs on.
    @Test func aResumePassesTheEffortWhenOnlyTheDefaultModelTakesNone() throws {
        try withFixture(default: .high, model: .haiku4dot5At200K) { fixture in
            AgentLauncher.launch(
                blocks: [], task: fixture.task, tab: fixture.tab, resumeSessionID: "abc", preflight: fixture.preflight
            )

            #expect(fixture.launches.lastEffort == "high")
        }
    }

    @Test func aLevelTheModelLacksShowsAsTheOneBelow() throws {
        try withFixture(model: AgentModel(unrecognizedID: "claude-opus-4-6")) { fixture in
            pick(.xhigh, on: fixture.tab)
            #expect(fixture.composer.effort == .high)
            #expect(!fixture.composer.efforts.contains(.xhigh))

            AgentLauncher.launch(blocks: [], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            #expect(fixture.composer.effort == .high)
        }
    }

    // MARK: - Saving the session's effort on the tab

    @Test func aPickOutlivesAModelThatLacksIt() throws {
        try withFixture(model: AgentModel(unrecognizedID: "claude-opus-4-6")) { fixture in
            pick(.xhigh, on: fixture.tab)
            AgentLauncher.launch(blocks: [], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)
            AgentLauncher.persistLiveSettings(of: try #require(fixture.session), to: fixture.tab)
            #expect(fixture.tab.effort == .xhigh)

            fixture.composer.setModel(.opus5dot6)
            #expect(fixture.composer.effort == .xhigh)
            AgentLauncher.relaunchHeadless(task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            #expect(fixture.launches.lastEffort == "xhigh")
            #expect(fixture.composer.effort == .xhigh)
        }
    }

    @Test func theSessionsStartingEffortNeverReplacesAPick() throws {
        try withFixture { fixture in
            pick(.xhigh, on: fixture.tab)
            let session = HeadlessSession(tabID: fixture.tab.id, taskID: fixture.task.id, initialEffort: .medium)

            AgentLauncher.persistEffort(of: session, to: fixture.tab)

            #expect(fixture.tab.effort == .xhigh)
        }
    }

    @Test func aPickMadeOnTheSessionIsKept() throws {
        try withFixture(default: .low) { fixture in
            AgentLauncher.launch(blocks: [], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)
            fixture.session?.setEffort(.max)

            AgentLauncher.relaunchHeadless(task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            #expect(fixture.tab.isEffortUserChosen)
            #expect(fixture.launches.lastEffort == "max")
            #expect(fixture.composer.effort == .max)
        }
    }

    // MARK: - A typed /effort

    @Test(arguments: ["/effort high", "  /effort   HIGH \n"])
    func aTypedEffortBeforeTheLaunchIsPassedByIt(text: String) throws {
        try withFixture(default: .low) { fixture in
            #expect(fixture.composer.runEffortCommand(text))

            #expect(fixture.session == nil)
            #expect(fixture.tab.isEffortUserChosen)
            #expect(fixture.composer.effort == .high)
            AgentLauncher.launch(blocks: [], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)
            #expect(fixture.launches.lastEffort == "high")
        }
    }

    @Test func aTypedEffortIsSentOnceAndSurvivesARelaunch() throws {
        try withFixture(default: .low) { fixture in
            AgentLauncher.launch(blocks: [], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)
            var lines: [String] = []
            fixture.session?.debugLineSink = { lines.append($0) }

            #expect(fixture.composer.runEffortCommand("/effort high"))

            #expect(lines.filter { $0.contains("effort high") }.count == 1)
            #expect(fixture.session?.queuedMessages.isEmpty == true)
            #expect(fixture.composer.effort == .high)
            AgentLauncher.relaunchHeadless(task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)
            #expect(fixture.launches.lastEffort == "high")
            #expect(fixture.composer.effort == .high)
        }
    }

    @Test func aTypedEffortDuringATurnWaitsInTheQueue() throws {
        try withFixture(default: .low) { fixture in
            AgentLauncher.launch(blocks: [], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)
            let session = try #require(fixture.session)
            session.queuedMessageDelivery = { .endOfTurn }
            var lines: [String] = []
            session.debugLineSink = { lines.append($0) }
            session.submit(text: "Hello")

            #expect(fixture.composer.runEffortCommand("/effort high"))

            #expect(!lines.contains { $0.contains("effort high") })
            #expect(session.queuedMessages.map(\.plainText) == ["/effort high"])
            #expect(fixture.composer.effort == .high)
            let result = #"{"type":"result","subtype":"success","is_error":false,"result":"DONE"}"#
            session.handle(try #require(StreamJSONDecoder.decode(line: result)))
            #expect(lines.filter { $0.contains("effort high") }.count == 1)
        }
    }

    @Test func aTypedEffortTheModelLacksIsKeptForOneThatHasIt() throws {
        try withFixture(default: .low, model: AgentModel(unrecognizedID: "claude-opus-4-6")) { fixture in
            AgentLauncher.launch(blocks: [], task: fixture.task, tab: fixture.tab, preflight: fixture.preflight)

            #expect(fixture.composer.runEffortCommand("/effort xhigh"))

            #expect(fixture.composer.effort == .high)
            #expect(fixture.tab.effort == .xhigh)
            fixture.composer.setModel(.opus5dot6)
            #expect(fixture.composer.effort == .xhigh)
        }
    }

    @Test(arguments: [
        "/effort", "/effort auto", "/effort ultra", "/effort ultracode on", "/effort bogus",
        "/effort high please", "/effort high\nThen fix it", "Use /effort high", "/efforts high", "effort high",
    ])
    func otherTextIsNotAnEffortCommand(text: String) throws {
        try withFixture(default: .low) { fixture in
            #expect(!fixture.composer.runEffortCommand(text))
            #expect(fixture.tab.effort == nil)
            #expect(!fixture.tab.isEffortUserChosen)
        }
    }

    @Test(arguments: [
        (AgentProviderKind.claudeCode, AgentTransport.terminal), (.codex, .headless), (.antigravity, .headless),
    ])
    func otherAgentsGetTheirEffortCommandAsTyped(provider: AgentProviderKind, transport: AgentTransport) throws {
        try withFixture(default: .low) { fixture in
            fixture.tab.provider = provider
            fixture.tab.transport = transport

            #expect(!fixture.composer.runEffortCommand("/effort high"))
            #expect(!fixture.tab.isEffortUserChosen)
        }
    }

    // MARK: - Child sessions

    /// The parent runs at high, whatever its tab or Plume's default says.
    @Test(arguments: [(String?.none, "high"), ("low", "low")])
    func aChildPassesTheRequestedEffortOrItsParents(requested: String?, passed: String) async throws {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        let context = ModelContext(container)
        let task = TaskStore.createTask(in: context, siblings: [])
        let parent = try #require(task.tabs.first)
        let folder = FileManager.default.temporaryDirectory.appending(path: "effort-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        parent.workspace = .directory(folder.path)
        parent.transport = .headless
        parent.permissionMode = .manual
        let suite = "ClaudeLaunchEffortTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: defaults)
        settings.defaultClaudeModel = .model(.opus5dot6)
        settings.defaultEffort = .medium
        let launches = Launches()
        let preflight = ClaudePreflight(
            isTrusted: { _ in true }, isCLIAvailable: { true }, settings: settings,
            spawn: { _, arguments, _, _ in launches.arguments.append(arguments) }
        )
        pick(.high, on: parent)
        AgentLauncher.launch(blocks: [], task: task, tab: parent, preflight: preflight)
        defer { for tab in task.tabs { AgentSessionManager.shared.closeSession(for: tab.id) } }
        var arguments: [String: JSONValue] = [
            "title": .string("Child"), "prompt": .string("p"), "initiation": .string("user_asked"),
            "use_worktree": .bool(false),
        ]
        if let requested { arguments["effort"] = .string(requested) }

        let coordinator = ChildSessionCoordinator(scheduleCheck: { _, _ in {} }, preflight: preflight)
        let result = await coordinator.startSession(
            try StartSessionRequest.parse(arguments).get(), from: parent, approvedByUser: true
        )

        _ = try result.get()
        #expect(launches.arguments.count == 2)
        #expect(launches.lastEffort == passed)
        let child = try #require(task.liveTabs.first { $0.id != parent.id })
        #expect(AgentSessionManager.shared.existingSession(for: child.id)?.effort?.token == passed)
    }

    @Test func aForkRelaunchedWithoutItsCutPassesTheShownEffort() throws {
        try withFixture(default: .low) { fixture in
            pick(.high, on: fixture.tab)

            AgentLauncher.relaunchForkWithoutCut(
                task: fixture.task, tab: fixture.tab, resumeSessionID: "parent", newSessionID: "fork",
                preflight: fixture.preflight
            )

            #expect(fixture.launches.value(after: "--session-id") == "fork")
            #expect(fixture.launches.lastEffort == "high")
        }
    }
}
