import Foundation
import SwiftData
import Testing
@testable import Plume

/// Plume asks the user, in the parent's chat, before an agent starts a child
/// that may do more than it can without asking. The call waits for the
/// answer, and says what became of it. Any other start goes ahead.
@Suite(.hangGuard)
@MainActor
struct ChildSessionStartApprovalTests {
    private static let launched = "The session could not start: "
    private let context: ModelContext
    private let coordinator: ChildSessionCoordinator

    init() throws {
        context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
        let scratch = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        // Every approved start reaches the launch and fails there, so no test runs a CLI.
        coordinator = ChildSessionCoordinator(
            prepareWorktree: { _, _ in .success(nil) },
            preflight: ClaudePreflight(isTrusted: { _ in false }, isCLIAvailable: { true }),
            notesDirectory: { scratch.appending(path: $0.uuidString) },
            resolveTranscriptPath: { _, sessionID in scratch.appending(path: "\(sessionID).jsonl").path }
        )
    }

    private func makeParent(_ provider: AgentProviderKind = .claudeCode, mode: String) throws -> TaskTab {
        let task = TaskStore.createTask(in: context, siblings: [])
        let parent = try #require(task.tabs.first)
        parent.provider = provider
        parent.transport = .headless
        parent.workspace = .directory("/repo")
        parent.permissionModeRaw = mode
        return parent
    }

    private func claudeParent(_ mode: PermissionMode) throws -> (TaskTab, HeadlessSession) {
        let parent = try makeParent(mode: mode.token)
        let session = HeadlessSession(tabID: parent.id, taskID: try #require(parent.task).id)
        coordinator.attach(to: session, task: try #require(parent.task), tab: parent)
        session.handle(try #require(StreamJSONDecoder.decode(
            line: #"{"type":"system","subtype":"init","session_id":"s1","permissionMode":"\#(mode.token)"}"#
        )))
        AgentSessionManager.shared.debugHold(session)
        return (parent, session)
    }

    private func antigravityParent(
        _ mode: AgentPermissionPreset, client: ACPClient = ACPClient { _ in true }
    ) throws -> (TaskTab, AntigravitySession) {
        let parent = try makeParent(.antigravity, mode: mode.id)
        let session = AntigravitySession(
            tabID: parent.id, taskID: try #require(parent.task).id, client: client,
            itemStore: AntigravityItemStore(), catalogStore: AntigravityCatalogStore()
        )
        coordinator.attach(to: session, tab: parent)
        AgentSessionManager.shared.debugHold(session)
        return (parent, session)
    }

    private func forget(_ parent: TaskTab) {
        AgentSessionManager.shared.closeSession(for: parent.id)
        coordinator.tabForgotten(parent.id)
        StatusEngine.shared.forget(tabID: parent.id, taskID: parent.task?.id ?? UUID())
    }

    private static func start(_ extra: [String: String] = [:]) -> [String: JSONValue] {
        ["title": "Fix login", "prompt": "Fix the login race", "initiation": "user_asked"]
            .merging(extra) { $1 }.mapValues(JSONValue.string)
    }

