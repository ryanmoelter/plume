import Foundation
import SwiftData
import SwiftUI
import Testing
@testable import Plume

/// The quota stores drive each tab's watch, and an alert reaches its agent:
/// it wakes an idle one, joins a working one's turn without the user's queue,
/// and waits for one that is quiet or interrupted.
@MainActor
struct QuotaWatchCoordinatorTests {
    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var checks: [(date: Date, run: @MainActor () -> Void)] = []
    }

    private final class Lines {
        var all: [String] = []
        var alerts: [String] { all.filter { $0.contains("quota_alert") } }
    }

    private struct Agent {
        let tab: TaskTab
        let session: HeadlessSession
        let lines: Lines
    }

    private let context: ModelContext
    private let clock = Clock()
    private let sources = QuotaWatchSources(claude: QuotaStore(), codex: CodexQuotaStore(), antigravity: AntigravityQuotaStore())
    private let delivery = ChildSessionCoordinator(scheduleCheck: { _, _ in {} })
    private let watches: QuotaWatchCoordinator

    init() throws {
        context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
        watches = Self.coordinator(sources, delivery, clock)
        watches.start(in: context)
    }

    private static func coordinator(
        _ sources: QuotaWatchSources, _ delivery: ChildSessionCoordinator, _ clock: Clock
    ) -> QuotaWatchCoordinator {
        QuotaWatchCoordinator(sources: sources, delivery: delivery, now: { clock.now }, scheduleCheck: { date, run in
            clock.checks.append((date, run))
            return {}
        })
    }

    private func tab(_ provider: AgentProviderKind = .claudeCode) throws -> TaskTab {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let tab = try #require(task.tabs.first)
        tab.providerID = provider.rawValue
        tab.transport = .headless
        try context.save()
        return tab
    }

    private func agent(startedBy parent: Agent? = nil) throws -> Agent {
        let tab = try parent.map {
            TaskStore.addChildTab(to: try #require($0.tab.task), parent: $0.tab, in: context)
        } ?? tab()
        let task = try #require(tab.task)
        let session = try #require(AgentSessionManager.shared.session(for: tab.id, taskID: task.id) as? HeadlessSession)
        let lines = Lines()
        session.debugLineSink = { lines.all.append($0) }
        delivery.attach(to: session, task: task, tab: tab)
        return Agent(tab: tab, session: session, lines: lines)
    }

    private func forget(_ agent: Agent) {
        _ = AgentSessionManager.shared.detachSession(for: agent.tab.id)
        delivery.tabForgotten(agent.tab.id)
        StatusEngine.shared.forget(tabID: agent.tab.id, taskID: agent.session.taskID)
    }

    /// One reading of Claude's windows, a second after the last.
    private func use(_ fiveHour: Double, sevenDay: Double = 0.1, resetsIn: TimeInterval = 7200, overage: Bool = false) async {
        clock.now += 1
        sources.claude.record(rateLimit(fiveHour, sevenDay, resetsIn: resetsIn, overage: overage), at: clock.now)
        await watches.delivering?.value
    }

    private func rateLimit(_ fiveHour: Double, _ sevenDay: Double, resetsIn: TimeInterval, overage: Bool) -> RateLimitInfo {
        RateLimitInfo(
            fiveHour: .init(utilization: fiveHour, resetsAt: Date(timeIntervalSince1970: 1_800_000_000 + resetsIn)),
            sevenDay: .init(utilization: sevenDay, resetsAt: Date(timeIntervalSince1970: 1_800_300_000)),
            isUsingOverage: overage
        )
    }

    private func handle(_ line: String, in session: HeadlessSession) throws {
        session.handle(try #require(StreamJSONDecoder.decode(line: line)))
    }

    private func finishTurn(_ session: HeadlessSession) throws {
        try handle(#"{"type":"result","subtype":"success","is_error":false,"result":"DONE"}"#, in: session)
    }

    private func openToolCall(in session: HeadlessSession) throws {
        try handle(
            #"{"type":"assistant","uuid":"a1","parent_tool_use_id":null,"message":{"id":"m1","role":"assistant","content":[{"type":"tool_use","id":"toolu_1","name":"Bash","input":{"command":"sleep 5"}}]}}"#,
            in: session
        )
    }

    // MARK: - Delivery

    @Test func anAlertWakesAnIdleAgentOncePerThreshold() async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.5)
        watches.watch(agent.tab)

        await use(0.6)
        #expect(agent.lines.alerts.isEmpty)
        await use(0.71)
        #expect(agent.lines.alerts.count == 1)
        let reset = QuotaFreshness.absoluteResetLabel(resetsAt: Date(timeIntervalSince1970: 1_800_007_200), now: clock.now)
        #expect(agent.lines.alerts.first?.contains("5h quota at 71%, resets \(reset)") == true)
        #expect(agent.session.isWorking)
        try finishTurn(agent.session)

        await use(0.75)
        #expect(agent.lines.alerts.count == 1)
        await use(0.96)
        #expect(agent.lines.alerts.count == 2)
        try finishTurn(agent.session)
        await use(1)
        #expect(agent.lines.alerts.count == 2)
        #expect(!agent.session.isWorking)
        await use(1, overage: true)
        #expect(agent.lines.alerts.count == 3)
        #expect(agent.lines.alerts.last?.contains("usage credits") == true)
    }

    @Test func twoWindowsInOneReadingMakeOneTurn() async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.5)
        watches.watch(agent.tab)

        await use(0.72, sevenDay: 0.91)
        #expect(agent.lines.alerts.count == 1)
        #expect(agent.lines.alerts.first?.contains("5h quota at 72%") == true)
        #expect(agent.lines.alerts.first?.contains("7d quota at 91%") == true)
    }

    @Test(arguments: [false, true])
    func aWorkingAgentReadsItMidTurnWithoutTheQueue(quiet: Bool) async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.5)
        watches.watch(agent.tab, isQuiet: quiet)
        agent.session.submit(text: "busy")
        agent.session.submit(text: "queued by the user")
        try openToolCall(in: agent.session)

        await use(0.71)
        #expect(agent.lines.alerts.count == 1)
        #expect(agent.lines.alerts.first?.contains(#""priority":"next""#) == true)
        #expect(!agent.lines.all.contains { $0.contains("queued by the user") })
        #expect(agent.session.queuedMessages.count == 1)
    }

    /// Written with no tool call open, it could become a turn of its own.
    @Test(arguments: [false, true])
    func anAlertWaitsForAToolCall(quiet: Bool) async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.5)
        watches.watch(agent.tab, isQuiet: quiet)
        agent.session.submit(text: "busy")

        await use(0.71)
        #expect(agent.lines.alerts.isEmpty)
        try openToolCall(in: agent.session)
        #expect(agent.lines.alerts.count == 1)
    }

    @Test func anAlertTheTurnNeverTookWakesTheAgentAfterItReports() async throws {
        let parent = try agent()
        let child = try agent(startedBy: parent)
        defer {
            forget(child)
            forget(parent)
        }
        await use(0.5)
        watches.watch(child.tab)
        child.session.submit(QueuedMessage(parts: [
            .host(HostMessage(display: [.text("Go")], wire: [.text("Go")], origin: .fromParent(text: "Go")))
        ]))
        await use(0.71)
        #expect(child.lines.alerts.isEmpty)

        try finishTurn(child.session)
        #expect(child.lines.alerts.count == 1)
        #expect(child.session.isWorking)
        #expect(parent.lines.all.contains { $0.contains("DONE") })
    }

    @Test func aQuietAlertTheTurnNeverTookRidesTheNextOne() async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.5)
        watches.watch(agent.tab, isQuiet: true)
        agent.session.submit(text: "busy")
        await use(0.71)
        try finishTurn(agent.session)

        #expect(agent.lines.alerts.isEmpty)
        #expect(!agent.session.isWorking)
        agent.session.submit(text: "What next?")
        #expect(agent.lines.alerts.first?.contains("What next?") == true)
    }

    @Test func aQuietAlertLeavesAnIdleAgentAsleep() async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.5)
        watches.watch(agent.tab, isQuiet: true)

        await use(0.71)
        #expect(!agent.session.isWorking)
        await use(0.91)
        agent.session.submit(text: "Go on")
        // The newer alert replaced the unread one.
        #expect(agent.lines.alerts.count == 1)
        #expect(agent.lines.alerts.first?.contains("at 91%") == true)
        #expect(agent.lines.alerts.first?.contains("at 71%") == false)
    }

    @Test func anInterruptedAgentStaysAsleep() async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.5)
        watches.watch(agent.tab)
        StatusEngine.shared.restore(tabID: agent.tab.id, taskID: agent.session.taskID, lastStatus: .interrupted)

        await use(0.71)
        #expect(agent.lines.alerts.isEmpty)
        #expect(!agent.session.isWorking)
    }

    /// The provider refuses every turn at 100% without credits.
    @Test(arguments: [false, true])
    func aJumpToFullWakesOnlyWithCredits(credits: Bool) async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.5)
        watches.watch(agent.tab)

        await use(1, overage: credits)
        #expect(agent.session.isWorking == credits)
        #expect(agent.lines.alerts.count == (credits ? 1 : 0))
        if !credits {
            agent.session.submit(text: "Go on")
            #expect(agent.lines.alerts.first?.contains("5h quota at 100%") == true)
        }
    }

    /// The alert waits for the turn's end, and the group fills up meanwhile.
    @Test(arguments: [false, true])
    func aWaitingAlertStopsWakingOnceItsWindowIsUsedUp(credits: Bool) async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.5)
        watches.watch(agent.tab)
        agent.session.submit(text: "busy")
        await use(0.96)
        await use(1, overage: credits)

        try finishTurn(agent.session)
        #expect(agent.session.isWorking == credits)
        #expect(agent.lines.alerts.count == (credits ? 1 : 0))
        if !credits {
            agent.session.submit(text: "Go on")
            #expect(agent.lines.alerts.first?.contains("5h quota at 96%") == true)
        }
    }

    @Test func aUsedUpWindowTakesItsAlertOffTheQueue() async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.96)
        watches.watch(agent.tab)
        agent.session.submit(text: "busy")
        agent.session.submit(QueuedMessage(parts: [.host(HostMessage(notes: [note("alert", on: ["5h"])]))]))

        await use(1)
        #expect(agent.session.queue.isEmpty)
        try finishTurn(agent.session)
        #expect(!agent.session.isWorking)
        #expect(agent.session.userMessagePreamble?()?.wire.plainText.contains("alert") == true)
    }

    @Test func spentCreditsCountAsOff() {
        func creditsAreOn(_ credit: UsageCredit, overage: Bool = false) -> Bool {
            let store = QuotaStore()
            store.record(rateLimit(1, 0.1, resetsIn: 7200, overage: overage), at: clock.now)
            store.record(ClaudeUsageReading(credit: credit), at: clock.now)
            return QuotaWatchSources(claude: store).creditsAreOn(for: .claudeCode)
        }
        #expect(creditsAreOn(.init(isEnabled: true)))
        #expect(creditsAreOn(.init(usedCents: 100, limitCents: 500, isEnabled: true)))
        #expect(creditsAreOn(.init(balanceCents: 1, isEnabled: true)))
        #expect(!creditsAreOn(.init(usedCents: 500, limitCents: 500, isEnabled: true)))
        #expect(!creditsAreOn(.init(balanceCents: 0, isEnabled: true)))
        #expect(!creditsAreOn(.init(balanceCents: -5, isEnabled: true)))
        #expect(creditsAreOn(.init(balanceCents: 0, isEnabled: true), overage: true))
    }

    private func note(_ text: String, on windows: Set<String> = []) -> ChildSessionWakePolicy.Note {
        .init(childID: nil, text: text, kind: .fromOutside, quotaWindows: windows)
    }

    /// A session that isn't ready yet queues what wakes it.
    @Test(arguments: AgentProviderKind.allCases)
    func withdrawingReachesEveryProvidersQueue(provider: AgentProviderKind) throws {
        let tab = try tab(provider)
        let taskID = try #require(tab.task).id
        let queue: () -> [QueuedMessage]
        let submit: (QueuedMessage) -> Void
        switch provider {
        case .claudeCode:
            let session = HeadlessSession(tabID: tab.id, taskID: taskID)
            session.debugLineSink = { _ in }
            session.submit(text: "busy")
            AgentSessionManager.shared.debugHold(session)
            (queue, submit) = ({ session.queue }, { session.submit($0) })
        case .codex:
            let session = CodexSession(tabID: tab.id, taskID: taskID)
            AgentSessionManager.shared.debugHold(session)
            (queue, submit) = ({ session.queue }, { session.submit($0) })
        case .antigravity:
            let session = AntigravitySession(tabID: tab.id, taskID: taskID)
            AgentSessionManager.shared.debugHold(session)
            (queue, submit) = ({ session.queue }, { session.submit($0) })
        }
        defer { _ = AgentSessionManager.shared.detachSession(for: tab.id) }
        let user = QueuedMessage.Part.user([.text("Go on")])
        submit(.init(parts: [.host(HostMessage(notes: [note("alert", on: ["5h"])]))]))
        submit(.init(parts: [.host(HostMessage(notes: [note("alert", on: ["5h"]), note("peer")]))]))
        submit(.init(parts: [.host(HostMessage(notes: [note("alert", on: ["5h"])])), user]))
        submit(.init(parts: [.host(HostMessage(notes: [note("weekly", on: ["7d"])]))]))

        delivery.withdrawQuotaAlerts(from: tab.id, on: ["5h"])
        #expect(queue().map(\.parts) == [
            [.host(HostMessage(notes: [note("peer")]))], [user], [.host(HostMessage(notes: [note("weekly", on: ["7d"])]))]
        ])
        delivery.withdrawQuotaAlerts(from: tab.id, on: nil)
        #expect(queue().map(\.parts) == [[.host(HostMessage(notes: [note("peer")]))], [user]])
    }

    // MARK: - An alert the CLI holds unread

    /// A working agent whose alert at 71% is written and not yet read.
    private func agentWithAWrittenAlert() async throws -> Agent {
        let agent = try agent()
        await use(0.5)
        watches.watch(agent.tab)
        agent.session.submit(text: "busy")
        try openToolCall(in: agent.session)
        await use(0.71)
        #expect(agent.session.deliveringMessages.count == 1)
        return agent
    }

    /// Answers the newest withdrawal.
    private func answerWithdrawal(_ agent: Agent, cancelled: Bool) throws {
        let line = try #require(agent.lines.all.last { $0.contains("cancel_async_message") })
        let request = try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
        let id = try #require(request["request_id"]?.stringValue)
        try handle(
            #"{"type":"control_response","response":{"subtype":"success","request_id":"\#(id)","response":{"cancelled":\#(cancelled)}}}"#,
            in: agent.session
        )
    }

    @Test func anInterruptHoldsAWrittenAlertForTheUser() async throws {
        let agent = try await agentWithAWrittenAlert()
        defer { forget(agent) }

        agent.session.interrupt()
        try answerWithdrawal(agent, cancelled: true)
        try finishTurn(agent.session)
        #expect(!agent.session.isWorking)
        #expect(agent.lines.alerts.count == 1)

        agent.session.submit(text: "Go on")
        #expect(agent.lines.alerts.count == 2)
        #expect(agent.lines.alerts.last?.contains("Go on") == true)
    }

    @Test func unwatchingDropsAWrittenAlertForGood() async throws {
        let agent = try await agentWithAWrittenAlert()
        defer { forget(agent) }

        #expect(watches.unwatch(agent.tab))
        try answerWithdrawal(agent, cancelled: true)
        #expect(agent.session.deliveringMessages.isEmpty)
        try finishTurn(agent.session)
        agent.session.submit(text: "Go on")
        #expect(agent.lines.alerts.count == 1)
    }

    @Test func aWatchThatEndsDropsAWrittenAlert() async throws {
        let agent = try await agentWithAWrittenAlert()
        defer { forget(agent) }
        await use(0.01, resetsIn: 5 * 3600 + 1)
        #expect(!watches.isWatching(agent.tab))
        try answerWithdrawal(agent, cancelled: true)
        #expect(agent.session.deliveringMessages.isEmpty)
    }

    @Test func aNewerAlertReplacesAWrittenOne() async throws {
        let agent = try await agentWithAWrittenAlert()
        defer { forget(agent) }
        await use(0.91)
        try answerWithdrawal(agent, cancelled: true)
        #expect(agent.session.deliveringMessages.count == 1)
        #expect(agent.session.deliveringMessages.first?.turn.wire.plainText.contains("at 91%") == true)
    }

    /// The watch ends before the alert's delivery gets to run.
    @Test func anAlertWhoseWatchHasEndedIsNotDelivered() async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.5)
        watches.watch(agent.tab)
        clock.now += 1
        sources.claude.record(rateLimit(0.71, 0.1, resetsIn: 7200, overage: false), at: clock.now)
        watches.unwatch(agent.tab)
        await watches.delivering?.value
        #expect(agent.lines.alerts.isEmpty)
        #expect(!agent.session.isWorking)
    }

    @Test func unwatchingDropsAnUnreadAlert() async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.5)
        watches.watch(agent.tab, isQuiet: true)
        await use(0.71)

        #expect(watches.unwatch(agent.tab))
        #expect(!watches.unwatch(agent.tab))
        agent.session.submit(text: "Go on")
        #expect(agent.lines.alerts.isEmpty)
    }

    // MARK: - The end

    @Test func theClockAloneEndsAWatchSilently() async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.5)
        watches.watch(agent.tab)
        let check = try #require(clock.checks.last)
        #expect(check.date == Date(timeIntervalSince1970: 1_800_007_200))

        clock.now = check.date
        check.run()
        #expect(!watches.isWatching(agent.tab))
        #expect(agent.tab.quotaWatchJSON.isEmpty)
        await use(0.95, resetsIn: 7200 + 5 * 3600)
        #expect(agent.lines.alerts.isEmpty)
    }

    @Test func aNewWindowEndsAWatch() async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.5)
        watches.watch(agent.tab)
        await use(0.02, resetsIn: 5 * 3600 + 1)
        #expect(!watches.isWatching(agent.tab))
    }

    @Test func aWatchEndsWithItsTabOrItsProvider() async throws {
        let (closed, switched) = (try tab(), try tab())
        await use(0.5)
        watches.watch(closed)
        watches.watch(switched)
        TaskStore.archive(try #require(closed.task))
        switched.providerID = AgentProviderKind.codex.rawValue

        await use(0.71)
        #expect(watches.watches.isEmpty)
        #expect(closed.quotaWatchJSON.isEmpty && switched.quotaWatchJSON.isEmpty)
    }

    @Test func fableCountsOnlyForAFableTab() async throws {
        let (fable, other) = (try tab(), try tab())
        fable.model = AgentModel(id: "claude-fable-5", label: "Fable")
        other.model = AgentModel(id: "claude-haiku-4-5", label: "Haiku")
        clock.now += 1
        sources.claude.inject(fable: .init(utilization: 0.3, resetsAt: nil), credit: nil, isUsingOverage: nil, at: clock.now)
        #expect(sources.readings(for: fable).map(\.label) == ["Fable 7d"])
        #expect(sources.readings(for: other).isEmpty)
    }

    // MARK: - Persistence

    @Test func aRelaunchKeepsTheWatchAndFiresNothingItself() async throws {
        let agent = try agent()
        defer { forget(agent) }
        await use(0.5)
        watches.watch(agent.tab, thresholds: [60, 80])
        await use(0.65)
        try finishTurn(agent.session)
        #expect(agent.lines.alerts.count == 1)

        let relaunched = Self.coordinator(sources, delivery, clock)
        relaunched.start(in: context)
        #expect(relaunched.watches == watches.watches)
        #expect(agent.lines.alerts.count == 1)

        clock.now += 1
        sources.claude.record(rateLimit(0.66, 0.1, resetsIn: 7200, overage: false), at: clock.now)
        await relaunched.delivering?.value
        #expect(agent.lines.alerts.count == 1)
        clock.now += 1
        sources.claude.record(rateLimit(0.81, 0.1, resetsIn: 7200, overage: false), at: clock.now)
        await relaunched.delivering?.value
        #expect(agent.lines.alerts.count == 2)
    }

    @Test func aWatchWhoseWindowResetWhileQuitIsGone() async throws {
        let tab = try tab()
        await use(0.5)
        watches.watch(tab)
        clock.now += 7200

        let relaunched = Self.coordinator(sources, delivery, clock)
        relaunched.start(in: context)
        #expect(relaunched.watches.isEmpty)
        #expect(tab.quotaWatchJSON.isEmpty)
    }

    @Test func aNewTabInheritsNoWatch() async throws {
        let tab = try tab()
        watches.watch(tab)
        let child = TaskStore.addChildTab(to: try #require(tab.task), parent: tab, in: context)
        #expect(!tab.quotaWatchJSON.isEmpty)
        #expect(child.quotaWatchJSON.isEmpty)
        #expect(!watches.isWatching(child))
    }

    // MARK: - The toggle and the command

    @Test func theToggleAndTheCommandShareOneWatch() async throws {
        let tab = try tab()
        await use(0.5)
        let handler = CLICommandHandler()
        handler.modelContext = context
        handler.quotaWatches = watches

        let watched = handler.watchQuota(.init(tabID: tab.id, thresholds: [100], quiet: true))
        #expect(watched.quotaWatch?.fullUsage == .onlyWithCredits)
        #expect(watched.quotaWatch?.endWindow == "5h")
        #expect(watches.isWatching(tab))

        watches.setWatching(false, tab)
        #expect(handler.unwatchQuota(.init(tabID: tab.id)).endedQuotaWatch == false)
        watches.setWatching(true, tab)
        #expect(watches.watches[tab.id]?.thresholds == QuotaWatch.defaultThresholds)
        #expect(watches.watches[tab.id]?.isQuiet == false)
        #expect(handler.unwatchQuota(.init(tabID: tab.id)).endedQuotaWatch == true)
        #expect(!watches.isWatching(tab))
    }

    @Test func aTerminalTabIsRefusedAndOffersNoToggle() throws {
        let tab = try tab()
        tab.transport = .terminal
        let handler = CLICommandHandler()
        handler.modelContext = context
        handler.quotaWatches = watches
        #expect(!QuotaWatchCoordinator.canWatch(tab))
        #expect(handler.watchQuota(.init(tabID: tab.id, quiet: false)).error?.contains("runs in a terminal") == true)
        #expect(handler.watchQuota(.init(tabID: UUID(), quiet: false)).error?.contains("not called from") == true)
    }

    @Test func theCaptionNamesTheLevelsAndTheEnd() async throws {
        #expect(QuotaAlertToggle.caption(watch: nil, creditsAreOn: false) == "Alerts at 70%, 90%, and 95% used.")
        #expect(QuotaAlertToggle.caption(watch: nil, creditsAreOn: true).contains("100%"))
        let tab = try tab()
        let unheard = watches.watch(tab)
        #expect(
            QuotaAlertToggle.caption(watch: unheard, creditsAreOn: false)
                == "Next: 70% used. Ends when the shortest window resets."
        )
        watches.unwatch(tab)
        await use(0.5)
        let watch = watches.watch(tab, thresholds: [80], isQuiet: true)
        #expect(
            QuotaAlertToggle.caption(watch: watch, creditsAreOn: false)
                == "Next, quietly: 80% used. Ends when 5h resets."
        )
        watches.unwatch(tab)
    }

    @Test func theCaptionNamesWindowsOnlyWhereTheyDiffer() async throws {
        let tab = try tab()
        await use(0.5)
        watches.watch(tab)
        func caption(credits: Bool = false) -> String {
            QuotaAlertToggle.caption(watch: watches.watches[tab.id], creditsAreOn: credits)
        }
        #expect(caption() == "Next: 70% used. Ends when 5h resets.")
        await use(0.91)
        #expect(caption() == "Next: 5h at 95%, 7d at 70%. Ends when 5h resets.")
        await use(0.96, sevenDay: 0.75)
        #expect(caption() == "Next: 7d at 90%. Ends when 5h resets.")
        #expect(caption(credits: true) == "Next: 5h at 100%, 7d at 90%. Ends when 5h resets.")
        await use(0.96, sevenDay: 0.96)
        #expect(caption(credits: true) == "Next: 100% used. Ends when 5h resets.")
        #expect(caption() == "No alerts left. Ends when 5h resets.")
    }

    /// A label of two words is a group's window.
    private func window(_ label: String) -> QuotaWatch.Window {
        let words = label.split(separator: " ")
        return .init(
            label: label, length: label.hasSuffix("5h") ? 5 * 3600 : 168 * 3600,
            group: words.count > 1 && words[0] != "Fable" ? String(words[0]) : ""
        )
    }

    private func watch(_ percents: KeyValuePairs<String, Int>, quiet: Bool = false) -> QuotaWatch {
        QuotaWatch(
            providerID: "", isQuiet: quiet,
            readings: percents.map { label, percent in
                let window = window(label)
                return .init(
                    id: label, label: label, percent: percent, resetsAt: clock.now + 7200,
                    length: window.length, group: window.group
                )
            },
            now: clock.now
        )
    }

    @Test func theOffCaptionNamesTheWindowsItCovers() {
        func caption(_ labels: String..., credits: Bool = false) -> String {
            QuotaAlertToggle.caption(watch: nil, windows: labels.map(window), creditsAreOn: credits)
        }
        #expect(caption("7d", "5h") == "Alerts for 5h and 7d at 70%, 90%, and 95% used.")
        #expect(caption("Gemini 5h", "Gemini 7d") == "Alerts for 5h and 7d at 70%, 90%, and 95% used.")
        #expect(
            caption("5h", "7d", "Fable 7d", credits: true)
                == "Alerts for 5h, 7d, and Fable 7d at 70%, 90%, 95%, and 100% used."
        )
        #expect(
            caption("Gemini 5h", "Gemini 7d", "Claude 5h", "Claude 7d")
                == "Alerts for every window at 70%, 90%, and 95% used."
        )
    }

    @Test func theCaptionNamesAGroupOnlyWhenThereAreSeveral() {
        func caption(_ percents: KeyValuePairs<String, Int>, quiet: Bool = false) -> String {
            QuotaAlertToggle.caption(watch: watch(percents, quiet: quiet), creditsAreOn: false)
        }
        #expect(caption(["Gemini 5h": 92, "Gemini 7d": 40]) == "Next: 5h at 95%, 7d at 70%. Ends when 5h resets.")
        let several: KeyValuePairs = ["Gemini 5h": 92, "Gemini 7d": 75, "Claude 5h": 10, "Claude 7d": 96]
        #expect(caption(several).hasPrefix("Next level varies by window, from 70%. Ends when "))
        #expect(caption(several, quiet: true).hasPrefix("Quiet alerts vary by window, from 70%. Ends when "))
    }

    @Test(arguments: [AgentProviderKind.claudeCode, .codex])
    func theReportListsOnlyTheLevelsThatCanFire(provider: AgentProviderKind) throws {
        let tab = try tab(provider)
        if provider == .codex {
            sources.codex.record(.object(["rateLimits": .object([
                "limitId": .string("codex"),
                "primary": .object(["usedPercent": .number(72), "windowDurationMins": .number(300)])
            ])]), at: clock.now)
        } else {
            sources.claude.record(rateLimit(0.72, 0.72, resetsIn: 7200, overage: false), at: clock.now)
        }
        let report = watches.report(on: watches.watch(tab), for: tab)
        #expect(report.windows.first?.ahead == (provider == .codex ? [90, 95] : [90, 95, 100]))
        #expect(report.fullUsage == (provider == .codex ? .never : .onlyWithCredits))
    }

    @Test(arguments: [false, true])
    func theCaptionFitsTwoLines(quiet: Bool) {
        func watch(_ percents: KeyValuePairs<String, Int>) -> QuotaWatch { self.watch(percents, quiet: quiet) }
        let captions = [
            QuotaAlertToggle.caption(watch: nil, creditsAreOn: true),
            QuotaAlertToggle.caption(watch: nil, windows: ["5h", "7d", "Fable 7d"].map(window), creditsAreOn: true),
            QuotaAlertToggle.caption(
                watch: nil, windows: ["Gemini 5h", "Gemini 7d", "Claude 5h", "Claude 7d"].map(window), creditsAreOn: true
            ),
            QuotaAlertToggle.caption(watch: watch(["Gemini 5h": 92, "Gemini 7d": 75]), creditsAreOn: true),
            QuotaAlertToggle.caption(watch: watch([:]), creditsAreOn: true),
            QuotaAlertToggle.caption(watch: watch(["5h": 92, "7d": 10]), creditsAreOn: true),
            QuotaAlertToggle.caption(watch: watch(["5h": 96, "7d": 10, "Fable 7d": 75]), creditsAreOn: true),
            QuotaAlertToggle.caption(
                watch: watch(["Gemini 5h": 92, "Gemini 7d": 75, "Claude 5h": 10, "Claude 7d": 96]), creditsAreOn: true
            )
        ]
        let font = Typography(bodySize: CGFloat(AppSettings.defaultChatFontSize)).caption.font
        func height(_ text: String) -> CGFloat {
            NSHostingController(
                rootView: Text(text).font(font).frame(width: QuotaAlertToggle.captionWidth, alignment: .leading)
            ).sizeThatFits(in: CGSize(width: QuotaAlertToggle.captionWidth, height: 1000)).height
        }
        #expect(height("One\nTwo\nThree") > height("One\nTwo"))
        for caption in captions {
            #expect(height(caption) <= height("One\nTwo"), "\(caption)")
        }
    }

    // MARK: - Injected readings

