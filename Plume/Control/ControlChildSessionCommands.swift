#if DEBUG
import Foundation
import SwiftData

/// `parent` is a tab's UUID, or a substring of its title.
nonisolated struct ChildSessionStartParams: Decodable, Equatable {
    var parent: String?
    var title: String?
    var prompt: String?
    var background: String?
    var name: String?
    var useWorktree: Bool?
    var context: String?
    var provider: String?
    var presentation: String?
    var model: String?
    var effort: String?
    var permissionMode: String?

    private enum CodingKeys: String, CodingKey {
        case parent, title, prompt, background, name, context, provider, presentation, model, effort
        case useWorktree = "use_worktree"
        case permissionMode = "permission_mode"
    }
}

/// `child` is a tab's UUID, or a substring of its title. `wakes` defaults to
/// true; false reports an interrupted turn, which never wakes. `kind`
/// `message` sends `text` as the child's `send_message` to its parent
/// instead, and ignores `wakes`.
nonisolated struct ChildSessionReportParams: Decodable, Equatable {
    enum Kind: String, Decodable {
        case turn
        case message
    }

    var child: String?
    var text: String?
    var wakes: Bool?
    var kind: Kind?
    /// The child's chat message the turn report quotes, or `latest` for its
    /// transcript's last reply.
    var replyID: String?

    private enum CodingKeys: String, CodingKey {
        case child, text, wakes, kind
        case replyID = "reply_id"
    }
}

/// `child-session.propose` and `child-session.offer`: the `start_session`
/// arguments of an `own_initiative` or `offer` call, from `parent`. An offer's
/// `tool_use_id` names the call whose chat row shows the card; without one
/// the offer gets a minted id and no card.
nonisolated struct ChildSessionProposeParams: Decodable, Equatable {
    var parent: String?
    var title: String?
    var prompt: String?
    var background: String?
    var name: String?
    var useWorktree: Bool?
    var context: String?
    var provider: String?
    var presentation: String?
    var model: String?
    var effort: String?
    var permissionMode: String?
    var toolUseID: String?

    private enum CodingKeys: String, CodingKey {
        case parent, title, prompt, background, name, context, provider, presentation, model, effort
        case useWorktree = "use_worktree"
        case permissionMode = "permission_mode"
        case toolUseID = "tool_use_id"
    }
}

/// `child-session.offer.answer`: `answer` is `new_session`, `do_it_here` or
/// `withdraw`.
nonisolated struct ChildSessionOfferAnswerParams: Decodable, Equatable {
    var toolUseID: String?
    var answer: String?

    private enum CodingKeys: String, CodingKey {
        case answer
        case toolUseID = "tool_use_id"
    }
}

/// `child-session.close`: `close_session`'s arguments, from `parent`.
nonisolated struct ChildSessionCloseParams: Decodable, Equatable {
    var parent: String?
    var sessionID: String?
    var force: Bool?

    private enum CodingKeys: String, CodingKey {
        case parent, force
        case sessionID = "session_id"
    }
}

/// `child-session.message`: `send_message`'s arguments, from `parent`, to the
/// child `to`.
nonisolated struct ChildSessionMessageParams: Decodable, Equatable {
    var parent: String?
    var to: String?
    var message: String?
    var sendNow: Bool?

    private enum CodingKeys: String, CodingKey {
        case parent, to, message
        case sendNow = "send_now"
    }
}

nonisolated struct ChildSessionOffersResult: Encodable, Equatable {
    struct Entry: Encodable, Equatable {
        let toolUseID: String
        let title: String
        /// `ChildSessionOfferCardState.word`.
        let state: String
        let failure: String?
        let result: String?
    }

    let parentTabID: UUID
    let offers: [Entry]
}

/// `child-session.proposal.start` and `.dismiss`. `by` is `user` (default),
/// as from the card, or `agent`, as from the parent's own tool call.
nonisolated struct ChildSessionProposalParams: Decodable, Equatable {
    enum Actor: String, Decodable {
        case user
        case agent
    }

    var parent: String?
    var taskID: String?
    var reason: String?
    var by: Actor?

    private enum CodingKeys: String, CodingKey {
        case parent, reason, by
        case taskID = "task_id"
    }
}

nonisolated struct ChildSessionProposalsParams: Decodable, Equatable {
    var parent: String?
}

