import Foundation
import SwiftData
import Testing

@testable import Plume

/// `child-session.start` and `child-session.report` decode from the wire,
/// name tabs by ID or title, and refuse what the coordinator would refuse.
@MainActor
struct ControlChildSessionCommandsTests {
    private let context: ModelContext

    init() throws {
        context = ModelContext(try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        ))
    }

    private func decode(_ json: String) throws -> ControlCommand {
        try JSONDecoder().decode(ControlServerRequest.self, from: Data(json.utf8)).command
    }

    @Test func listsOnlyImmediateChildrenAndPreservesSubagentPresentation() throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        parent.title = "Lead"
        let child = TaskStore.addChildTab(to: task, parent: parent, provider: .codex, in: context)
        _ = TaskStore.addChildTab(to: task, parent: child, in: context)
        try context.save()
        guard case .listChildSessions(let params) = try decode(
            #"{"id":"1","command":"child-session.list","parent":"Lead"}"#
        ), case .proposeChildSession(let proposal) = try decode(
            #"{"id":"2","command":"child-session.propose","parent":"Lead","title":"Check","prompt":"Review","presentation":"subagent"}"#
        ), case .startChildSession(let start) = try decode(
            #"{"id":"3","command":"child-session.start","parent":"Lead","presentation":"subagent"}"#
        ) else {
            Issue.record("Expected child-session commands")
            return
        }
        #expect(start.presentation == "subagent")
        _ = try ControlChildSessionCommands.propose(proposal, in: context)
        let proposals = try ControlChildSessionCommands.proposals(params, in: context)
        #expect(proposals.proposals.map(\.presentation) == ["subagent"])
        let list = try ControlChildSessionCommands.list(params, in: context)
        #expect(list.children.map(\.sessionID) == [child.id])
        #expect(list.children.first?.provider == "codex")
        #expect(list.children.first?.presentation == "tab")

        let agent = PlumeSubagentStore.shared.add(to: parent, provider: .claudeCode)
        defer { PlumeSubagentStore.shared.forget(agent) }
        #expect(agent.cliTabID == parent.id)
        #expect(child.cliTabID == child.id)
        let updated = try ControlChildSessionCommands.list(params, in: context)
        #expect(updated.children.map(\.sessionID) == [child.id, agent.id])
        #expect(updated.children.last?.presentation == "subagent")
        #expect(!task.tabs.contains { $0.id == agent.id })
    }

    @Test func theWireNamesBothCommands() throws {
        guard case .startChildSession(let start) = try decode(
            #"{"id":"1","command":"child-session.start","parent":"Lead","title":"Fix","prompt":"Go","use_worktree":false,"context":"fork"}"#
        ) else {
            Issue.record("expected child-session.start")
            return
        }
        #expect(start == ChildSessionStartParams(parent: "Lead", title: "Fix", prompt: "Go", useWorktree: false, context: "fork"))

        guard case .reportChildSession(let report) = try decode(
            #"{"id":"2","command":"child-session.report","child":"Fix","text":"Done","wakes":false}"#
        ) else {
            Issue.record("expected child-session.report")
            return
        }
        #expect(report == ChildSessionReportParams(child: "Fix", text: "Done", wakes: false))

        guard case .reportChildSession(let message) = try decode(
            #"{"id":"3","command":"child-session.report","child":"Fix","text":"Ready","kind":"message"}"#
        ) else {
            Issue.record("expected child-session.report")
            return
        }
        #expect(message == ChildSessionReportParams(child: "Fix", text: "Ready", kind: .message))

        guard case .reportChildSession(let reply) = try decode(
            #"{"id":"4","command":"child-session.report","child":"Fix","text":"Done","reply_id":"latest"}"#
        ) else {
            Issue.record("expected child-session.report")
            return
        }
        #expect(reply == ChildSessionReportParams(child: "Fix", text: "Done", replyID: "latest"))

        guard case .takeHeldChildSessionNotes(let take) = try decode(
            #"{"id":"5","command":"child-session.take-held","parent":"Lead"}"#
        ) else {
            Issue.record("expected child-session.take-held")
            return
        }
        #expect(take == ChildSessionProposalsParams(parent: "Lead"))

        guard case .waitAgentMessage(let wait) = try decode(
            #"{"id":"6","command":"agent-message.wait","from":"Fix","to":"Lead","text":"Hi","quiet":true}"#
        ) else {
            Issue.record("expected agent-message.wait")
            return
        }
        #expect(wait == AgentMessageWaitParams(from: "Fix", to: "Lead", text: "Hi", quiet: true))

        guard case .waitAgentMessage(let alert) = try decode(
            #"{"id":"7","command":"agent-message.wait","to":"Lead","alert":true}"#
        ) else {
            Issue.record("expected agent-message.wait")
            return
        }
        #expect(alert == AgentMessageWaitParams(to: "Lead", alert: true))
    }

    @Test func theWireNamesTheKindAndTheFakeSender() throws {
        guard case .waitAgentMessage(let wait) = try decode(
            #"{"id":"8","command":"agent-message.wait","from":"Fix","to":"Lead","kind":"report","fake_sender":true}"#
        ) else {
            Issue.record("expected agent-message.wait")
            return
        }
        #expect(wait == AgentMessageWaitParams(from: "Fix", to: "Lead", kind: .report, fakeSender: true))
    }

    @Test func aChildsNotesWaitOnCommand() throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        try context.save()
        defer { ChildSessionCoordinator.shared.tabForgotten(parent.id) }
        let (from, to) = (child.id.uuidString, parent.id.uuidString)

        _ = try ControlChildSessionCommands.waitAgentMessage(.init(from: from, to: to, text: "All green", kind: .report), in: context)
        var waiting = ChildSessionCoordinator.shared.waitingMessages.byTab[parent.id] ?? []
        #expect(waiting.map(\.text) == ["All green"])
        #expect(waiting.map(\.timing) == [.whenChildSessionsAreFree])

        _ = try ControlChildSessionCommands.waitAgentMessage(.init(from: from, to: to, kind: .started), in: context)
        waiting = ChildSessionCoordinator.shared.waitingMessages.byTab[parent.id] ?? []
        #expect(waiting.map(\.isRemovable) == [true, false])

        #expect(throws: ControlError.self) {
            try ControlChildSessionCommands.waitAgentMessage(.init(from: to, to: from, text: "Hi", kind: .report), in: context)
        }
    }

    @Test func aFakeAgentWritesTheRemovalNoticeToItsTranscript() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jsonl").path
        FileManager.default.createFile(atPath: path, contents: nil)
        try SyntheticTurn(parentUUID: nil, index: 0, withReply: true).append(toFileAt: path)
        let sender = try #require(TaskStore.createTask(in: context, title: "One", siblings: []).tabs.first)
        let recipient = try #require(TaskStore.createTask(in: context, title: "Two", siblings: []).tabs.first)
        sender.transport = .headless
        try context.save()
        TranscriptStore.shared.watch(tabID: sender.id, transcriptPath: path)
        defer {
            TaskStore.closeTab(sender, in: context)
            ChildSessionCoordinator.shared.tabForgotten(recipient.id)
            try? FileManager.default.removeItem(atPath: path)
        }

        _ = try ControlChildSessionCommands.waitAgentMessage(
            .init(from: sender.id.uuidString, to: recipient.id.uuidString, text: "Schema is final", quiet: true, fakeSender: true),
            in: context
        )
        let waiting = ChildSessionCoordinator.shared.waitingMessages.byTab[recipient.id] ?? []
        ChildSessionCoordinator.shared.removeWaitingMessages(Set(waiting.map(\.id)), from: recipient)
        let session = try #require(AgentSessionManager.shared.existingSession(for: sender.id) as? HeadlessSession)
        session.submit(text: "What next?")
        while session.isWorking { await Task.yield() }

        let transcript = try String(contentsOfFile: path, encoding: .utf8)
        #expect(transcript.contains("The user removed your message to the session"))
        let texts = transcript.split(separator: "\n").compactMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
            .flatMap { $0["message"]?["content"]?.arrayValue ?? [] }.compactMap { $0["text"]?.stringValue }
        let notice = try #require(texts.flatMap(ChildSessionFormats.events(inNotes:)).first)
        #expect(notice.sentence == "You removed this agent's message to Chat before it was read: Schema is final")
        #expect(transcript.contains("What next?"))
        #expect(transcript.split(separator: "\n").count == 3)
    }

    @Test func aReportedMessageAnswersAsSendMessageDoes() async throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        try context.save()
        let parentSession = HeadlessSession(tabID: parent.id, taskID: task.id)
        ChildSessionCoordinator.shared.attach(to: parentSession, task: task, tab: parent)
        defer { ChildSessionCoordinator.shared.tabForgotten(parent.id) }

        let result = try await ControlChildSessionCommands.report(
            .init(child: child.id.uuidString, text: "Need a decision", kind: .message), in: context
        )

        #expect(result.message.hasPrefix("Delivered with the user's next message"))
        #expect(parentSession.userMessagePreamble?()?.wire.plainText.contains(#""event":"message""#) == true)
    }

    @Test func theWireNamesClose() throws {
        guard case .closeChildSession(let close) = try decode(
            #"{"id":"1","command":"child-session.close","parent":"Lead","session_id":"ABC","force":true}"#
        ) else {
            Issue.record("expected child-session.close")
            return
        }
        #expect(close == ChildSessionCloseParams(parent: "Lead", sessionID: "ABC", force: true))
    }

    @Test func theWireNamesMessage() throws {
        guard case .messageChildSession(let message) = try decode(
            #"{"id":"1","command":"child-session.message","parent":"Lead","to":"ABC","message":"Hi","send_now":true}"#
        ) else {
            Issue.record("expected child-session.message")
            return
        }
        #expect(message == ChildSessionMessageParams(parent: "Lead", to: "ABC", message: "Hi", sendNow: true))
    }

    @Test func messageRefusesAnUnrelatedChild() async throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        parent.title = "Lead"
        let other = TaskStore.addTab(to: task, kind: .agent, in: context)
        let stranger = TaskStore.addChildTab(to: task, parent: other, in: context)
        try context.save()

        await #expect(throws: ControlError.self) {
            try await ControlChildSessionCommands.message(
                .init(parent: "Lead", to: stranger.id.uuidString, message: "Hi"), in: context
            )
        }
    }

    @Test func messageToAnIdleChildIsSent() async throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        try context.save()
        let parentSession = HeadlessSession(tabID: parent.id, taskID: task.id)
        ChildSessionCoordinator.shared.attach(to: parentSession, task: task, tab: parent)
        _ = AgentSessionManager.shared.session(for: child.id, taskID: task.id)
        defer {
            TaskStore.closeTab(child, in: context)
            ChildSessionCoordinator.shared.tabForgotten(parent.id)
        }

        let result = try await ControlChildSessionCommands.message(
            .init(parent: parent.id.uuidString, to: child.id.uuidString, message: "Hi"), in: context
        )

        #expect(result.message.hasPrefix("Sent to"))
        #expect(result.childTabID == child.id)
    }

    @Test func closeNeedsASessionID() async throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        parent.title = "Lead"
        try context.save()

        await #expect(throws: ControlError.self) {
            try await ControlChildSessionCommands.close(.init(parent: "Lead"), in: context)
        }
    }

    @Test func startRefusesArgumentsStartSessionWouldRefuse() async throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        parent.title = "Lead"
        try context.save()

        await #expect(throws: ControlError.self) {
            try await ControlChildSessionCommands.start(.init(parent: "Lead", title: "Fix"), in: context)
        }
        #expect(task.tabs.count == 1)
    }

    @Test func reportNeedsAnOpenParent() async throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let orphan = try #require(task.tabs.first)
        try context.save()

        await #expect(throws: ControlError.self) {
            try await ControlChildSessionCommands.report(.init(child: orphan.id.uuidString, text: "Done"), in: context)
        }
    }

    /// The parent has no conversation to resume, so the wake cannot reach it.
    @Test func aWakeThatCannotReachTheParentLeavesTheNoteForTheUser() async throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        try context.save()
        let session = HeadlessSession(tabID: parent.id, taskID: task.id)
        ChildSessionCoordinator.shared.attach(to: session, task: task, tab: parent)
        defer { ChildSessionCoordinator.shared.tabForgotten(parent.id) }

        _ = try await ControlChildSessionCommands.report(.init(child: child.id.uuidString, text: "All green"), in: context)

        let preamble = try #require(session.userMessagePreamble?()?.wire.plainText)
        #expect(preamble.contains("All green"))
        #expect(preamble.contains("<side-sessions-event>"))
    }

    @Test func aChildsMessageToAParentThatCannotWakeSaysItWaitsForTheUser() async throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        try context.save()
        let parentSession = HeadlessSession(tabID: parent.id, taskID: task.id)
        let childSession = HeadlessSession(tabID: child.id, taskID: task.id)
        ChildSessionCoordinator.shared.attach(to: parentSession, task: task, tab: parent)
        ChildSessionCoordinator.shared.attach(to: childSession, task: task, tab: child)
        defer { ChildSessionCoordinator.shared.tabForgotten(parent.id) }
        let server = try #require(childSession.mcpServer)

        let reply = await server.handle(.object([
            "jsonrpc": .string("2.0"), "id": .number(1), "method": .string("tools/call"),
            "params": .object(["name": .string("send_message"), "arguments": .object([
                "to": .string("parent"), "message": .string("Need a decision")
            ])])
        ]))

        let text = reply?["result"]?["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        #expect(text.hasPrefix("Delivered with the user's next message"))
        #expect(parentSession.userMessagePreamble?()?.wire.plainText.contains("Need a decision") == true)
    }

    private final class Lines {
        var all: [String] = []
    }

    private static let result = #"{"type":"result","subtype":"success","is_error":false,"result":"DONE"}"#

    @Test func aMessageQueuedBehindAnInterruptLetsAChildWakeTheParentAgain() async throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        try context.save()
        let session = try #require(AgentSessionManager.shared.session(for: parent.id, taskID: task.id) as? HeadlessSession)
        defer {
            _ = AgentSessionManager.shared.detachSession(for: parent.id)
            ChildSessionCoordinator.shared.tabForgotten(parent.id)
        }
        session.queuedMessageDelivery = { .endOfTurn }
        let lines = Lines()
        session.debugLineSink = { lines.all.append($0) }
        ChildSessionCoordinator.shared.attach(to: session, task: task, tab: parent)
        _ = try await ControlChildSessionCommands.report(.init(child: child.id.uuidString, text: "Earlier", wakes: false), in: context)

        session.submit(text: "first")
        session.submit(text: "second")
        session.interrupt()
        session.handle(try #require(StreamJSONDecoder.decode(line: Self.result)))
        session.handle(try #require(StreamJSONDecoder.decode(line: Self.result)))
        _ = try await ControlChildSessionCommands.report(.init(child: child.id.uuidString, text: "All green"), in: context)

        #expect(lines.all.last?.contains("All green") == true)
        #expect(session.isWorking)
    }

    @Test func hostMessagesTheUserRemovesGoBackToTheParentAsHeldNotes() throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        try context.save()
        let parentSession = HeadlessSession(tabID: parent.id, taskID: task.id)
        let childSession = HeadlessSession(tabID: child.id, taskID: task.id)
        ChildSessionCoordinator.shared.attach(to: parentSession, task: task, tab: parent)
        ChildSessionCoordinator.shared.attach(to: childSession, task: task, tab: child)
        defer { ChildSessionCoordinator.shared.tabForgotten(parent.id) }
        let wake = ChildSessionWakePolicy.Note(childID: child.id, text: "WAKE NOTE", kind: .message)

        parentSession.onHostMessagesReturned?([
            HostMessage(display: [.text("shown")], wire: [.text("WAKE NOTE")], origin: .notes([wake]))
        ], .withdrawnByUser)
        childSession.onHostMessagesReturned?([
            HostMessage(display: [.text("Run the tests")], wire: [.text("framed")], origin: .fromParent(text: "Run the tests"))
        ], .withdrawnByUser)

        let preamble = try #require(parentSession.userMessagePreamble?()?.wire.plainText)
        #expect(preamble.contains("WAKE NOTE"))
        #expect(preamble.contains("removed your message"))
        #expect(preamble.contains("Run the tests"))
    }

    @Test func closingAChildWithAParentsMessageQueuedTellsTheParent() throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        try context.save()
        let parentSession = HeadlessSession(tabID: parent.id, taskID: task.id)
        ChildSessionCoordinator.shared.attach(to: parentSession, task: task, tab: parent)
        let childSession = try #require(AgentSessionManager.shared.session(for: child.id, taskID: task.id) as? HeadlessSession)
        defer {
            _ = AgentSessionManager.shared.detachSession(for: child.id)
            ChildSessionCoordinator.shared.tabForgotten(parent.id)
        }
        childSession.debugLineSink = { _ in }
        childSession.queuedMessageDelivery = { .endOfTurn }
        childSession.submit(text: "busy")
        childSession.submitFromHost(blocks: [.text("framed")], display: [.text("Run the tests")], origin: .fromParent(text: "Run the tests"))

        TaskStore.closeTab(child, in: context)

        let preamble = try #require(parentSession.userMessagePreamble?()?.wire.plainText)
        #expect(preamble.contains("closed the session"))
        #expect(preamble.contains("Run the tests"))
    }

    /// Opens a child of `parent` with a running session holding the
    /// parent's unread message.
    private func childHoldingParentsMessage(of parent: TaskTab, in task: WorkTask) throws -> TaskTab {
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        let childSession = try #require(AgentSessionManager.shared.session(for: child.id, taskID: task.id) as? HeadlessSession)
        childSession.debugLineSink = { _ in }
        childSession.queuedMessageDelivery = { .endOfTurn }
        childSession.submit(text: "busy")
        childSession.submitFromHost(blocks: [.text("framed")], display: [.text("Run the tests")], origin: .fromParent(text: "Run the tests"))
        return child
    }

    @Test(arguments: [false, true])
    func closingAChildsTaskTellsAParentInAnotherTask(deletes: Bool) throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let parentSession = HeadlessSession(tabID: parent.id, taskID: task.id)
        ChildSessionCoordinator.shared.attach(to: parentSession, task: task, tab: parent)
        defer { ChildSessionCoordinator.shared.tabForgotten(parent.id) }
        let child = try childHoldingParentsMessage(of: parent, in: task)
        let elsewhere = TaskStore.createTask(in: context, title: "Elsewhere", siblings: [task])
        #expect(TaskStore.moveTab(child, to: elsewhere))

        if deletes {
            TaskStore.delete(elsewhere, in: context)
        } else {
            TaskStore.archive(elsewhere)
        }

        let preamble = try #require(parentSession.userMessagePreamble?()?.wire.plainText)
        #expect(preamble.contains("closed the session"))
        #expect(preamble.contains("Run the tests"))
    }

    @Test(arguments: [false, true])
    func closingATaskWithParentAndChildDropsTheParentsNotes(deletes: Bool) throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let parentSession = HeadlessSession(tabID: parent.id, taskID: task.id)
        ChildSessionCoordinator.shared.attach(to: parentSession, task: task, tab: parent)
        defer { ChildSessionCoordinator.shared.tabForgotten(parent.id) }
        _ = try childHoldingParentsMessage(of: parent, in: task)

        if deletes {
            TaskStore.delete(task, in: context)
        } else {
            TaskStore.archive(task)
        }

        #expect(parentSession.userMessagePreamble?() == nil)
    }

    @Test func archivingAWorkingChildsTaskReleasesTheParentsBatch() async throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let reporter = TaskStore.addChildTab(to: task, parent: parent, in: context)
        let session = try #require(AgentSessionManager.shared.session(for: parent.id, taskID: task.id) as? HeadlessSession)
        defer {
            _ = AgentSessionManager.shared.detachSession(for: parent.id)
            ChildSessionCoordinator.shared.tabForgotten(parent.id)
        }
        let lines = Lines()
        session.debugLineSink = { lines.all.append($0) }
        ChildSessionCoordinator.shared.attach(to: session, task: task, tab: parent)
        let worker = try childHoldingParentsMessage(of: parent, in: task)
        let elsewhere = TaskStore.createTask(in: context, title: "Elsewhere", siblings: [task])
        #expect(TaskStore.moveTab(worker, to: elsewhere))
        _ = try await ControlChildSessionCommands.report(.init(child: reporter.id.uuidString, text: "All green"), in: context)
        #expect(!lines.all.contains { $0.contains("All green") })

        TaskStore.archive(elsewhere)

        #expect(lines.all.last?.contains("All green") == true)
    }

    @Test func notesRidingAWithdrawnMessageStillWakeTheParent() async throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        let session = try #require(AgentSessionManager.shared.session(for: parent.id, taskID: task.id) as? HeadlessSession)
        defer {
            _ = AgentSessionManager.shared.detachSession(for: parent.id)
            ChildSessionCoordinator.shared.tabForgotten(parent.id)
        }
        let lines = Lines()
        session.debugLineSink = { lines.all.append($0) }
        ChildSessionCoordinator.shared.attach(to: session, task: task, tab: parent)
        session.submit(text: "first")
        _ = try await ControlChildSessionCommands.report(.init(child: child.id.uuidString, text: "All green"), in: context)
        session.sendNow(appending: [.text("second")])
        #expect(lines.all.last?.contains("All green") == true)
        let delivering = try #require(session.deliveringMessages.first)

        session.withdrawDeliveringMessage(id: delivering.id)
        let request = try JSONSerialization.jsonObject(with: Data(try #require(lines.all.last).utf8)) as? [String: Any]
        let requestID = try #require(request?["request_id"] as? String)
        session.handle(try #require(StreamJSONDecoder.decode(
            line: #"{"type":"control_response","response":{"subtype":"success","request_id":""# + requestID + #"","response":{"cancelled":true}}}"#
        )))
        lines.all = []
        session.handle(try #require(StreamJSONDecoder.decode(line: Self.result)))

        #expect(lines.all.last?.contains("All green") == true)
        #expect(lines.all.last?.contains("second") == false)
        #expect(session.isWorking)
    }

    @Test func aQueuedNoteShowsItsEventSummaries() {
        let child = ChildSessionFormats.Participant(sessionID: "C1", title: "Fix", name: "fix")
        let notes = ChildSessionCoordinator.joined([
            .init(childID: UUID(), text: ChildSessionFormats.turnFinishedNote(child: child, text: "Done")),
            .init(childID: UUID(), text: ChildSessionFormats.messageFromChildNote(child: child, text: "Help")),
        ])
        #expect(ChildSessionFormats.summary(ofNotes: notes) == "↳ fix finished a turn: Done\n↳ fix sent a message: Help")
    }

    // MARK: - Proposals

    @Test func theWireNamesTheProposalCommands() throws {
        guard case .proposeChildSession(let propose) = try decode(
            #"{"id":"1","command":"child-session.propose","parent":"Lead","title":"Fix","prompt":"Go","permission_mode":"plan"}"#
        ), case .listChildSessionProposals(let list) = try decode(
            #"{"id":"2","command":"child-session.proposals","parent":"Lead"}"#
        ), case .startChildSessionProposal(let start) = try decode(
            #"{"id":"3","command":"child-session.proposal.start","parent":"Lead","task_id":"task_0000abcd","by":"agent"}"#
        ), case .dismissChildSessionProposal(let dismiss) = try decode(
            #"{"id":"4","command":"child-session.proposal.dismiss","parent":"Lead","task_id":"task_0000abcd","reason":"done"}"#
        ) else {
            Issue.record("expected the four proposal commands")
            return
        }
        #expect(propose == ChildSessionProposeParams(parent: "Lead", title: "Fix", prompt: "Go", permissionMode: "plan"))
        #expect(list == ChildSessionProposalsParams(parent: "Lead"))
        #expect(start == ChildSessionProposalParams(parent: "Lead", taskID: "task_0000abcd", by: .agent))
        #expect(dismiss == ChildSessionProposalParams(parent: "Lead", taskID: "task_0000abcd", reason: "done"))
    }

    @Test func aProposalIsListedThenDismissedWithoutAModel() throws {
        let task = TaskStore.createTask(in: context, title: "Task", siblings: [])
        let parent = try #require(task.tabs.first)
        parent.title = "Lead"
        try context.save()

        let proposed = try ControlChildSessionCommands.propose(.init(parent: "Lead", title: "Fix", prompt: "Go"), in: context)
        let taskID = try #require(proposed.taskID)
        #expect(proposed.message.contains("(task_id: \(taskID))"))
        // Padding the stored JSON shows whether listing writes it back.
        parent.childProposalsJSON = " " + parent.childProposalsJSON
        let stored = parent.childProposalsJSON
        #expect(try ControlChildSessionCommands.proposals(.init(parent: "Lead"), in: context).proposals.map(\.state) == ["pending"])
        #expect(parent.childProposalsJSON == stored)

        _ = try ControlChildSessionCommands.dismissProposal(.init(parent: "Lead", taskID: taskID), in: context)

        let listed = try ControlChildSessionCommands.proposals(.init(parent: "Lead"), in: context).proposals
        #expect(listed.map(\.taskID) == [taskID])
        #expect(listed.map(\.state) == ["dismissed"])
        #expect(throws: ControlError.self) {
            try ControlChildSessionCommands.dismissProposal(.init(parent: "Lead", taskID: taskID), in: context)
        }
        #expect(task.tabs.count == 1)
    }
}