#if DEBUG
    private func inject(_ params: InjectUsageParams) throws -> InjectUsageResult {
        let suite = "QuotaWatchCoordinatorTests-\(UUID().uuidString)"
        let defaults = try #require(ScratchDefaults.make(suiteName: suite))
        defer { ScratchDefaults.remove(suite) }
        let settings = AppSettings(defaults: defaults, domainName: suite)
        let poller = ClaudeUsagePoller(store: sources.claude, settings: settings, fetch: { _ in .failed })
        poller.isSuspended = true
        clock.now += 1
        return try UsageInjection.apply(
            params, store: sources.claude, settings: settings,
            poller: poller, codex: sources.codex, antigravity: sources.antigravity, now: clock.now
        )
    }

    /// The text a tab's next message would carry.
    private func heldAlerts(for tab: TaskTab) -> String {
        let taskID = tab.task?.id ?? UUID()
        let preamble: (() -> HostMessage?)?
        switch tab.provider {
        case .claudeCode:
            let session = HeadlessSession(tabID: tab.id, taskID: taskID)
            delivery.attach(to: session, task: tab.task!, tab: tab)
            preamble = session.userMessagePreamble
        case .codex:
            let session = CodexSession(tabID: tab.id, taskID: taskID)
            delivery.attach(to: session, tab: tab)
            preamble = session.userMessagePreamble
        case .antigravity:
            let session = AntigravitySession(tabID: tab.id, taskID: taskID)
            delivery.attach(to: session, tab: tab)
            preamble = session.userMessagePreamble
        }
        return preamble?()?.wire.plainText ?? ""
    }

    @Test(arguments: AgentProviderKind.allCases)
    func injectedReadingsDriveEveryProvidersWatch(provider: AgentProviderKind) async throws {
        let tab = try tab(provider)
        defer { delivery.tabForgotten(tab.id) }
        let name = provider.rawValue
        _ = try inject(.init(provider: name, fiveHour: 0.5, fiveHourResetsInHours: 2, sevenDay: 0.2))
        watches.watch(tab, isQuiet: true)

        let result = try inject(.init(provider: name, fiveHour: 0.92, fiveHourResetsInHours: 2))
        await watches.delivering?.value
        #expect(result.fiveHour == 0.92)
        #expect(result.sevenDay == 0.2)
        let text = heldAlerts(for: tab)
        #expect(text.contains("5h quota at 92%"))
        #expect(text.contains("its \(provider.quotaName) quota"))

        _ = try inject(.init(provider: name, fiveHour: 0, fiveHourResetsInHours: 5))
        #expect(!watches.isWatching(tab))
    }

    @Test(arguments: AgentProviderKind.allCases)
    func endingAnInjectionAlertsNoOne(provider: AgentProviderKind) async throws {
        let tab = try tab(provider)
        defer { delivery.tabForgotten(tab.id) }
        await use(0.85, sevenDay: 0.85)
        sources.codex.record(.object(["rateLimits": .object([
            "limitId": .string("codex"),
            "primary": .object(["usedPercent": .number(85), "windowDurationMins": .number(300)])
        ])]), at: clock.now)
        _ = try inject(.init(provider: provider.rawValue, fiveHour: 0.1, fiveHourResetsInHours: 2))
        watches.watch(tab, isQuiet: true)

        _ = try inject(.init())
        #expect(watches.delivering == nil)
        #expect(watches.isWatching(tab))
        #expect(heldAlerts(for: tab).isEmpty)
        #expect(sources.readings(for: tab).first?.percent == (provider == .antigravity ? nil : 85))
    }

    @Test func aRealReadingUnderAnInjectionAlertsNoOne() async throws {
        let tab = try tab()
        _ = try inject(.init(fiveHour: 0.1, fiveHourResetsInHours: 2))
        watches.watch(tab, isQuiet: true)
        await use(0.99, sevenDay: 0.99)
        #expect(watches.delivering == nil)
    }

    @Test func onlyWindowsCanBeInjectedForTheOtherProviders() {
        #expect(throws: ControlError.self) { try InjectUsageParams(provider: "codex", fable: 0.5).validate() }
        #expect(throws: ControlError.self) { try InjectUsageParams(provider: "antigravity", limitHit: "none").validate() }
        #expect(throws: ControlError.self) { try InjectUsageParams(provider: "gemini", fiveHour: 0.5).validate() }
        #expect(throws: Never.self) { try InjectUsageParams(provider: "codex", clearWindows: true).validate() }
    }
#endif
}