nonisolated struct AgentMessageWaitParams: Decodable, Equatable {
    var from: String?
    var to: String?
    var text: String?
    var quiet: Bool?
    /// A sample quota alert instead of a message, which needs no `from` or `text`.
    var alert: Bool?
    var kind: Kind?
    /// Backs `from` with a fake agent, so what Plume tells it shows in its chat.
    var fakeSender: Bool?

    enum Kind: String, Decodable {
        case message
        /// The turn report of `from`, a child session of `to`.
        case report
        /// The note that the user started `from` from a proposal of `to`.
        case started
    }

    enum CodingKeys: String, CodingKey {
        case from, to, text, quiet, alert, kind
        case fakeSender = "fake_sender"
    }
}

nonisolated struct ChildSessionResult: Encodable, Equatable {
    let parentTabID: UUID
    let childTabID: UUID?
    let message: String
    var taskID: String?
}

nonisolated struct ChildSessionList: Encodable, Equatable {
    struct Entry: Encodable, Equatable {
        let sessionID: UUID
        let title: String
        let provider: String
        let presentation: String
        let working: Bool
        let pendingPermissions: Int
    }

    let parentTabID: UUID
    let children: [Entry]
}

nonisolated struct ChildSessionProposalsResult: Encodable, Equatable {
    struct Entry: Encodable, Equatable {
        let taskID: String
        let title: String
        let presentation: String
        let name: String?
        /// `pending`, `started`, `dismissed` or `expired`.
        let state: String
        let startedSessionID: String?
        let createdAt: Date
    }

    let parentTabID: UUID
    let proposals: [Entry]
}

/// `child-session.*`: start a child session as if the parent's agent had
/// called `start_session`, report a turn as if a child had finished one, and
/// propose, list, start and dismiss proposals, without a model in the loop.
@MainActor
enum ControlChildSessionCommands {
    static func list(_ params: ChildSessionProposalsParams, in context: ModelContext) throws -> ChildSessionList {
        let parent = try tab(params.parent, in: context)
        func entry(_ child: TaskTab, presentation: String) -> ChildSessionList.Entry {
            let session = AgentSessionManager.shared.existingSession(for: child.id)
            return .init(
                sessionID: child.id, title: TitleStore.shared.chipTitle(for: child),
                provider: child.provider.rawValue, presentation: presentation,
                working: session?.isWorking == true || (session as? CodexSession)?.hasPendingParentBrief == true,
                pendingPermissions: session?.pendingPermissions.count ?? 0
            )
        }
        let tabs = TaskStore.openChildren(of: parent).map { entry($0, presentation: "tab") }
        let agents = PlumeSubagentStore.shared.children(of: parent.id).map { entry($0, presentation: "subagent") }
        return ChildSessionList(parentTabID: parent.id, children: tabs + agents)
    }

    static func start(_ params: ChildSessionStartParams, in context: ModelContext) async throws -> ChildSessionResult {
        let parent = try tab(params.parent, in: context)
        var arguments: [String: JSONValue] = ["initiation": .string(StartSessionRequest.Initiation.userAsked.rawValue)]
        for (key, value) in [
            ("title", params.title), ("prompt", params.prompt), ("background", params.background),
            ("name", params.name), ("context", params.context), ("provider", params.provider),
            ("presentation", params.presentation), ("model", params.model), ("effort", params.effort),
            ("permission_mode", params.permissionMode)
        ] {
            if let value { arguments[key] = .string(value) }
        }
        if let useWorktree = params.useWorktree { arguments["use_worktree"] = .bool(useWorktree) }
        let request: StartSessionRequest
        switch StartSessionRequest.parse(arguments) {
        case .success(let parsed): request = parsed
        case .failure(let error): throw ControlError.badParams(error.message)
        }
        // A driver stands in for the agent, not the user, so it approves
        // nothing, and a start that has to ask waits for the card.
        switch await ChildSessionCoordinator.shared.startSession(request, from: parent) {
        case .success(let message):
            let childID = ChildSessionFormats.startedSession(in: message).flatMap { UUID(uuidString: $0.sessionID) }
            return ChildSessionResult(parentTabID: parent.id, childTabID: childID, message: message)
        case .failure(let error):
            throw ControlError.badParams(error.message)
        }
    }

