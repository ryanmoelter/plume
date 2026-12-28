import Foundation
import SwiftData
import Testing
@testable import Plume

private func json(_ text: String) -> JSONValue {
    try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
}

/// The Codex tools for `plume agent` and `plume quota watch` answer as the
/// commands do, for the tab they were called from. Only a message can wait for
/// the user, depending on the sender's settings and the recipient's mode.
@MainActor
struct CodexAgentToolsTests {
    private let context: ModelContext
    private let coordinator = ChildSessionCoordinator(scheduleCheck: { _, _ in {} })
    private let handler = CLICommandHandler()

    init() throws {
        context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
        handler.modelContext = context
        handler.agentCoordinator = coordinator
        handler.quotaWatches = QuotaWatchCoordinator()
    }

    private final class Lines { var all: [String] = [] }

    /// An open agent tab in a task of its own, its session writing to `lines`.
    private func agent(_ name: String, provider: AgentProviderKind = .claudeCode, lines: Lines = Lines()) throws -> TaskTab {
        let task = TaskStore.createTask(in: context, title: "Task of \(name)", siblings: [])
        let tab = try #require(task.tabs.first)
        tab.title = name
        tab.provider = provider
        tab.transport = .headless
        try context.save()
        if provider == .claudeCode {
            let session = try #require(AgentSessionManager.shared.session(for: tab.id, taskID: task.id) as? HeadlessSession)
            session.debugLineSink = { lines.all.append($0) }
            coordinator.attach(to: session, task: task, tab: tab)
        }
        return tab
    }

    private func forget(_ tabs: TaskTab...) {
        for tab in tabs {
            _ = AgentSessionManager.shared.detachSession(for: tab.id)
            coordinator.tabForgotten(tab.id)
            if let task = tab.task { StatusEngine.shared.forget(tabID: tab.id, taskID: task.id) }
        }
    }

    private func tools(_ tab: TaskTab) -> CodexAgentTools { CodexAgentTools(tab: tab, handler: handler) }

    private func refusal(_ result: Result<CodexAgentTools.Call, CodexAgentTools.Refusal>) -> String? {
        if case .failure(let refusal) = result { refusal.message } else { nil }
    }

    // MARK: - Definitions