    private func call(
        _ server: PlumeMCPServer?, _ arguments: [String: JSONValue], id: Double = 1, toolUseID: String? = nil
    ) async throws -> (text: String, isError: Bool) {
        let reply = await (try #require(server)).handle(.object([
            "jsonrpc": .string("2.0"), "id": .number(id), "method": .string("tools/call"),
            "params": .object([
                "name": .string("start_session"), "arguments": .object(arguments),
                "_meta": .object(toolUseID.map { ["claudecode/toolUseId": .string($0)] } ?? [:])
            ])
        ]))
        let result = try #require(reply?["result"])
        return (result["content"]?.arrayValue?.first?["text"]?.stringValue ?? "", result["isError"] == .bool(true))
    }

    private func pending(_ session: any AgentSession) async throws -> PendingPermission {
        while session.pendingPermissions.isEmpty { await Task.yield() }
        return try #require(session.pendingPermissions.first)
    }

    // MARK: - What needs approval

    @Test func aChildThatMayDoMoreThanItsParentHasAReason() {
        let modes = [PermissionMode.manual, .acceptEdits, .auto, .bypassPermissions]
        for (parentRank, parent) in modes.enumerated() {
            for (childRank, child) in modes.enumerated() {
                let reason = ChildSessionPermissions.reasonToAsk(child: .init(child), parent: .init(parent))
                #expect((reason != nil) == (childRank > parentRank), "\(child) from \(parent)")
            }
            let codex = ChildSessionPermissions.grant(for: .codex, mode: parent)
            #expect((ChildSessionPermissions.reasonToAsk(child: codex, parent: .init(parent)) != nil) == (parent == .manual))
            let antigravity = ChildSessionPermissions.grant(for: .antigravity, mode: parent)
            #expect(ChildSessionPermissions.reasonToAsk(child: antigravity, parent: .init(parent)) == nil)
        }
        #expect(ChildSessionPermissions.reasonToAsk(child: .init(.auto), parent: .init(.acceptEdits))
            == "The new session would run in Auto. It could do more without asking you than this session, which is in Accept Edits.")
    }

    @Test func aCodexParentCountsAsItsStrictestProfile() {
        func settings(_ profile: String?, _ policy: String? = "on-request") -> CodexAgentTools.CallerSettings {
            .init(profile: profile, approvalPolicy: policy.map(JSONValue.string))
        }
        let workspace = settings(AgentPermissionPreset.codexWorkspace.id)
        let full = settings(AgentPermissionPreset.codexDangerFullAccess.id)
        #expect(ChildSessionPermissions.Grant(strictestOf: [full, workspace]).access == .editsFolder)
        #expect(ChildSessionPermissions.Grant(strictestOf: [full]).access == .unrestricted)
        #expect(ChildSessionPermissions.Grant(strictestOf: [full, settings("custom")]) == .init(access: .asks, label: "a custom profile"))
        #expect(ChildSessionPermissions.Grant(strictestOf: [full, nil]).access == .asks)
        for policy in ["untrusted", nil] {
            #expect(ChildSessionPermissions.Grant(strictestOf: [settings(full.profile, policy)])
                == .init(access: .asks, label: "Full Access but may ask first"))
        }
    }

    @Test func theLineNamesAChildFromAnotherProvider() throws {
        let (parent, _) = try claudeParent(.manual)
        defer { forget(parent) }
        var codex = StartSessionRequest(title: "Fix", prompt: "Go", initiation: .userAsked, provider: .codex)
        codex.presentation = .subagent
        #expect(coordinator.terms(for: codex, from: parent).reason?.hasPrefix("The new Codex subagent would run") == true)
        codex.presentation = .tab
        #expect(coordinator.terms(for: codex, from: parent).reason
            == "The new Codex session would run in Workspace. It could do more without asking you than this session, which is in Manual.")
    }

    // MARK: - Claude Code parents

    @Test func theCLIsOwnPromptSaysWhyALooserStartAsks() throws {
        let (parent, session) = try claudeParent(.acceptEdits)
        defer { forget(parent) }
        func request(_ id: String, _ mode: String) throws {
            session.handle(try #require(StreamJSONDecoder.decode(line: #"{"type":"control_request","request_id":"\#(id)","request":{"subtype":"can_use_tool","tool_name":"mcp__plume__start_session","input":{"title":"t","prompt":"p","initiation":"user_asked","permission_mode":"\#(mode)"},"tool_use_id":"toolu_\#(id)"}}"#)))
        }

        try request("same", "acceptEdits")
        try request("stricter", "manual")
        #expect(session.pendingPermissions.isEmpty)
        try request("looser", "auto")

        #expect(session.pendingPermissions.map(\.id) == ["looser"])
        #expect(session.pendingPermissions.first?.decisionReason?.contains("would run in Auto") == true)
    }

    /// The mode can change between the prompt and the call it allowed.
    @Test(arguments: [("acceptEdits", false), ("default", true)])
    func allowingTheCLIsPromptCoversOnlyWhatItShowed(modeAtTheCall: String, asksAgain: Bool) async throws {
        let (parent, session) = try claudeParent(.acceptEdits)
        defer { forget(parent) }
        session.handle(try #require(StreamJSONDecoder.decode(line: #"{"type":"control_request","request_id":"r1","request":{"subtype":"can_use_tool","tool_name":"mcp__plume__start_session","input":{"title":"t","prompt":"p","initiation":"user_asked","permission_mode":"auto"},"tool_use_id":"toolu_1"}}"#)))
        let prompt = try #require(session.pendingPermissions.first)
        session.resolve(prompt, with: .allow(updatedInput: prompt.input))
        try modeChanges(to: modeAtTheCall, in: session)

        let waiting = Task { try await call(session.mcpServer, Self.start(["permission_mode": "auto"]), toolUseID: "toolu_1") }
        for _ in 0..<500 where session.pendingPermissions.isEmpty { await Task.yield() }

        #expect(!session.pendingPermissions.isEmpty == asksAgain)
        if let second = session.pendingPermissions.first {
            #expect(second.decisionReason?.contains("which is in Manual") == true)
            session.resolve(second, with: .deny(message: ""))
        }
        #expect(try await waiting.value.text.hasPrefix(asksAgain ? ChildSessionFormats.startDeclined : Self.launched))
    }

    /// An allow rule or the auto-mode classifier passes a call without
    /// `can_use_tool`, so Plume asks once the call arrives.
    @Test func aLooserStartTheCLIPassedAsksAndTheAnswerDecides() async throws {
        let (parent, session) = try claudeParent(.acceptEdits)
        defer { forget(parent) }
        let arguments = Self.start(["permission_mode": "auto"])

        let allowed = Task { try await call(session.mcpServer, arguments) }
        let first = try await pending(session)
        #expect(first.approvalTitle == "Start child session")
        #expect(first.input["permission_mode"] == .string("auto"))
        #expect(first.input["prompt"] == .string("Fix the login race"))
        #expect(StatusEngine.shared.ownStatus(forTab: parent.id) == .permissionNeeded)
        #expect(parent.task?.liveTabs.count == 1)
        session.resolve(first, with: .allow(updatedInput: first.input))
        #expect(try await allowed.value.text.hasPrefix(Self.launched))

        let denied = Task { try await call(session.mcpServer, arguments) }
        let second = try await pending(session)
        session.resolve(second, with: .deny(message: PlanResolution.denialMessage(reason: "Do it here")))
        let reply = try await denied.value
        #expect(reply.isError)
        #expect(reply.text == "The user declined to start this session. The user's reason: Do it here")
        #expect(session.pendingPermissions.isEmpty)
        #expect(parent.task?.liveTabs.count == 1)
    }

    @Test func anInterruptedCallTakesItsApprovalDown() async throws {
        let (parent, session) = try claudeParent(.acceptEdits)
        defer { forget(parent) }
        let waiting = Task { try await call(session.mcpServer, Self.start(["permission_mode": "auto"]), id: 7) }
        let permission = try await pending(session)

        _ = await session.mcpServer?.handle(.object([
            "jsonrpc": .string("2.0"), "method": .string("notifications/cancelled"),
            "params": .object(["requestId": .number(7)])
        ]))

        let reply = try await waiting.value
        #expect(reply.text == ChildSessionFormats.startWithdrawn)
        #expect(session.pendingPermissions.isEmpty)
        session.resolve(permission, with: .allow(updatedInput: permission.input))
        #expect(parent.task?.liveTabs.count == 1)
    }

    @Test func theProcessExitingWithdrawsTheApproval() async throws {
        let (parent, session) = try claudeParent(.acceptEdits)
        defer { forget(parent) }
        let waiting = Task { try await call(session.mcpServer, Self.start(["permission_mode": "auto"])) }
        _ = try await pending(session)

        session.stop()

        #expect(try await waiting.value.text == ChildSessionFormats.startWithdrawn)
        #expect(parent.task?.liveTabs.count == 1)
    }

    private func turnBegins(in session: HeadlessSession) throws {
        session.handle(try #require(StreamJSONDecoder.decode(
            line: #"{"type":"assistant","uuid":"a1","parent_tool_use_id":null,"message":{"role":"assistant","content":[{"type":"text","text":"Hi"}]}}"#
        )))
        #expect(session.isWorking)
    }

    private func turnEnds(in session: HeadlessSession) throws {
        session.handle(try #require(StreamJSONDecoder.decode(
            line: #"{"type":"result","subtype":"success","is_error":false,"result":"DONE"}"#
        )))
    }

    /// A background subagent keeps working after the main turn ends, and its
    /// start may be the one that waits.
    @Test func anApprovalOutlivesTheTurnThatRaisedIt() async throws {
        let (parent, session) = try claudeParent(.acceptEdits)
        defer { forget(parent) }
        try turnBegins(in: session)
        let waiting = Task { try await call(session.mcpServer, Self.start(["permission_mode": "auto"])) }
        let permission = try await pending(session)

        try turnEnds(in: session)
        for _ in 0..<50 { await Task.yield() }

        #expect(session.pendingPermissions == [permission])
        #expect(StatusEngine.shared.ownStatus(forTab: parent.id) == .permissionNeeded)
        session.resolve(permission, with: .deny(message: ""))
        #expect(try await waiting.value.text == ChildSessionFormats.startDeclined)
    }

    @Test func aTurnThatBeginsLeavesTheTabNeedingPermission() async throws {
        let (parent, session) = try claudeParent(.acceptEdits)
        defer { forget(parent) }
        let waiting = Task { try await call(session.mcpServer, Self.start(["permission_mode": "auto"])) }
        let permission = try await pending(session)

        try turnBegins(in: session)

        #expect(StatusEngine.shared.ownStatus(forTab: parent.id) == .permissionNeeded)
        session.resolve(permission, with: .deny(message: ""))
        #expect(StatusEngine.shared.ownStatus(forTab: parent.id) == .working)
        _ = try await waiting.value
    }

    /// The user allowed what the card said, and its parent may have tightened since.
    @Test func allowingACardWhoseParentTightenedAsksAgain() async throws {
        let (parent, session) = try claudeParent(.acceptEdits)
        defer { forget(parent) }
        let waiting = Task { try await call(session.mcpServer, Self.start(["permission_mode": "auto"])) }
        let first = try await pending(session)
        try modeChanges(to: "default", in: session)
        session.resolve(first, with: .allow(updatedInput: first.input))

        for _ in 0..<500 where session.pendingPermissions.isEmpty { await Task.yield() }
        let second = session.pendingPermissions.first
        #expect(second?.decisionReason?.contains("which is in Manual") == true)
        if let second { session.resolve(second, with: .deny(message: "")) }
        #expect(try await waiting.value.text == ChildSessionFormats.startDeclined)
    }

    @Test(arguments: [("default", ChildSessionFormats.startApprovalOutdated), ("plan", nil)])
    func aParentThatTightensWhileTheWorktreeIsCutStartsNothing(mode: String, message: String?) async throws {
        let (parent, session) = try claudeParent(.auto)
        defer { forget(parent) }
        let coordinator = ChildSessionCoordinator(
            prepareWorktree: { [self] _, _ in
                try? modeChanges(to: mode, in: session)
                return .success(nil)
            },
            preflight: ClaudePreflight(isTrusted: { _ in false }, isCLIAvailable: { true })
        )
        var request = StartSessionRequest(title: "Fix", prompt: "Go", initiation: .userAsked)
        request.permissionMode = .auto
        #expect(await coordinator.startSession(request, from: parent) == .failure(message.map { .failed($0) } ?? .parentInPlanMode))
        #expect(parent.task?.liveTabs.count == 1)
    }

    @Test func interruptingTheTurnTakesItsApprovalDown() async throws {
        let (parent, session) = try claudeParent(.acceptEdits)
        defer { forget(parent) }
        try turnBegins(in: session)
        let waiting = Task { try await call(session.mcpServer, Self.start(["permission_mode": "auto"])) }
        _ = try await pending(session)

        session.interrupt()

        #expect(try await waiting.value.text == ChildSessionFormats.startWithdrawn)
        #expect(session.pendingPermissions.isEmpty)
    }

    /// The control server's start comes from no call the CLI could cancel.
    @Test func closingTheParentAnswersAStartThatCameFromNoCall() async throws {
        let (parent, session) = try claudeParent(.acceptEdits)
        defer { forget(parent) }
        var request = StartSessionRequest(title: "Fix", prompt: "Go", initiation: .userAsked)
        request.permissionMode = .auto
        var result: Result<String, ChildSessionError>?
        Task { result = await coordinator.startSession(request, from: parent) }
        _ = try await pending(session)

        session.stop()
        for _ in 0..<200 where result == nil { await Task.yield() }

        #expect(result == .failure(.failed(ChildSessionFormats.startWithdrawn)))
    }

    @Test(arguments: [nil, PermissionMode.acceptEdits, .manual])
    func aStartWithNoMoreAccessNeverAsks(mode: PermissionMode?) async throws {
        let (parent, session) = try claudeParent(.acceptEdits)
        defer { forget(parent) }
        let reply = try await call(session.mcpServer, Self.start(mode.map { ["permission_mode": $0.token] } ?? [:]))
        #expect(reply.text.hasPrefix(Self.launched))
        #expect(session.pendingPermissions.isEmpty)
    }

    @Test func startingAStoredProposalThatIsNowLooserAsks() async throws {
        let (parent, session) = try claudeParent(.auto)
        defer { forget(parent) }
        var request = StartSessionRequest(title: "Fix login", prompt: "Fix the login race", initiation: .ownInitiative)
        request.permissionMode = .auto
        let proposal = try coordinator.propose(request, from: parent).get()
        #expect(proposal.permissionMode == "auto")
        session.handle(try #require(StreamJSONDecoder.decode(
            line: #"{"type":"system","subtype":"status","status":null,"permissionMode":"acceptEdits"}"#
        )))

        let waiting = Task { try await call(session.mcpServer, ["proposal_id": .string(proposal.id)]) }
        let permission = try await pending(session)
        #expect(permission.input["title"] == .string("Fix login"))
        session.resolve(permission, with: .deny(message: ""))

        #expect(try await waiting.value.text == ChildSessionFormats.startDeclined)
        #expect(ChildSessionProposalStore(json: parent.childProposalsJSON).proposal(id: proposal.id)?.status == .pending)
        #expect(!ChildSessionProposalActivity.shared.isStarting(proposal.id, in: parent.id))
    }

    /// A session that can't show the card starts nothing.
    @Test func withNowhereToAskALooserStartIsRefused() async throws {
        let parent = try makeParent(mode: PermissionMode.acceptEdits.token)
        defer { forget(parent) }
        var request = StartSessionRequest(title: "Fix", prompt: "Go", initiation: .userAsked)
        request.permissionMode = .auto
        #expect(await coordinator.startSession(request, from: parent)
            == .failure(.failed(ChildSessionFormats.startCannotAsk)))
    }

    // MARK: - Antigravity parents

    @Test func anAntigravityParentAsksForALooserClaudeChild() async throws {
        let (parent, session) = try antigravityParent(.antigravityDefault)
        defer { forget(parent) }
        let arguments = Self.start(["permission_mode": "acceptEdits"])

        let denied = Task { try await call(session.mcpServer, arguments) }
        let first = try await pending(session)
        #expect(first.decisionReason?.contains("would run in Accept Edits") == true)
        #expect(first.decisionReason?.contains("which is in Default") == true)
        session.resolve(first, with: .deny(message: ""))
        #expect(try await denied.value.text == ChildSessionFormats.startDeclined)

        let allowed = Task { try await call(session.mcpServer, arguments) }
        session.resolve(try await pending(session), with: .allow(updatedInput: [:]))
        #expect(try await allowed.value.text.hasPrefix(Self.launched))

        let inherits = try await call(session.mcpServer, Self.start())
        #expect(inherits.text.hasPrefix(Self.launched))
        #expect(session.pendingPermissions.isEmpty)
    }

    @Test func anAntigravityParentAsksForACodexChild() async throws {
        let (parent, session) = try antigravityParent(.antigravityDefault)
        defer { forget(parent) }
        let waiting = Task { try await call(session.mcpServer, Self.start(["provider": "codex", "presentation": "subagent"])) }
        let permission = try await pending(session)
        #expect(permission.approvalTitle == "Start Codex subagent")
        #expect(permission.decisionReason?.contains("would run in Workspace") == true)
        session.stop()
        #expect(try await waiting.value.text == ChildSessionFormats.startWithdrawn)
    }

    /// The tab records the last mode the user picked, which says nothing about
    /// a running session in a mode Plume doesn't know.
    @Test func aRunningAntigravityParentInAnUnknownModeCountsAsAsking() async throws {
        let (parent, session) = try antigravityParent(.antigravityDefault)
        defer { forget(parent) }
        parent.permissionModeRaw = AntigravitySession.modeID(for: .bypassPermissions)
        #expect(session.permissionMode == nil)

        let waiting = Task { try await call(session.mcpServer, Self.start(["permission_mode": "auto"])) }
        for _ in 0..<2_000 where session.pendingPermissions.isEmpty { await Task.yield() }
        let permission = try #require(session.pendingPermissions.first)
        session.resolve(permission, with: .deny(message: ""))
        #expect(try await waiting.value.text == ChildSessionFormats.startDeclined)
    }

    @Test func anAntigravityModeTheAgentHasNotConfirmedDoesNotCount() async throws {
        let (parent, session) = try antigravityParent(.antigravityDefault)
        defer { forget(parent) }
        session.client.receive(line: #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"current_mode_update","currentModeId":"default"}}}"#)
        #expect(session.permissionMode == .manual)
        session.setPermissionPreset(.antigravityAcceptEdits)
        #expect(session.permissionMode == .acceptEdits)

        let waiting = Task { try await call(session.mcpServer, Self.start(["permission_mode": "acceptEdits"])) }
        for _ in 0..<2_000 where session.pendingPermissions.isEmpty { await Task.yield() }
        let permission = try #require(session.pendingPermissions.first)
        session.resolve(permission, with: .deny(message: ""))
        #expect(try await waiting.value.text == ChildSessionFormats.startDeclined)
    }

    /// Nothing else reports a status once an idle session's request is gone.
    @Test(arguments: [true, false])
    func anIdleAntigravityParentStopsNeedingPermissionOnceItsApprovalIsWithdrawn(byInterrupt: Bool) async throws {
        let (parent, session) = try antigravityParent(.antigravityDefault)
        defer { forget(parent) }
        let waiting = Task { try await call(session.mcpServer, Self.start(["permission_mode": "auto"]), id: 7) }
        _ = try await pending(session)
        #expect(StatusEngine.shared.ownStatus(forTab: parent.id) == .permissionNeeded)

        if byInterrupt {
            session.interrupt()
        } else {
            _ = await session.mcpServer?.handle(.object([
                "jsonrpc": .string("2.0"), "method": .string("notifications/cancelled"),
                "params": .object(["requestId": .number(7)])
            ]))
        }
        for _ in 0..<2_000 where !session.pendingPermissions.isEmpty { await Task.yield() }

        try #require(session.pendingPermissions.isEmpty)
        #expect(try await waiting.value.text == ChildSessionFormats.startWithdrawn)
        #expect(StatusEngine.shared.ownStatus(forTab: parent.id) == .awaitingReply)
    }

    @Test func anAntigravityExitAnswersAStartThatCameFromNoCall() async throws {
        let (parent, session) = try antigravityParent(.antigravityDefault)
        defer { forget(parent) }
        var request = StartSessionRequest(title: "Fix", prompt: "Go", initiation: .userAsked)
        request.permissionMode = .auto
        var result: Result<String, ChildSessionError>?
        Task { result = await coordinator.startSession(request, from: parent) }
        _ = try await pending(session)

        session.client.onExit?(1, "gone")
        for _ in 0..<200 where result == nil { await Task.yield() }

        #expect(result == .failure(.failed(ChildSessionFormats.startWithdrawn)))
    }

    @Test func anApprovalOutlivesTheAntigravityTurnThatRaisedIt() async throws {
        let (parent, session) = try antigravityParent(
            .antigravityDefault, client: FakeACPBackend.makeClient(knobs: FakeACPKnobs(scenario: .permissions))
        )
        defer { forget(parent) }
        session.start(workingDirectory: "/tmp/approval-outlives-turn")
        await waitForObservedCondition { session.isReady }
        session.submit(text: "Run tests")
        let own = try await pending(session)
        let waiting = Task { try await call(session.mcpServer, Self.start(["permission_mode": "auto"])) }
        await waitForObservedCondition { session.pendingPermissions.count == 2 }
        let start = try #require(session.pendingPermissions.last)

        session.resolve(own, with: .deny(message: ""))
        await waitForObservedCondition { !session.isWorking }

        #expect(session.pendingPermissions == [start])
        #expect(StatusEngine.shared.ownStatus(forTab: parent.id) == .permissionNeeded)
        session.resolve(start, with: .deny(message: ""))
        #expect(try await waiting.value.text == ChildSessionFormats.startDeclined)
        #expect(StatusEngine.shared.ownStatus(forTab: parent.id) == .awaitingReply)
    }

    // MARK: - Cards the user clicks

    private func propose(
        _ mode: PermissionMode?, _ provider: AgentProviderKind = .claudeCode, from parent: TaskTab
    ) throws -> ChildSessionProposal {
        var request = StartSessionRequest(title: "Fix login", prompt: "Fix the login race", initiation: .ownInitiative)
        request.permissionMode = mode
        request.provider = provider
        return try coordinator.propose(request, from: parent).get()
    }

    private func modeChanges(to token: String, in session: HeadlessSession) throws {
        session.handle(try #require(StreamJSONDecoder.decode(
            line: #"{"type":"system","subtype":"status","status":null,"permissionMode":"\#(token)"}"#
        )))
    }

    @Test func aCardClickedAfterItsParentTightenedStartsNothing() async throws {
        let (parent, session) = try claudeParent(.auto)
        defer { forget(parent) }
        let proposal = try propose(.auto, from: parent)
        let shown = coordinator.terms(for: try proposal.request().get(), from: parent)
        #expect(shown.reason == nil)
        try modeChanges(to: "default", in: session)

        let result = await coordinator.startProposal(proposal.id, from: parent, byUser: true, showing: shown)

        #expect(result == .failure(.failed(ChildSessionFormats.cardOutdated)))
        #expect(ChildSessionProposalActivity.shared.failure(of: proposal.id, in: parent.id, showing: .pending)
            == ChildSessionFormats.cardOutdated)
        #expect(session.pendingPermissions.isEmpty)
    }

    @Test func aCardThatShowsBothModesStartsWithoutAskingAgain() async throws {
        let (parent, session) = try claudeParent(.manual)
        defer { forget(parent) }
        let looser = try propose(.auto, from: parent)
        let codex = try propose(nil, .codex, from: parent)
        let shown = coordinator.terms(for: try looser.request().get(), from: parent)
        #expect(shown.reason?.contains("would run in Auto") == true)
        #expect(coordinator.terms(for: try codex.request().get(), from: parent).reason?.contains("would run in Workspace") == true)

        let result = await coordinator.startProposal(looser.id, from: parent, byUser: true, showing: shown)

        guard case .failure(let error) = result else { Issue.record("no test runs a CLI"); return }
        #expect(error.message.hasPrefix(Self.launched))
        #expect(session.pendingPermissions.isEmpty)
    }

    /// With no mode of its own, the child takes the parent's, which may have
    /// loosened since the card was drawn.
    @Test func aClickCoversNothingLooserThanTheCardShowed() {
        func terms(_ child: PermissionMode, _ parent: PermissionMode) -> ChildSessionPermissions.Terms {
            .init(child: .init(child), parent: .init(parent))
        }
        #expect(terms(.manual, .manual).covers(terms(.manual, .manual)))
        #expect(!terms(.manual, .manual).covers(terms(.auto, .auto)))
        #expect(terms(.auto, .auto).covers(terms(.manual, .manual)))
        #expect(terms(.auto, .manual).covers(terms(.auto, .manual)))
        #expect(terms(.auto, .manual).covers(terms(.auto, .auto)))
        #expect(terms(.auto, .manual).covers(terms(.auto, .acceptEdits)))
        #expect(!terms(.auto, .auto).covers(terms(.auto, .manual)))
        #expect(!terms(.auto, .acceptEdits).covers(terms(.auto, .manual)))
    }

    @Test func aCardKeepsTheModeItAskedFor() throws {
        let (parent, _) = try claudeParent(.plan)
        defer { forget(parent) }
        #expect(try propose(.manual, from: parent).permissionMode == PermissionMode.manual.token)
    }

    // MARK: - Codex parents

    @Test func aCodexParentsApprovalSaysWhenTheChildMayDoMore() throws {
        let parent = try makeParent(.codex, mode: AgentPermissionPreset.codexWorkspace.id)
        defer { forget(parent) }
        let session = CodexSession(tabID: parent.id, taskID: try #require(parent.task).id)
        defer { session.stop() }
        coordinator.attach(to: session, tab: parent)
        let tools = try #require(session.childSessionTools)
        #expect(tools.startTerms(Self.start(["permission_mode": "auto"]))?.reason?.contains("which is in Workspace") == true)
        #expect(tools.startTerms(Self.start(["permission_mode": "acceptEdits"]))?.reason == nil)
        #expect(tools.startTerms(Self.start(["provider": "codex"]))?.reason == nil)
    }
}