    static func report(_ params: ChildSessionReportParams, in context: ModelContext) async throws -> ChildSessionResult {
        let agent = params.child.flatMap(UUID.init(uuidString:)).flatMap { PlumeSubagentStore.shared.child(id: $0) }
        let child = try agent ?? tab(params.child, in: context)
        guard let parent = ChildSessionCoordinator.shared.parent(of: child) else {
            throw ControlError.notFound("an open parent of tab \(child.id)")
        }
        guard let text = params.text else { throw ControlError.badParams("child-session.report needs text") }
        switch params.kind ?? .turn {
        case .turn:
            let replyID = try params.replyID.map { try resolvedReplyID($0, of: child) }
            ChildSessionCoordinator.shared.simulateTurnFinished(
                in: child, text: text, wakes: params.wakes ?? true, replyID: replyID
            )
            return ChildSessionResult(parentTabID: parent.id, childTabID: child.id, message: "reported")
        case .message:
            switch await ChildSessionCoordinator.shared.simulateMessageToParent(from: child, text: text) {
            case .success(let message): return ChildSessionResult(parentTabID: parent.id, childTabID: child.id, message: message)
            case .failure(let error): throw ControlError.badParams(error.message)
            }
        }
    }

    private static func resolvedReplyID(_ reference: String, of child: TaskTab) throws -> String {
        guard reference == "latest" else { return reference }
        let transcript = switch child.provider {
        case .claudeCode: TranscriptStore.shared.transcript(forTab: child.id)
        case .codex: CodexItemStore.shared.transcript(forTab: child.id)
        case .antigravity: AntigravityItemStore.shared.transcript(forTab: child.id)
        }
        let messages = transcript?.messages ?? []
        let reply = messages.last { message in
            message.role == .assistant && message.blocks.contains { if case .markdown = $0 { true } else { false } }
        }
        guard let reply else {
            throw ControlError.notFound("a reply in tab \(child.id)'s transcript")
        }
        return reply.id
    }

    /// Stands in for the user sending a message in `parent`: the held notes
    /// that message would carry in front are taken and count as sent, but
    /// reach no CLI.
    static func takeHeld(_ params: ChildSessionProposalsParams, in context: ModelContext) throws -> ChildSessionResult {
        let parent = try tab(params.parent, in: context)
        let taken = ChildSessionCoordinator.shared.simulateUserMessage(in: parent)
        return ChildSessionResult(parentTabID: parent.id, childTabID: nil, message: taken ?? "")
    }

    /// Leaves a `plume agent message`, a child session's note or a quota alert
    /// waiting for `to`, which needs no running turn. The result's parent is the recipient.
    static func waitAgentMessage(_ params: AgentMessageWaitParams, in context: ModelContext) throws -> ChildSessionResult {
        let recipient = try tab(params.to, in: context)
        let isQuiet = params.quiet ?? false
        let sender: TaskTab?
        let note: ChildSessionWakePolicy.Note
        if params.alert == true {
            sender = nil
            note = sampleQuotaAlert(for: recipient)
        } else {
            let from = try tab(params.from, in: context)
            sender = from
            let kind = params.kind ?? .message
            guard kind == .message || from.parentTabID == recipient.id else {
                throw ControlError.badParams("kind \(kind.rawValue) needs a child session of the recipient as from")
            }
            func text() throws -> String {
                guard let text = params.text else { throw ControlError.badParams("agent-message.wait needs text") }
                return text
            }
            note = switch kind {
            case .message: AgentMessaging.note(try text(), from: from, to: recipient, isQuiet: isQuiet)
            case .report: ChildSessionCoordinator.shared.simulatedReport(try text(), from: from)
            case .started: ChildSessionCoordinator.shared.simulatedStart(of: from)
            }
            if params.fakeSender == true { try ControlFakeAgent.attach(to: from) }
        }
        ChildSessionCoordinator.shared.simulateWaiting(note, for: recipient, isQuiet: isQuiet)
        return ChildSessionResult(parentTabID: recipient.id, childTabID: sender?.id, message: isQuiet ? "held" : "queued")
    }

    private static func sampleQuotaAlert(for recipient: TaskTab) -> ChildSessionWakePolicy.Note {
        let alert = QuotaWatch.Alert(
            windowID: "5h", label: "5h", percent: 90, resetsAt: .now.addingTimeInterval(2 * 60 * 60), threshold: 90
        )
        return .init(
            childID: nil,
            text: ChildSessionFormats.quotaAlertNote([alert], provider: recipient.provider.quotaName, now: .now),
            kind: .fromOutside, quotaWindows: [alert.windowID], waitingID: UUID()
        )
    }