    @Test func aTabGetsAllFourAndASubagentOnlyWhatItsCommandsAllow() throws {
        let tab = try agent("Cody", provider: .codex)
        defer { forget(tab) }
        #expect(tools(tab).definitions.compactMap { $0["name"]?.stringValue } == [
            "plume_list_agents", "plume_message_agent", "plume_watch_quota", "plume_unwatch_quota"
        ])
        let message = try #require(tools(tab).definitions.first { $0["name"] == .string("plume_message_agent") })
        #expect(message["inputSchema"]?["required"] == .array([.string("to"), .string("text")]))

        let subagent = PlumeSubagentStore.shared.add(to: tab, provider: .codex)
        defer { PlumeSubagentStore.shared.forget(subagent) }
        #expect(tools(subagent).definitions.compactMap { $0["name"]?.stringValue } == ["plume_list_agents", "plume_message_agent"])
        for tool in [CodexAgentTool.watchQuota, .unwatchQuota] {
            #expect(refusal(tools(subagent).parse(tool, nil)) == QuotaWatchCommand.subagentRefusal)
        }
    }

    @Test func noOtherProviderGetsThem() {
        #expect(!PlumeMCPTool.allCases.contains { CodexAgentTool(rawValue: $0.codexName) != nil })
    }

    // MARK: - Arguments

    @Test func argumentsParseAsTheCommandsDo() throws {
        let tab = try agent("Cody", provider: .codex)
        defer { forget(tab) }
        let tools = tools(tab)
        #expect(tools.parse(.listAgents, nil) == .success(.list))
        #expect(tools.parse(.messageAgent, json(#"{"to": " Ben ", "text": "\nHi\n"}"#)) == .success(.message(to: "Ben", text: "Hi", quiet: false)))
        #expect(tools.parse(.messageAgent, json(#"{"to": "Ben", "text": "Hi", "quiet": true}"#)) == .success(.message(to: "Ben", text: "Hi", quiet: true)))
        #expect(tools.parse(.watchQuota, json(#"{}"#)) == .success(.watchQuota(thresholds: nil, quiet: false)))
        #expect(tools.parse(.watchQuota, json(#"{"at": null}"#)) == .success(.watchQuota(thresholds: nil, quiet: false)))
        #expect(tools.parse(.watchQuota, json(#"{"at": [90, 70, 90], "quiet": true}"#)) == .success(.watchQuota(thresholds: [70, 90], quiet: true)))
        #expect(tools.parse(.unwatchQuota, json(#"{}"#)) == .success(.unwatchQuota))
    }

    @Test(arguments: [
        (CodexAgentTool.messageAgent, #"{"text": "Hi"}"#, "an agent's name or id is required"),
        (.messageAgent, #"{"to": "  ", "text": "Hi"}"#, "an agent's name or id is required"),
        (.messageAgent, #"{"to": "Ben"}"#, "a message is required"),
        (.messageAgent, #"{"to": "Ben", "text": " \n"}"#, "a message is required"),
        (.messageAgent, #"{"to": "Ben", "text": "Hi", "quiet": "yes"}"#, "quiet takes true or false"),
        (.messageAgent, #"{"to": "Ben", "text": "Hi", "from": "Ana"}"#, "unexpected argument 'from'"),
        (.watchQuota, #"{"at": []}"#, "at takes percentages"),
        (.watchQuota, #"{"at": [0]}"#, "at takes percentages"),
        (.watchQuota, #"{"at": [70, 101]}"#, "at takes percentages"),
        (.watchQuota, #"{"at": [1e30]}"#, "at takes percentages"),
        (.watchQuota, #"{"at": [70.5]}"#, "at takes percentages"),
        (.watchQuota, #"{"at": "70"}"#, "at takes percentages"),
        (.listAgents, #"{"json": true}"#, "unexpected argument 'json'"),
    ])
    func badArgumentsAreRefused(tool: CodexAgentTool, arguments: String, expected: String) throws {
        let tab = try agent("Cody", provider: .codex)
        defer { forget(tab) }
        #expect(refusal(tools(tab).parse(tool, json(arguments)))?.contains(expected) == true)
    }

    // MARK: - Answers

    @Test func theListMarksTheCaller() throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        defer { forget(cody, ben) }
        let result = tools(cody).run(.list)
        #expect(!result.isError)
        #expect(result.text == AgentListText.text(try #require(handler.listAgents(.init(tabID: cody.id)).agents)))
        #expect(result.text.contains("* \(cody.id.uuidString)"))
        #expect(result.text.contains("  \(ben.id.uuidString)"))
    }

    @Test func aMessageArrivesMarkedAsTheCommandMarksIt() throws {
        let (toolLines, commandLines) = (Lines(), Lines())
        let cody = try agent("Cody", provider: .codex)
        let (ben, dan) = (try agent("Ben", lines: toolLines), try agent("Dan", lines: commandLines))
        defer { forget(cody, ben, dan) }
        dan.permissionMode = .manual

        let sent = tools(cody).run(.message(to: "ben", text: "Schema is final", quiet: false))
        #expect(sent == .success("Sent to \"Ben\" (\(ben.id.uuidString))."))
        let secret = CLITabSecret.secret(for: cody.id, holder: .tab)
        #expect(handler.messageAgent(.init(tabID: cody.id, to: "Dan", text: "Schema is final", quiet: false, secret: secret)).ok)

        func content(_ lines: Lines) throws -> JSONValue {
            let line = try #require(lines.all.first { $0.contains("Schema is final") })
            return try #require(try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))["message"]?["content"])
        }
        #expect(try content(toolLines) == content(commandLines))
        #expect(toolLines.all.contains { $0.contains("Cody") && $0.contains(cody.id.uuidString) })
    }

    @Test func aQuietMessageIsHeldAndSaysWhy() throws {
        let lines = Lines()
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben", lines: lines))
        defer { forget(cody, ben) }
        let result = tools(cody).run(.message(to: "Ben", text: "Later", quiet: true))
        #expect(!result.isError)
        #expect(result.text.hasPrefix("Held for \"Ben\""))
        #expect(result.text.contains("because you sent it with quiet;"))
        #expect(!lines.all.contains { $0.contains("Later") })
    }

    @Test func refusalsNameTheToolAndNotTheCommand() throws {
        let cody = try agent("Cody", provider: .codex)
        let (one, two, terminal) = (try agent("Twin"), try agent("Twin"), try agent("TUI"))
        terminal.transport = .terminal
        defer { forget(cody, one, two, terminal) }
        func refused(_ to: String) -> String {
            let result = tools(cody).run(.message(to: to, text: "Hi", quiet: false))
            #expect(result.isError)
            #expect(!result.text.contains("plume agent"))
            return result.text
        }
        #expect(refused("Zed").contains("call plume_list_agents"))
        #expect(refused("Twin").contains(one.id.uuidString))
        #expect(refused("cody").contains("can't message itself"))
        #expect(refused("TUI").contains("it runs in a terminal"))
        #expect(handler.messageAgent(.init(tabID: cody.id, to: "Zed", text: "Hi", quiet: false)).error?.contains("run 'plume agent list'") == true)
    }

    @Test func aSubagentsMessageIsFromTheAgentThatStartedIt() throws {
        let lines = Lines()
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben", lines: lines))
        let subagent = PlumeSubagentStore.shared.add(to: cody, provider: .codex)
        defer { PlumeSubagentStore.shared.forget(subagent); forget(cody, ben) }
        #expect(!tools(subagent).run(.message(to: "Ben", text: "Schema is final", quiet: false)).isError)
        #expect(lines.all.contains { $0.contains("Schema is final") && $0.contains(cody.id.uuidString) })
        #expect(!lines.all.contains { $0.contains(subagent.id.uuidString) })
        #expect(tools(subagent).run(.message(to: "Cody", text: "Hi", quiet: false)).text.contains("can't message itself"))
    }

    @Test func watchingAndUnwatchingAnswerAsTheCommandDoes() throws {
        let cody = try agent("Cody", provider: .codex)
        defer { forget(cody) }
        let watched = tools(cody).run(.watchQuota(thresholds: [80], quiet: true))
        #expect(watched.text.hasPrefix("Watching the Codex quota for this tab."))
        #expect(watched.text.contains("Quiet:"))
        #expect(handler.quotaWatches.watches[cody.id]?.thresholds == [80])
        #expect(tools(cody).run(.unwatchQuota) == .success("Stopped watching the quota for this tab."))
        #expect(tools(cody).run(.unwatchQuota) == .success("This tab wasn't watching the quota."))
    }

    @Test func aClosedTabIsRefused() throws {
        let cody = try agent("Cody", provider: .codex)
        defer { forget(cody) }
        cody.task?.isArchived = true
        #expect(tools(cody).run(.list) == .failure("This session's tab is closed."))
    }

    // MARK: - Permission

    private typealias Settings = CodexAgentTools.CallerSettings

    nonisolated private static let onRequest = #""on-request""#
    nonisolated private static let never = #""never""#
    nonisolated private static let untrusted = #""untrusted""#
    nonisolated private static let mayAsk = #"{"granular":{"sandbox_approval":true}}"#
    nonisolated private static let mayNotAsk = #"{"granular":{"sandbox_approval":false}}"#

    private func settings(
        _ profile: String?, _ policy: String? = onRequest, reviewer: String? = "auto_review", isPlanning: Bool = false
    ) -> Settings {
        .init(profile: profile, approvalPolicy: policy.map(json), approvalsReviewer: reviewer, isPlanning: isPlanning)
    }

    @Test(arguments: [
        (":danger-full-access" as String?, onRequest as String?, "user" as String?, false, CodexAgentTools.Gate.allow),
        (":danger-full-access", never, "user", false, .allow),
        (":danger-full-access", mayNotAsk, "user", false, .allow),
        (":danger-full-access", onRequest, "auto_review", true, .allow),
        (":danger-full-access", untrusted, "auto_review", false, .ask),
        (":danger-full-access", nil, "auto_review", false, .ask),
        (":workspace", onRequest, "auto_review", false, .allowToLimitedAgent),
        (":workspace", mayAsk, "auto_review", false, .allowToLimitedAgent),
        (":workspace", onRequest, "auto_review", true, .ask),
        (":workspace", onRequest, "user", false, .ask),
        (":workspace", onRequest, nil, false, .ask),
        (":workspace", onRequest, "someone_new", false, .ask),
        (":workspace", untrusted, "auto_review", false, .ask),
        (":workspace", nil, "auto_review", false, .ask),
        (":workspace", #"{"granular":{}}"#, "auto_review", false, .ask),
        (":workspace", mayNotAsk, "auto_review", false, .refuse),
        (":workspace", never, "auto_review", false, .refuse),
        (":read-only", onRequest, "auto_review", false, .ask),
        (":read-only", untrusted, "auto_review", false, .ask),
        (":read-only", never, "auto_review", false, .refuse),
        ("custom", onRequest, "auto_review", false, .ask),
        ("custom", never, "auto_review", false, .refuse),
        (nil, onRequest, "auto_review", false, .ask),
    ])
    func aMessageNeedsWhatTheSettingsSay(
        profile: String?, policy: String?, reviewer: String?, isPlanning: Bool, expected: CodexAgentTools.Gate
    ) {
        let settings = settings(profile, policy, reviewer: reviewer, isPlanning: isPlanning)
        #expect(CodexAgentTools.messageGate(running: settings, selected: settings) == expected)
    }

    @Test func theStricterOfTheRunningAndSelectedSettingsWins() {
        let (full, workspace) = (settings(":danger-full-access"), settings(":workspace"))
        let pairs: [(Settings, Settings, CodexAgentTools.Gate)] = [
            (full, workspace, .allowToLimitedAgent),
            (workspace, settings(":read-only"), .ask),
            (workspace, settings(":workspace", isPlanning: true), .ask),
            (workspace, settings(":workspace", reviewer: "user"), .ask),
            (workspace, settings(":workspace", Self.never), .refuse),
            (full, settings(":workspace", Self.never), .refuse),
        ]
        for (one, other, expected) in pairs {
            #expect(CodexAgentTools.messageGate(running: one, selected: other) == expected)
            #expect(CodexAgentTools.messageGate(running: other, selected: one) == expected)
        }
        for selected in [full, workspace] {
            #expect(CodexAgentTools.messageGate(running: nil, selected: selected) == .ask)
        }
        #expect(CodexAgentTools.messageGate(running: nil, selected: settings(":danger-full-access", Self.never)) == .refuse)
    }

    @Test func onlyAMessageEverAsks() throws {
        let cody = try agent("Cody", provider: .codex)
        defer { forget(cody) }
        let strict = settings(":read-only", Self.never, reviewer: "user", isPlanning: true)
        for call in [CodexAgentTools.Call.list, .watchQuota(thresholds: nil, quiet: false), .unwatchQuota] {
            guard case .run(let run) = tools(cody).decide(call, running: nil, selected: strict) else {
                Issue.record("\(call) did not run")
                continue
            }
            #expect(run == call)
        }
    }

    // MARK: - The recipient

    /// What an agent in Workspace, with automatic approval on, gets for a message to `name`.
    private func decide(from sender: TaskTab, to name: String) -> CodexAgentTools.Decision {
        tools(sender).decide(
            .message(to: name, text: "Hi", quiet: false), running: settings(":workspace"), selected: settings(":workspace")
        )
    }

    private func reason(_ decision: CodexAgentTools.Decision) -> String? {
        if case .ask(let approval) = decision { approval.reason } else { nil }
    }

    private func runs(_ decision: CodexAgentTools.Decision, to tab: TaskTab) -> Bool {
        if case .run(let call) = decision { call == .message(to: tab.id.uuidString, text: "Hi", quiet: false) } else { false }
    }

    @Test func aClaudeRecipientIsJudgedByItsLeastRestrictedMode() throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        defer { forget(cody, ben) }
        let session = try #require(AgentSessionManager.shared.existingSession(for: ben.id) as? HeadlessSession)
        let bypass = "Plume asks because “Ben” is in Bypass Permissions, so it can act on this message without asking you."

        for mode in PermissionMode.allCases where mode != .bypassPermissions {
            ben.permissionMode = mode
            #expect(runs(decide(from: cody, to: "ben"), to: ben))
        }
        ben.permissionMode = .bypassPermissions
        #expect(reason(decide(from: cody, to: "Ben")) == bypass)

        ben.permissionMode = .auto
        func report(_ mode: String) throws {
            let line = #"{"type":"system","subtype":"init","session_id":"s1","permissionMode":"\#(mode)"}"#
            session.handle(try #require(StreamJSONDecoder.decode(line: line)))
        }
        try report("auto")
        #expect(runs(decide(from: cody, to: "Ben"), to: ben))
        session.setPermissionMode(.bypassPermissions)
        #expect(session.confirmedPermissionMode == .known(.auto))
        #expect(reason(decide(from: cody, to: "Ben")) == bypass)

        try report("bypassPermissions")
        session.setPermissionMode(.auto)
        #expect(session.permissionMode == .auto)
        #expect(reason(decide(from: cody, to: "Ben")) == bypass)

        try report("dontAsk")
        #expect(reason(decide(from: cody, to: "Ben"))
            == "Plume asks because it can't tell what “Ben” may do without asking you.")
    }

    @Test func anExitedClaudeRecipientIsJudgedByTheModeItRelaunchesIn() throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        defer { forget(cody, ben) }
        _ = AgentSessionManager.shared.detachSession(for: ben.id)
        ben.permissionMode = .auto
        #expect(RecipientAccess(of: ben) == .limited)
        ben.permissionMode = nil
        ben.task?.permissionMode = .bypassPermissions
        #expect(RecipientAccess(of: ben) == .unrestricted)
    }

    @Test func aCodexRecipientIsJudgedByItsLeastRestrictedProfile() async throws {
        let (cody, dan) = (try agent("Cody", provider: .codex), try agent("Dan", provider: .codex))
        defer { forget(cody, dan) }
        for (profile, access) in [
            (":workspace", RecipientAccess.limited), (":read-only", .limited), (":danger-full-access", .unrestricted), ("custom", .unknown)
        ] {
            dan.permissionModeRaw = profile
            #expect(RecipientAccess(of: dan) == access)
        }
        dan.permissionModeRaw = ":workspace"

        let server = Server(approvalPolicy: "on-request")
        let session = CodexSession(tabID: dan.id, taskID: try #require(dan.task?.id), client: server.client)
        AgentSessionManager.shared.debugHold(session)
        defer { session.stop() }
        try await start(session, on: server, profile: .codexDangerFullAccess)
        session.setPermissionProfile(.codexWorkspace)
        #expect(RecipientAccess(of: dan) == .unrestricted)
        server.client.receive(#"{"method":"turn/completed","params":{"threadId":"thread","turn":{"id":"turn","status":"completed"}}}"#)
        #expect(RecipientAccess(of: dan) == .limited)
        session.setPermissionProfile(.codexDangerFullAccess)
        #expect(RecipientAccess(of: dan) == .unrestricted)
    }

    @Test func theCardSaysWhyItAsksAboutTheRecipient() throws {
        let (cody, dan, ana) = (
            try agent("Cody", provider: .codex), try agent("Dan", provider: .codex), try agent("Ana", provider: .antigravity)
        )
        defer { forget(cody, dan, ana) }
        for tab in [dan, ana] { tab.agentSessionID = "resumable" }
        dan.permissionModeRaw = ":danger-full-access"
        #expect(reason(decide(from: cody, to: "Dan"))
            == "Plume asks because “Dan” is in Full Access, so it can act on this message without asking you.")
        #expect(reason(decide(from: cody, to: "Ana"))
            == "Plume asks because it can't tell what “Ana” may do without asking you.")
    }

    @Test func anUnrecognizedClaudeModeCountsAsUnknown() {
        #expect(RecipientAccess(claudeMode: nil) == .unknown)
        #expect(RecipientAccess.leastRestricted([.limited, .unknown]) == .unknown)
        #expect(RecipientAccess.leastRestricted([.unknown, .unrestricted]) == .unrestricted)
        #expect(RecipientAccess.leastRestricted([]) == .unknown)
    }

    /// Read Only asks about every message that can be sent.
    @Test(arguments: [":workspace", ":read-only"])
    func aMessageThatCanReachNobodyIsRefusedWithoutACard(profile: String) throws {
        let lines = Lines()
        let (cody, terminal) = (try agent("Cody", provider: .codex), try agent("TUI", lines: lines))
        let twins = (try agent("Twin", lines: lines), try agent("Twin", lines: lines))
        defer { forget(cody, terminal, twins.0, twins.1) }
        terminal.transport = .terminal
        cody.permissionMode = .bypassPermissions
        terminal.permissionMode = .bypassPermissions
        for (name, refusal) in [
            ("Zed", "no open agent is called \"Zed\""), (UUID().uuidString, "no open agent"),
            ("TUI", "it runs in a terminal"), ("Twin", "2 agents are called \"Twin\""), ("Cody", "")
        ] {
            let call = CodexAgentTools.Call.message(to: name, text: "Hi", quiet: false)
            guard case .run(let run) = tools(cody).decide(call, running: settings(profile), selected: settings(profile)) else {
                Issue.record("\(name) asked")
                continue
            }
            let result = tools(cody).run(run)
            #expect(result.isError)
            #expect(refusal.isEmpty || result.text.contains(refusal))
        }
        #expect(!lines.all.contains { $0.contains("Hi") })
    }

    @Test func aPolicyThatNeverAsksRefusesBeforeLookingForTheRecipient() throws {
        let cody = try agent("Cody", provider: .codex)
        defer { forget(cody) }
        let never = settings(":workspace", Self.never)
        guard case .refuse(let reason) = tools(cody).decide(.message(to: "Zed", text: "Hi", quiet: false), running: never, selected: never)
        else {
            Issue.record("Not refused")
            return
        }
        #expect(reason.contains("approval policy"))
    }

    @Test func aPlumeSubagentFollowsTheSameRules() throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        let subagent = PlumeSubagentStore.shared.add(to: cody, provider: .codex)
        defer { PlumeSubagentStore.shared.forget(subagent); forget(cody, ben) }
        #expect(runs(decide(from: subagent, to: "Ben"), to: ben))
        ben.permissionMode = .bypassPermissions
        #expect(reason(decide(from: subagent, to: "Ben")) != nil)
    }

    private func asked(_ tools: CodexAgentTools, to name: String, quiet: Bool = false) -> CodexAgentTools.Approval? {
        let decision = tools.decide(.message(to: name, text: "Hi", quiet: quiet), running: nil, selected: settings(":read-only"))
        return if case .ask(let approval) = decision { approval } else { nil }
    }

    @Test func theApprovalNamesTheRecipientAndKeepsIt() throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        defer { forget(cody, ben) }
        let approval = try #require(asked(tools(cody), to: "ben", quiet: true))
        #expect(approval.reason == nil)
        #expect(approval.description == "To “Ben”, in the task “Task of Ben”")
        #expect(approval.call == .message(to: ben.id.uuidString, text: "Hi", quiet: true))
    }

    @Test func theCardShowsTheWholeMessageAndNoSecondRecipient() throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        defer { forget(cody, ben) }
        #expect(try #require(asked(tools(cody), to: "ben")).details == ["Message": .string("Hi")])
        #expect(try #require(asked(tools(cody), to: "ben", quiet: true)).details == ["Message": .string("Hi"), "Quiet": .bool(true)])
    }

    /// The recipient closed while the card waited, and another agent took its ID as a name.
    @Test func anIDNeverMatchesAName() throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        defer { forget(cody, ben) }
        let id = UUID().uuidString
        ben.title = id
        #expect(tools(cody).run(.message(to: id, text: "Hi", quiet: false)).isError)
    }

    // MARK: - Through the session

    @MainActor private final class Server {
        var client: CodexAppServerClient!
        var responses: [JSONValue] = []
        var threadParameters: [JSONValue] = []
        /// The turn each `turn/start` is answered with, or nil to hold the answer.
        var startedTurn: String? = "turn"
        private var heldTurnStarts: [JSONValue] = []
        /// Appended to the thread of a `thread/resume` answer.
        var resumedState = ""

        init(approvalPolicy: String, reviewer: String = "user") {
            client = CodexAppServerClient { [weak self] line in
                guard let self, let value = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)) else { return false }
                guard let method = value["method"]?.stringValue else { responses.append(value); return true }
                guard let id = value["id"] else { return true }
                let result: JSONValue
                switch method {
                case "initialize": result = .object([:])
                case "thread/start", "thread/resume":
                    threadParameters.append(value["params"] ?? .null)
                    result = json(#"{"thread":{"id":"thread"\#(resumedState)},"approvalPolicy":"\#(approvalPolicy)","approvalsReviewer":"\#(reviewer)"}"#)
                case "turn/start":
                    heldTurnStarts.append(id)
                    if let startedTurn { answerTurnStart(startedTurn) }
                    return true
                case "permissionProfile/list":
                    result = json(#"{"data":[{"id":":read-only","allowed":true},{"id":":workspace","allowed":true},{"id":":danger-full-access","allowed":true}]}"#)
                default: result = json(#"{"data":[]}"#)
                }
                let data = try! JSONEncoder().encode(JSONValue.object(["id": id, "result": result]))
                client.receive(String(decoding: data, as: UTF8.self))
                return true
            }
        }

        var isHoldingATurnStart: Bool { !heldTurnStarts.isEmpty }

        func answerTurnStart(_ turn: String) {
            answerTurnStart(with: #""result":{"turn":{"id":"\#(turn)"}}"#)
        }

        func refuseTurnStart() {
            answerTurnStart(with: #""error":{"code":-32603,"message":"refused"}"#)
        }

        private func answerTurnStart(with answer: String) {
            guard case .number(let id)? = heldTurnStarts.popLast() else { return }
            client.receive("{\"id\":\(Int(id)),\(answer)}")
        }

        func turn(_ event: String, _ turn: String, status: String = "completed") {
            client.receive(#"{"method":"turn/\#(event)","params":{"threadId":"thread","turn":{"id":"\#(turn)","status":"\#(status)"}}}"#)
        }

        func fail(_ turn: String) {
            client.receive(#"{"method":"error","params":{"threadId":"thread","turnId":"\#(turn)","willRetry":false,"error":{"message":"failed"}}}"#)
        }

        func call(_ id: Int, _ tool: String, _ arguments: String, thread: String = "thread", turn: String = "turn") {
            client.receive(#"{"id":\#(id),"method":"item/tool/call","params":{"threadId":"\#(thread)","turnId":"\#(turn)","callId":"call-\#(id)","tool":"\#(tool)","arguments":\#(arguments)}}"#)
        }

        func reply(_ id: Int) -> JSONValue? { responses.first { $0["id"] == .number(Double(id)) } }
    }

    /// Lets the session take an answer the server has already given.
    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<2000 where !condition() { await Task.yield() }
    }

    private func start(_ tab: TaskTab, on server: Server, profile: AgentPermissionPreset, resuming thread: String? = nil) async throws -> CodexSession {
        let session = CodexSession(tabID: tab.id, taskID: try #require(tab.task?.id), client: server.client)
        session.agentTools = tools(tab)
        try await start(session, on: server, profile: profile, resuming: thread)
        return session
    }

    private func start(_ session: CodexSession, on server: Server, profile: AgentPermissionPreset, resuming thread: String? = nil) async throws {
        session.start(
            workingDirectory: nil, resumeThreadID: thread, model: nil, permissionProfile: profile.id, environment: [:]
        )
        session.submit(text: "Go")
        await waitFor { session.isWorking && session.sessionID == "thread" }
        guard let turn = server.startedTurn else { return }
        server.turn("started", turn)
        await waitFor { !session.permissionProfilesInUse.contains(nil) }
    }

    /// Whether a message sent from `turn` reaches Ben without a card.
    private func sendsAtOnce(_ id: Int, from turn: String, on server: Server, _ session: CodexSession) -> Bool {
        let cards = session.pendingPermissions.count
        server.call(id, "plume_message_agent", #"{"to":"Ben","text":"Hi"}"#, turn: turn)
        guard server.reply(id) == nil else { return server.reply(id)?["result"]?["success"] == .bool(true) }
        #expect(session.pendingPermissions.count == cards + 1)
        return false
    }

    /// Cody's session with automatic approval on. `resuming` is the state of a
    /// resumed thread, which starts no turn.
    private func withCody(
        policy: String = "on-request", profile: AgentPermissionPreset = .codexWorkspace, startedTurn: String? = "turn",
        resuming state: String? = nil, _ body: (CodexSession, Server) async throws -> Void
    ) async throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        defer { forget(cody, ben) }
        let server = Server(approvalPolicy: policy, reviewer: "auto_review")
        server.startedTurn = startedTurn
        server.resumedState = state ?? ""
        let session = CodexSession(tabID: cody.id, taskID: try #require(cody.task?.id), client: server.client)
        session.agentTools = tools(cody)
        defer { session.stop() }
        if state != nil {
            session.start(
                workingDirectory: nil, resumeThreadID: "thread", model: nil, permissionProfile: profile.id, environment: [:]
            )
            await waitFor { session.sessionID == "thread" && !session.isLoadingHistory }
        } else {
            try await start(session, on: server, profile: profile)
        }
        try await body(session, server)
    }

    /// Its messages wake an agent that never asks only while it never asks either.
    @Test(arguments: [("on-request", true), ("never", true), ("untrusted", false), ("someone_new", false)])
    func aFullAccessAgentThatStillAsksIsNotUnrestricted(policy: String, isUnrestricted: Bool) async throws {
        try await withCody(policy: policy, profile: .codexDangerFullAccess) { session, server in
            AgentSessionManager.shared.debugHold(session)
            let cody = try #require(TaskStore.openTab(session.tabID, in: context))
            cody.permissionModeRaw = AgentPermissionPreset.codexDangerFullAccess.id
            #expect(session.isWorking)
            #expect(RecipientAccess.isSurelyUnrestricted(cody) == isUnrestricted)
            server.turn("completed", "turn")
            await waitFor { !session.isWorking }
            #expect(RecipientAccess.isSurelyUnrestricted(cody) == isUnrestricted)
            #expect(RecipientAccess(of: cody) == .unrestricted)
        }
    }

    /// The line a start's card shows, for a child in `mode`.
    @Test(arguments: [
        ("on-request", AgentPermissionPreset.codexDangerFullAccess, PermissionMode.bypassPermissions, false),
        ("untrusted", .codexDangerFullAccess, .acceptEdits, true), ("someone_new", .codexDangerFullAccess, .acceptEdits, true),
        ("untrusted", .codexWorkspace, .acceptEdits, true), ("someone_new", .codexWorkspace, .acceptEdits, true), ("on-request", .codexWorkspace, .acceptEdits, false)
    ])
    func aCodexParentThatStillAsksCountsAsAsking(
        policy: String, profile: AgentPermissionPreset, child mode: PermissionMode, asks: Bool
    ) async throws {
        try await withCody(policy: policy, profile: profile) { session, _ in
            AgentSessionManager.shared.debugHold(session)
            let cody = try #require(TaskStore.openTab(session.tabID, in: context))
            ChildSessionCoordinator.shared.attach(to: session, tab: cody)
            let reason = session.childSessionTools?.startTerms([
                "title": .string("t"), "prompt": .string("p"), "initiation": .string("user_asked"),
                "permission_mode": .string(mode.token)
            ])?.reason
            #expect((reason != nil) == asks)
        }
    }

    /// Codex shows its card before the call runs, so a call whose card no
    /// longer holds is refused, and the agent told to ask again.
    @Test func allowingAStartWhoseCardIsOutOfDateStartsNothing() async throws {
        try await withCody(policy: "on-request", profile: .codexWorkspace) { session, server in
            AgentSessionManager.shared.debugHold(session)
            let cody = try #require(TaskStore.openTab(session.tabID, in: context))
            ChildSessionCoordinator.shared.attach(to: session, tab: cody)
            server.call(1, "plume_start_session", #"{"title":"t","prompt":"p","initiation":"user_asked","permission_mode":"acceptEdits"}"#)
            let permission = try #require(session.pendingPermissions.first)
            #expect(permission.decisionReason == nil)
            server.client.receive(#"{"method":"thread/settings/updated","params":{"threadId":"thread","threadSettings":{"approvalPolicy":"untrusted"}}}"#)

            session.resolve(permission, with: .allow(updatedInput: [:]))
            await waitFor { server.reply(1) != nil }

            #expect(server.reply(1)?["result"] == CodexPresenceTool.result(ChildSessionFormats.startApprovalOutdated, success: false))
            #expect(cody.task?.liveTabs.count == 1)
        }
    }

    @Test(arguments: [CodexCollaborationMode.default, .plan])
    func aWorkspaceAgentsMessageWaitsForTheUser(mode: CodexCollaborationMode) async throws {
        let lines = Lines()
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben", lines: lines))
        let server = Server(approvalPolicy: "on-request")
        let session = try await start(cody, on: server, profile: .codexWorkspace)
        defer { session.stop(); forget(cody, ben) }
        session.setCollaborationMode(mode)
        #expect(server.threadParameters.first?["approvalPolicy"] == nil)
        #expect(server.threadParameters.first?["dynamicTools"]?.arrayValue?.count == 5)

        server.call(1, "plume_message_agent", #"{"to":"Ben","text":"Declined text"}"#)
        let declined = try #require(session.pendingPermissions.first)
        #expect(declined.displayName == "Message another agent")
        #expect(declined.toolUseID == "turn#call-1")
        #expect(declined.description == "To “Ben”, in the task “Task of Ben”")
        #expect(declined.input == ["Message": .string("Declined text")])
        session.resolve(declined, with: .deny(message: PlanResolution.denialMessage(reason: " Ask Dan instead ")))
        #expect(server.reply(1)?["result"] == CodexPresenceTool.result(
            "The user declined to send this message. The user's reason: Ask Dan instead", success: false
        ))

        server.call(2, "plume_message_agent", #"{"to":"Ben","text":"Allowed text"}"#)
        #expect(server.reply(2) == nil)
        session.resolve(try #require(session.pendingPermissions.first), with: .allow(updatedInput: [:]))
        await waitFor { server.reply(2) != nil }
        #expect(server.reply(2)?["result"]?["success"] == .bool(true))
        #expect(lines.all.contains { $0.contains("Allowed text") })
        #expect(!lines.all.contains { $0.contains("Declined text") })

        server.call(4, "plume_message_agent", #"{"to":"Nobody","text":"Hi"}"#)
        #expect(server.reply(4)?["result"]?["success"] == .bool(false))
        #expect(session.pendingPermissions.isEmpty)

        server.call(3, "plume_message_agent", #"{"to":"Ben","text":"From a native subagent"}"#, thread: "other")
        #expect(server.reply(3)?["result"] == nil)
        #expect(session.pendingPermissions.isEmpty)
    }

    @Test func aDeniedMessageWithoutAReasonSaysOnlyThat() async throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        let server = Server(approvalPolicy: "on-request")
        let session = try await start(cody, on: server, profile: .codexWorkspace)
        defer { session.stop(); forget(cody, ben) }
        server.call(1, "plume_message_agent", #"{"to":"Ben","text":"Hi"}"#)
        session.resolve(try #require(session.pendingPermissions.first), with: .deny(message: PlanResolution.denialMessage(reason: "")))
        #expect(server.reply(1)?["result"] == CodexPresenceTool.result("The user declined to send this message.", success: false))
    }

    @Test(arguments: [("on-request", AgentPermissionPreset.codexReadOnly), ("never", .codexWorkspace), ("untrusted", .codexReadOnly)])
    func listingAndQuotaAlertsNeverAsk(policy: String, profile: AgentPermissionPreset) async throws {
        let cody = try agent("Cody", provider: .codex)
        let server = Server(approvalPolicy: policy)
        let session = try await start(cody, on: server, profile: profile)
        defer { session.stop(); forget(cody) }
        session.setCollaborationMode(.plan)
        for (id, tool) in [(1, "plume_list_agents"), (2, "plume_watch_quota"), (3, "plume_unwatch_quota")] {
            server.call(id, tool, "{}")
            #expect(server.reply(id)?["result"]?["success"] == .bool(true))
        }
        #expect(session.pendingPermissions.isEmpty)
    }

    @Test func fullAccessSendsAtOnceUntilTheUserLeavesIt() async throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        ben.permissionMode = .bypassPermissions
        let server = Server(approvalPolicy: "on-request")
        let session = try await start(cody, on: server, profile: .codexDangerFullAccess)
        defer { session.stop(); forget(cody, ben) }
        server.call(1, "plume_message_agent", #"{"to":"Ben","text":"Hi"}"#)
        #expect(server.reply(1)?["result"]?["success"] == .bool(true))
        #expect(session.pendingPermissions.isEmpty)

        session.setPermissionProfile(.codexWorkspace)
        server.call(2, "plume_message_agent", #"{"to":"Ben","text":"Hi"}"#)
        #expect(server.reply(2) == nil)
        #expect(session.pendingPermissions.count == 1)
    }

    @Test func automaticApprovalSendsFromWorkspaceUntilASettingChanges() async throws {
        let lines = Lines()
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben", lines: lines))
        let server = Server(approvalPolicy: "on-request", reviewer: "auto_review")
        let session = try await start(cody, on: server, profile: .codexWorkspace)
        defer { session.stop(); forget(cody, ben) }
        #expect(server.threadParameters.first?["approvalsReviewer"] == nil)
        server.call(1, "plume_message_agent", #"{"to":"Ben","text":"First text"}"#)
        // Already answered, so nothing could change between the check and the send.
        #expect(server.reply(1)?["result"]?["success"] == .bool(true))
        #expect(lines.all.contains { $0.contains("First text") })
        #expect(session.pendingPermissions.isEmpty)

        func asks(_ id: Int) throws -> PendingPermission {
            server.call(id, "plume_message_agent", #"{"to":"Ben","text":"Later text"}"#)
            #expect(server.reply(id) == nil)
            let card = try #require(session.pendingPermissions.first)
            session.resolve(card, with: .deny(message: ""))
            return card
        }
        ben.permissionMode = .bypassPermissions
        #expect(try asks(2).decisionReason?.contains("Bypass Permissions") == true)
        ben.permissionMode = .auto

        session.setPermissionProfile(.codexReadOnly)
        #expect(try asks(3).decisionReason == nil)
        session.setPermissionProfile(.codexWorkspace)
        session.setCollaborationMode(.plan)
        #expect(try asks(4).decisionReason == nil)
        session.setCollaborationMode(.default)

        func report(_ settings: String) {
            server.client.receive(#"{"method":"thread/settings/updated","params":{"threadId":"thread","threadSettings":\#(settings)}}"#)
        }
        report(#"{"approvalPolicy":"on-request","approvalsReviewer":"user"}"#)
        _ = try asks(5)
        report("{}")
        _ = try asks(6)
        report(#"{"approvalPolicy":"on-request","approvalsReviewer":"auto_review"}"#)
        server.call(7, "plume_message_agent", #"{"to":"Ben","text":"Second text"}"#)
        #expect(server.reply(7)?["result"]?["success"] == .bool(true))
        #expect(!lines.all.contains { $0.contains("Later text") })
    }

    /// The running turn started with the user as reviewer, so it still asks.
    @Test func turningOnAutomaticApprovalWaitsForTheNextTurn() async throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        let server = Server(approvalPolicy: "on-request")
        let session = try await start(cody, on: server, profile: .codexWorkspace)
        defer { session.stop(); forget(cody, ben) }
        server.client.receive(#"{"method":"thread/settings/updated","params":{"threadId":"thread","threadSettings":{"approvalPolicy":"on-request","approvalsReviewer":"auto_review"}}}"#)
        server.call(1, "plume_message_agent", #"{"to":"Ben","text":"Hi"}"#)
        #expect(server.reply(1) == nil)
        #expect(session.pendingPermissions.count == 1)
    }

    /// Another client starts a turn after an error Codex never completed.
    @Test func aTurnPlumeDidNotStartInheritsNoApprovalFromAFailedOne() async throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        let server = Server(approvalPolicy: "on-request", reviewer: "auto_review")
        let session = try await start(cody, on: server, profile: .codexWorkspace)
        defer { session.stop(); forget(cody, ben) }
        server.client.receive(#"{"method":"error","params":{"threadId":"thread","turnId":"turn","willRetry":false,"error":{"message":"failed"}}}"#)
        server.client.receive(#"{"method":"turn/started","params":{"threadId":"thread","turn":{"id":"another"}}}"#)
        server.call(1, "plume_message_agent", #"{"to":"Ben","text":"Hi"}"#, turn: "another")
        #expect(server.reply(1) == nil)
        #expect(session.pendingPermissions.count == 1)
        #expect(session.permissionProfilesInUse == [AgentPermissionPreset.codexWorkspace.id, nil])
    }

    /// Another agent takes the name while the card waits.
    @Test func aRecipientThatClosesWhileTheCardWaitsGetsNothing() async throws {
        let lines = Lines()
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben", lines: lines))
        let server = Server(approvalPolicy: "on-request")
        let session = try await start(cody, on: server, profile: .codexWorkspace)
        server.call(1, "plume_message_agent", #"{"to":"Ben","text":"Too late"}"#)
        ben.task?.isArchived = true
        let other = try agent("Ben", lines: lines)
        defer { session.stop(); forget(cody, ben, other) }
        session.resolve(try #require(session.pendingPermissions.first), with: .allow(updatedInput: [:]))
        await waitFor { server.reply(1) != nil }
        #expect(server.reply(1)?["result"]?["success"] == .bool(false))
        #expect(!lines.all.contains { $0.contains("Too late") })
    }

    @Test func aPolicyThatNeverAsksRefusesAMessage() async throws {
        let (cody, ben) = (try agent("Cody", provider: .codex), try agent("Ben"))
        let server = Server(approvalPolicy: "never", reviewer: "auto_review")
        let session = try await start(cody, on: server, profile: .codexWorkspace)
        defer { session.stop(); forget(cody, ben) }
        server.call(1, "plume_message_agent", #"{"to":"Ben","text":"Hi"}"#)
        #expect(server.reply(1)?["result"]?["success"] == .bool(false))
        #expect(session.pendingPermissions.isEmpty)
    }

    @Test func aResumedThreadIsOfferedNoTools() async throws {
        let cody = try agent("Cody", provider: .codex)
        let server = Server(approvalPolicy: "on-request")
        let session = try await start(cody, on: server, profile: .codexWorkspace, resuming: "thread")
        defer { session.stop(); forget(cody) }
        #expect(server.threadParameters.count == 1)
        #expect(server.threadParameters.first?["dynamicTools"] == nil)
    }

    // MARK: - Whose turn a message comes from

    /// The turn still runs in Read Only, whatever the user has selected since.
    @Test func aStartAddedToATimedOutTurnStillAsks() async throws {
        try await withCody(profile: .codexReadOnly) { session, server in
            let scheduler = ManualTimeoutScheduler()
            session.failedTurnScheduler = scheduler
            server.fail("turn")
            try await scheduler.advanceOnceScheduled(by: CodexSession.failedTurnTimeout)
            await waitFor { !session.isWorking }

            session.setPermissionProfile(.codexWorkspace)
            server.startedTurn = nil
            session.submit(text: "Again")
            await waitFor { server.isHoldingATurnStart }
            server.answerTurnStart("turn")
            await settle()
            #expect(!sendsAtOnce(1, from: "turn", on: server, session))
            #expect(session.permissionProfilesInUse == [AgentPermissionPreset.codexWorkspace.id, nil])
        }
    }

    @Test func anotherClientsTurnAsksWhilePlumesStartIsPendingAndAfterItsAnswer() async throws {
        try await withCody(startedTurn: nil) { session, server in
            await waitFor { server.isHoldingATurnStart }
            server.turn("started", "theirs")
            #expect(!sendsAtOnce(1, from: "theirs", on: server, session))
            #expect(session.permissionProfilesInUse == [AgentPermissionPreset.codexWorkspace.id, nil])

            server.answerTurnStart("mine")
            await settle()
            #expect(!sendsAtOnce(2, from: "theirs", on: server, session))
            #expect(session.permissionProfilesInUse == [AgentPermissionPreset.codexWorkspace.id, nil])

            server.turn("completed", "theirs")
            server.turn("started", "mine")
            #expect(sendsAtOnce(3, from: "mine", on: server, session))
        }
    }

    @Test func aPolicyThatNeverAsksRefusesWhilePlumesStartIsPending() async throws {
        try await withCody(policy: "never", profile: .codexDangerFullAccess, startedTurn: nil) { session, server in
            await waitFor { server.isHoldingATurnStart }
            server.turn("started", "theirs")
            server.call(1, "plume_message_agent", #"{"to":"Ben","text":"Hi"}"#, turn: "theirs")
            #expect(server.reply(1)?["result"]?["success"] == .bool(false))
            #expect(session.pendingPermissions.isEmpty)
        }
    }

    @Test(arguments: [true, false])
    func plumesTurnSendsOnceCodexAnswersItsStart(startedComesFirst: Bool) async throws {
        try await withCody(startedTurn: nil) { session, server in
            await waitFor { server.isHoldingATurnStart }
            if startedComesFirst {
                server.turn("started", "mine")
                #expect(!sendsAtOnce(1, from: "mine", on: server, session))
            }
            server.answerTurnStart("mine")
            await settle()
            if !startedComesFirst { server.turn("started", "mine") }
            #expect(sendsAtOnce(2, from: "mine", on: server, session))
        }
    }

    @Test func steeringAndInterruptingKeepTheTurnsSettings() async throws {
        try await withCody { session, server in
            #expect(await session.steer(text: "Also this"))
            #expect(sendsAtOnce(1, from: "turn", on: server, session))
            session.interrupt()
            #expect(sendsAtOnce(2, from: "turn", on: server, session))
            server.turn("completed", "turn", status: "interrupted")
            server.turn("started", "theirs")
            #expect(!sendsAtOnce(3, from: "theirs", on: server, session))
        }
    }

    @Test func aRefusedStartLeavesNoSettingsBehind() async throws {
        try await withCody { session, server in
            server.turn("completed", "turn")
            server.startedTurn = nil
            session.submit(text: "Again")
            await waitFor { server.isHoldingATurnStart }
            server.refuseTurnStart()
            await waitFor { !session.isWorking }
            server.turn("started", "theirs")
            #expect(!sendsAtOnce(1, from: "theirs", on: server, session))
        }
    }

    @Test func aTurnFoundOnResumeAsksUntilPlumeStartsItsOwn() async throws {
        let state = #","status":{"type":"active"},"turns":[{"id":"found","status":"inProgress"}]"#
        try await withCody(startedTurn: nil, resuming: state) { session, server in
            #expect(session.isWorking)
            #expect(!sendsAtOnce(1, from: "found", on: server, session))
            server.turn("completed", "found")
            session.submit(text: "Go")
            await waitFor { server.isHoldingATurnStart }
            server.answerTurnStart("mine")
            await settle()
            #expect(sendsAtOnce(2, from: "mine", on: server, session))
        }
    }

    @Test func aStartAddedToATurnKnownOnlyByItsItemsAsks() async throws {
        try await withCody(startedTurn: nil, resuming: #","status":{"type":"idle"}"#) { session, server in
            server.client.receive(#"{"method":"item/started","params":{"threadId":"thread","turnId":"found","item":{"type":"reasoning","id":"r"}}}"#)
            session.submit(text: "Go")
            await waitFor { server.isHoldingATurnStart }
            server.answerTurnStart("found")
            await settle()
            #expect(!sendsAtOnce(1, from: "found", on: server, session))
        }
    }

    @Test func aModeChangedMidTurnCountsOnlyWhenStricter() async throws {
        try await withCody(profile: .codexReadOnly) { session, server in
            session.setPermissionProfile(.codexWorkspace)
            #expect(!sendsAtOnce(1, from: "turn", on: server, session))
            server.turn("completed", "turn")
            server.startedTurn = "next"
            session.submit(text: "Again")
            await settle()
            #expect(sendsAtOnce(2, from: "next", on: server, session))
            session.setPermissionProfile(.codexReadOnly)
            #expect(!sendsAtOnce(3, from: "next", on: server, session))
        }
    }

    // MARK: - The blocked command

    @Test(arguments: CodexAgentTool.allCases)
    func aCommandInCodexsSandboxNamesItsTool(tool: CodexAgentTool) {
        let codex = CLISocket.blockedMessage("Operation not permitted", tool: tool, environment: ["CODEX_SANDBOX": "seatbelt"])
        #expect(codex.contains("blocked the connection to Plume (Operation not permitted)"))
        #expect(codex.contains("Call your \(tool.rawValue) tool"))
        #expect(codex.contains("outside the sandbox"))
        #expect(codex.contains("new conversation"))
        let other = CLISocket.blockedMessage("Operation not permitted", tool: tool, environment: [:])
        #expect(other == CLISocket.ClientError.notPermitted("Operation not permitted").localizedDescription)
        #expect(!other.contains("plume_"))
    }

    // MARK: - In the chat

    private func toolCall(_ tool: String, _ arguments: String, result: String, success: Bool = true) throws -> ToolCall {
        var item: [String: JSONValue] = [
            "type": .string("dynamicToolCall"), "id": .string("call"), "tool": .string(tool), "arguments": json(arguments)
        ]
        item["contentItems"] = .array([.object(["type": .string("inputText"), "text": .string(result)])])
        item["success"] = .bool(success)
        let tabID = UUID()
        let store = CodexItemStore()
        store.bind(tabID: tabID, threadID: "thread")
        defer { store.forget(tabID: tabID) }
        store.upsert(tabID: tabID, item: .object(item), turnID: "turn")
        let blocks = store.transcript(forTab: tabID)?.messages.flatMap(\.blocks) ?? []
        #expect(blocks.count == 1)
        guard case .toolCall(let call) = try #require(blocks.first) else { throw CancellationError() }
        return call
    }

    @Test func rowsReadAsSentencesWithoutJSON() throws {
        let list = try toolCall("plume_list_agents", "{}", result: "* A")
        #expect(list.summary.description == "List the agents open in Plume")
        #expect(list.input == .json("{}"))
        #expect(list.result == "* A")
        let watch = try toolCall("plume_watch_quota", #"{"at":[70,90],"quiet":true}"#, result: "Watching")
        #expect(watch.summary.description == "Watch the quota")
        #expect(watch.summary.specifics == "At 70%, 90% · Quiet")
        #expect(watch.input == .json("{}"))
        #expect(try toolCall("plume_watch_quota", #"{"at":[1e30]}"#, result: "no", success: false).summary.description == "Watch the quota")
        #expect(try toolCall("plume_unwatch_quota", "{}", result: "Stopped").summary.description == "Stop watching the quota")
    }

    @Test func aSentMessageIsOneBubbleAndItsRecipient() throws {
        let id = UUID()
        let receipt = AgentMessageReceipt(id: id, name: "Fix \"it\" (now)", delivery: .queued).text(for: .codexTool)
        let call = try toolCall("plume_message_agent", #"{"to":"fix it","text":"Schema is final"}"#, result: receipt)
        #expect(call.agentMessageSend?.to == id.uuidString)
        #expect(call.agentMessageSend?.message == "Schema is final")
        let pieces = ChatPieceSplitter.pieces(
            for: [ChatMessage(id: "m", role: .assistant, blocks: [.toolCall(call)], timestamp: nil)],
            status: .awaitingReply, hiddenToolUseIDs: [], expandedAgentMessages: [], dimensions: Dimensions(bodySize: 13)
        )
        #expect(pieces.count == 2)
        #expect(pieces.first?.wash == .agentBubble)
        guard case .agentPeer(let link) = pieces.last?.content else {
            Issue.record("expected the recipient's row")
            return
        }
        #expect(link.fallbackTitle == "Fix \"it\" (now)")
        #expect(link.direction == .to)
    }

    @Test func aRefusedMessageStaysARowWithItsText() throws {
        let refused = try toolCall(
            "plume_message_agent", #"{"to":"Zed","text":"Schema is final\nMore"}"#, result: "no open agent", success: false
        )
        #expect(refused.didFail)
        #expect(refused.summary.description == "Message Zed")
        #expect(refused.summary.specifics == "Schema is final")
        #expect(refused.input == .code(language: "markdown", text: "Schema is final\nMore"))
        let byID = try toolCall("plume_message_agent", #"{"to":"\#(UUID().uuidString)","text":"Hi"}"#, result: "no", success: false)
        #expect(byID.summary.description == "Message another agent")
    }

    @Test(arguments: [AgentDeliveryState.sent, .soon, .queued, .held])
    func everyReceiptNamesItsRecipient(delivery: AgentDeliveryState) {
        let id = UUID()
        let receipt = AgentMessageReceipt(id: id, name: "A\nB", delivery: delivery, holdReason: delivery == .held ? .quiet : nil)
        let found = AgentMessageReceipt.recipient(in: receipt.text(for: .codexTool))
        #expect(found?.id == id)
        #expect(found?.name == "A\nB")
        #expect(AgentMessageReceipt.recipient(in: "no open agent is called \"x\"") == nil)
    }
}