    static func propose(_ params: ChildSessionProposeParams, in context: ModelContext) throws -> ChildSessionResult {
        let parent = try tab(params.parent, in: context)
        let request = try request(params, initiation: .ownInitiative)
        switch ChildSessionCoordinator.shared.propose(request, from: parent) {
        case .success(let proposal):
            let message = ChildSessionFormats.proposed(title: proposal.title, taskID: proposal.id)
            return ChildSessionResult(parentTabID: parent.id, childTabID: nil, message: message, taskID: proposal.id)
        case .failure(let error):
            throw ControlError.badParams(error.message)
        }
    }

    static func proposals(_ params: ChildSessionProposalsParams, in context: ModelContext) throws -> ChildSessionProposalsResult {
        let parent = try tab(params.parent, in: context)
        let now = Date.now
        let store = ChildSessionCoordinator.shared.proposals(of: parent, now: now)
        return ChildSessionProposalsResult(parentTabID: parent.id, proposals: store.proposals.map { proposal in
            let state = switch store.cardState(id: proposal.id, now: now) {
            case .pending: "pending"
            case .started: "started"
            case .dismissed: "dismissed"
            case .expired: "expired"
            case .elsewhere: "elsewhere"
            }
            return .init(
                taskID: proposal.id, title: proposal.title, presentation: proposal.presentation ?? "tab",
                name: proposal.name, state: state,
                startedSessionID: proposal.startedSessionID, createdAt: proposal.createdAt
            )
        })
    }

    static func startProposal(_ params: ChildSessionProposalParams, in context: ModelContext) async throws -> ChildSessionResult {
        let parent = try tab(params.parent, in: context)
        guard let taskID = params.taskID else { throw ControlError.badParams("name the proposal by its task_id") }
        let byUser = (params.by ?? .user) == .user
        let request = try? ChildSessionProposalStore(json: parent.childProposalsJSON).proposal(id: taskID)?.request().get()
        let shown = byUser ? request.map { ChildSessionCoordinator.shared.terms(for: $0, from: parent) } : nil
        switch await ChildSessionCoordinator.shared.startProposal(taskID, from: parent, byUser: byUser, showing: shown) {
        case .success(let message):
            let sessionID = ChildSessionProposalStore(json: parent.childProposalsJSON).proposal(id: taskID)?.startedSessionID
            return ChildSessionResult(
                parentTabID: parent.id, childTabID: sessionID.flatMap(UUID.init(uuidString:)), message: message, taskID: taskID
            )
        case .failure(let error):
            throw ControlError.badParams(error.message)
        }
    }

    static func dismissProposal(_ params: ChildSessionProposalParams, in context: ModelContext) throws -> ChildSessionResult {
        let parent = try tab(params.parent, in: context)
        guard let taskID = params.taskID else { throw ControlError.badParams("name the proposal by its task_id") }
        let byUser = (params.by ?? .user) == .user
        switch ChildSessionCoordinator.shared.dismissProposal(taskID, reason: params.reason, from: parent, byUser: byUser) {
        case .success(let message):
            return ChildSessionResult(parentTabID: parent.id, childTabID: nil, message: message, taskID: taskID)
        case .failure(let error):
            throw ControlError.badParams(error.message)
        }
    }

    /// Raises the card and returns at once. The call's answer lands in
    /// `child-session.offers` once the offer is answered.
    static func offer(_ params: ChildSessionProposeParams, in context: ModelContext) throws -> ChildSessionResult {
        let parent = try tab(params.parent, in: context)
        let request = try request(params, initiation: .offer)
        let toolUseID = params.toolUseID ?? ChildSessionCoordinator.mintOfferID()
        let coordinator = ChildSessionCoordinator.shared
        if let refusal = coordinator.raiseOffer(request, from: parent, toolUseID: toolUseID) {
            throw ControlError.badParams(refusal.message)
        }
        let waiting = Task { _ = await coordinator.awaitOffer(request, from: parent, toolUseID: toolUseID) }
        ChildSessionOfferBoard.shared.own(waiting, for: toolUseID)
        return ChildSessionResult(parentTabID: parent.id, childTabID: nil, message: "offered", taskID: toolUseID)
    }

    static func offers(_ params: ChildSessionProposalsParams, in context: ModelContext) throws -> ChildSessionOffersResult {
        let parent = try tab(params.parent, in: context)
        let entries = ChildSessionOfferBoard.shared.offers
            .filter { $0.value.parentTabID == parent.id }
            .sorted { $0.key < $1.key }
            .map { id, offer in
                ChildSessionOffersResult.Entry(
                    toolUseID: id, title: offer.request.title, state: offer.state.word,
                    failure: offer.failure, result: offer.result
                )
            }
        return ChildSessionOffersResult(parentTabID: parent.id, offers: entries)
    }

    static func answerOffer(_ params: ChildSessionOfferAnswerParams, in context: ModelContext) throws -> ChildSessionResult {
        guard let toolUseID = params.toolUseID else { throw ControlError.badParams("name the offer by its tool_use_id") }
        guard let answer = params.answer.flatMap(ChildSessionOfferAction.init(rawValue:)) else {
            throw ControlError.badParams("answer is new_session, do_it_here or withdraw")
        }
        let board = ChildSessionOfferBoard.shared
        guard let offer = board.offer(toolUseID) else { throw ControlError.notFound("an offer \(toolUseID)") }
        guard offer.state == .pending || (answer == .withdraw && offer.result == nil) else {
            throw ControlError.badParams("the offer is \(offer.state.word), not pending")
        }
        let parent = TaskStore.openTab(offer.parentTabID, in: context)
        board.answer(
            toolUseID, answer,
            showing: parent.map { ChildSessionCoordinator.shared.terms(for: offer.request, from: $0) }
        )
        return ChildSessionResult(parentTabID: offer.parentTabID, childTabID: nil, message: "answered", taskID: toolUseID)
    }

    static func close(_ params: ChildSessionCloseParams, in context: ModelContext) async throws -> ChildSessionResult {
        let parent = try tab(params.parent, in: context)
        var arguments: [String: JSONValue] = [:]
        if let sessionID = params.sessionID { arguments["session_id"] = .string(sessionID) }
        if let force = params.force { arguments["force"] = .bool(force) }
        let request: CloseSessionRequest
        switch CloseSessionRequest.parse(arguments) {
        case .success(let parsed): request = parsed
        case .failure(let error): throw ControlError.badParams(error.message)
        }
        switch await ChildSessionCoordinator.shared.closeSession(request, from: parent) {
        case .success(let message):
            return ChildSessionResult(parentTabID: parent.id, childTabID: UUID(uuidString: request.sessionID), message: message)
        case .failure(let error):
            throw ControlError.badParams(error.message)
        }
    }

    static func message(_ params: ChildSessionMessageParams, in context: ModelContext) async throws -> ChildSessionResult {
        let parent = try tab(params.parent, in: context)
        var arguments: [String: JSONValue] = [:]
        if let to = params.to { arguments["to"] = .string(to) }
        if let message = params.message { arguments["message"] = .string(message) }
        if let sendNow = params.sendNow { arguments["send_now"] = .bool(sendNow) }
        let request: SendMessageRequest
        switch SendMessageRequest.parse(arguments) {
        case .success(let parsed): request = parsed
        case .failure(let error): throw ControlError.badParams(error.message)
        }
        switch await ChildSessionCoordinator.shared.simulateMessage(request, from: parent) {
        case .success(let message):
            return ChildSessionResult(parentTabID: parent.id, childTabID: UUID(uuidString: request.to), message: message)
        case .failure(let error):
            throw ControlError.badParams(error.message)
        }
    }

    private static func request(
        _ params: ChildSessionProposeParams, initiation: StartSessionRequest.Initiation
    ) throws -> StartSessionRequest {
        var arguments: [String: JSONValue] = ["initiation": .string(initiation.rawValue)]
        for (key, value) in [
            ("title", params.title), ("prompt", params.prompt), ("background", params.background),
            ("name", params.name), ("context", params.context), ("provider", params.provider), ("model", params.model),
            ("presentation", params.presentation), ("effort", params.effort), ("permission_mode", params.permissionMode)
        ] {
            if let value { arguments[key] = .string(value) }
        }
        if let useWorktree = params.useWorktree { arguments["use_worktree"] = .bool(useWorktree) }
        switch StartSessionRequest.parse(arguments) {
        case .success(let parsed): return parsed
        case .failure(let error): throw ControlError.badParams(error.message)
        }
    }

    private static func tab(_ reference: String?, in context: ModelContext) throws -> TaskTab {
        guard let reference, !reference.isEmpty else { throw ControlError.badParams("name the tab by its ID or title") }
        let tasks = try ControlTabCommands.liveTasks(in: context)
        if let id = UUID(uuidString: reference) {
            return try ControlTabCommands.tab(id: id, label: nil, among: tasks)
        }
        return try ControlTabCommands.tab(id: nil, label: reference, among: tasks)
    }
}
#endif
