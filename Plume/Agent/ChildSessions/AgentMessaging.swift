import Foundation
import SwiftData

/// `plume agent list` and `plume agent message`: text one agent tab sends
/// another, related or not. `ChildSessionCoordinator` decides when it
/// arrives. `docs/child-sessions.md` is the reference.
@MainActor
struct AgentMessaging {
    var context: ModelContext
    var coordinator: ChildSessionCoordinator = .shared

    nonisolated enum Refusal: Error, Equatable {
        case noOpenWindow
        case noCallingAgent
        case unknownAgent(String)
        /// Several agents share the name.
        case ambiguous(String, [Match])
        case messagesItself
        case cannotReceive(name: String, Obstacle)

        struct Match: Equatable {
            let id: UUID
            let task: String
        }

        var message: String { message(for: .commandLine) }

        func message(for surface: AgentCommandSurface) -> String {
            switch self {
            case .noOpenWindow:
                return "Plume has no open window"
            case .noCallingAgent:
                return "not called from an open Plume agent tab, so there is no agent to send this from"
            case .unknownAgent(let reference):
                return "no open agent is called \"\(reference)\"; \(surface.listAgents)"
            case .ambiguous(let name, let matches):
                let lines = matches.map { "\n  \($0.id.uuidString)  task: \($0.task)" }.joined()
                return "\(matches.count) agents are called \"\(name)\"; use an id:\(lines)"
            case .messagesItself:
                return "that is this agent; an agent can't message itself"
            case .cannotReceive(let name, let obstacle):
                return "\"\(name)\" can't receive messages: \(obstacle.reason)"
            }
        }
    }

    /// Why nothing can reach a tab's agent.
    nonisolated enum Obstacle: Equatable {
        case terminalTransport
        case noConversation

        @MainActor init?(of tab: TaskTab) {
            if tab.transport != .headless {
                self = .terminalTransport
            } else if !HostMessageDelivery.canReach(tab) {
                self = .noConversation
            } else {
                return nil
            }
        }

        var reason: String {
            switch self {
            case .terminalTransport: "it runs in a terminal"
            case .noConversation: "it has no conversation to resume"
            }
        }
    }

    func list(calledFrom callerID: UUID?) -> [AgentListing] {
        agents().map { tab, task in
            let status = StatusEngine.shared.agentStatus(forTab: tab.id)
            let obstacle = Obstacle(of: tab)
            return AgentListing(
                id: tab.id,
                name: TitleStore.shared.chipTitle(for: tab),
                provider: tab.provider.rawValue,
                task: TitleStore.shared.displayTitle(for: task),
                taskID: task.id,
                status: status.rawValue,
                statusLabel: status.label,
                isCaller: tab.id == callerID,
                canReceive: obstacle == nil && tab.id != callerID,
                reason: obstacle?.reason ?? (tab.id == callerID ? AgentListing.isCallerReason : nil)
            )
        }
    }

    /// What Plume knows of who asks to send.
    nonisolated enum Caller: Equatable {
        /// `CLIRequest.MessageAgent.tabID` is only a claim.
        case unverified
        case agent
        /// One that `CLIRequest.MessageAgent.tabID`'s agent started.
        case subagent
        /// A Codex tool call, which `CodexAgentTools.decide` let through.
        case codexTool
    }

    func send(_ request: CLIRequest.MessageAgent, by caller: Caller) -> Result<AgentMessageReceipt, Refusal> {
        let agents = agents().map(\.tab)
        guard let sender = agents.first(where: { $0.id == request.tabID }) else { return .failure(.noCallingAgent) }
        let recipient: TaskTab
        switch resolve(request.to, among: agents) {
        case .success(let found): recipient = found
        case .failure(let refusal): return .failure(refusal)
        }
        guard recipient.id != sender.id else { return .failure(.messagesItself) }
        let name = TitleStore.shared.chipTitle(for: recipient)
        if let obstacle = Obstacle(of: recipient) { return .failure(.cannotReceive(name: name, obstacle)) }

        // The policy forgets an interrupt when Plume quits; the status does not.
        let isInterrupted = StatusEngine.shared.ownStatus(forTab: recipient.id) == .interrupted
        let isRecipientLimited = RecipientAccess(of: recipient) == .limited
        let isSenderLimited = isLimited(sender, as: caller)
        // The user, or the sender's own access, already let a Codex tool's
        // message through to the access the recipient has now.
        let needsUser = !isRecipientLimited && isSenderLimited && caller != .codexTool
        var note = Self.note(request.text, from: sender, to: recipient, isQuiet: request.quiet, isVerified: caller != .unverified)
        note.needsUser = needsUser
        note.isFromLimitedSender = isSenderLimited && (isRecipientLimited || needsUser)
        let delivery = coordinator.deliver(note, to: recipient, wakes: !request.quiet && !isInterrupted && !needsUser)
        let isHeld = delivery == .heldForUser && !needsUser
        return .success(AgentMessageReceipt(
            id: recipient.id, name: name, delivery: .init(delivery),
            holdReason: isHeld ? holdReason(for: recipient, isInterrupted: isInterrupted, isQuiet: request.quiet) : nil,
            needsUser: needsUser ? true : nil
        ))
    }

    /// Whether the sender might have to ask the user for something. Only its
    /// messages to an agent that isn't limited wait for the user, so one in
    /// Manual still wakes one in Auto or Accept Edits.
    private func isLimited(_ sender: TaskTab, as caller: Caller) -> Bool {
        // Neither the secret nor the tool call says which subagent it is.
        let subagents = PlumeSubagentStore.shared.children(of: sender.id)
        let areSubagentsUnrestricted = subagents.allSatisfy(RecipientAccess.isSurelyUnrestricted)
        return switch caller {
        case .unverified: true
        case .agent: !RecipientAccess.isSurelyUnrestricted(sender)
        case .subagent: subagents.isEmpty || !areSubagentsUnrestricted
        case .codexTool: !RecipientAccess.isSurelyUnrestricted(sender) || !areSubagentsUnrestricted
        }
    }

    func recipient(_ reference: String) -> Result<TaskTab, Refusal> {
        resolve(reference, among: agents().map(\.tab))
    }

    static func note(
        _ text: String, from sender: TaskTab, to recipient: TaskTab, isQuiet: Bool, isVerified: Bool = true
    ) -> ChildSessionWakePolicy.Note {
        let isChild = isVerified && sender.parentTabID == recipient.id
        let relation: ChildSessionFormats.SenderRelation = if !isVerified {
            .unverified
        } else if recipient.parentTabID == sender.id {
            .parent
        } else {
            isChild ? .child : .unrelated
        }
        let note = ChildSessionFormats.messageFromAgentNote(
            sender: .init(
                sessionID: ChildSessionCoordinator.sessionID(of: sender),
                title: TitleStore.shared.chipTitle(for: sender),
                name: nil
            ),
            relation: relation,
            canReply: Obstacle(of: sender) == nil,
            recipient: recipient.provider,
            text: text
        )
        return .init(
            childID: isVerified ? sender.id : nil, text: note, kind: isChild ? .message : .fromOutside, waitingID: UUID(), isQuiet: isQuiet
        )
    }

    /// An interrupt comes before the `--quiet` the sender chose, which it
    /// can't see. A plan comes after, because its answer lets go only of a
    /// message that wakes. Nil when the message should have woken the
    /// recipient and Plume couldn't reach it.
    private func holdReason(for recipient: TaskTab, isInterrupted: Bool, isQuiet: Bool) -> AgentHoldReason? {
        if isInterrupted || coordinator.isInterrupted(recipient) { return .stoppedByUser }
        if isQuiet { return .quiet }
        return coordinator.awaitsPlanAnswer(recipient) ? .planAwaitsAnswer : nil
    }

    /// An ID, else a whole name in any case. Never a prefix, so a message
    /// can't land on an agent whose name only starts the same.
    private func resolve(_ reference: String, among agents: [TaskTab]) -> Result<TaskTab, Refusal> {
        let reference = reference.trimmingCharacters(in: .whitespacesAndNewlines)
        if let id = UUID(uuidString: reference) {
            return agents.first { $0.id == id }.map { .success($0) } ?? .failure(.unknownAgent(reference))
        }
        let named = agents.filter {
            TitleStore.shared.chipTitle(for: $0).trimmingCharacters(in: .whitespacesAndNewlines)
                .compare(reference, options: .caseInsensitive) == .orderedSame
        }
        guard let only = named.first else { return .failure(.unknownAgent(reference)) }
        guard named.count == 1 else {
            return .failure(.ambiguous(reference, named.map { .init(id: $0.id, task: $0.task.map(TitleStore.shared.displayTitle(for:)) ?? "") }))
        }
        return .success(only)
    }

    /// The open agent tabs, in sidebar order.
    private func agents() -> [(tab: TaskTab, task: WorkTask)] {
        let tasks = (try? context.fetch(FetchDescriptor<WorkTask>(predicate: #Predicate { !$0.isArchived }))) ?? []
        return tasks
            .sorted { ($0.group?.orderIndex ?? -1, $0.orderIndex) < ($1.group?.orderIndex ?? -1, $1.orderIndex) }
            .flatMap { task in
                task.orderedLiveTabs.filter { $0.kind == .agent && !$0.isPlumeSubagent }.map { (tab: $0, task: task) }
            }
    }
}

private extension AgentDeliveryState {
    init(_ delivery: ChildSessionFormats.Delivery) {
        self = switch delivery {
        case .sent, .sentNow: .sent
        case .wakingShortly: .soon
        case .queued, .queuedNotSentNow: .queued
        case .heldForUser: .held
        }
    }
}

extension CLICommandHandler {
    func listAgents(_ params: CLIRequest.ListAgents) -> CLIResponse {
        guard let messaging = agentMessaging else { return .failure(AgentMessaging.Refusal.noOpenWindow.message) }
        var response = CLIResponse.success
        response.agents = messaging.list(calledFrom: params.tabID)
        return response
    }

    func messageAgent(_ params: CLIRequest.MessageAgent, surface: AgentCommandSurface = .commandLine) -> CLIResponse {
        guard let messaging = agentMessaging else { return .failure(AgentMessaging.Refusal.noOpenWindow.message) }
        let caller: AgentMessaging.Caller = switch surface {
        case .codexTool: .codexTool
        case .commandLine:
            switch CLITabSecret.holder(of: params.secret, for: params.tabID) {
            case .tab: .agent
            case .subagent: .subagent
            case nil: .unverified
            }
        }
        switch messaging.send(params, by: caller) {
        case .success(let receipt):
            var response = CLIResponse.success
            response.agentReceipt = receipt
            return response
        case .failure(let refusal):
            return .failure(refusal.message(for: surface))
        }
    }

    /// The open agent a message to `reference` would reach.
    func messageRecipient(_ reference: String) -> Result<TaskTab, AgentMessaging.Refusal> {
        agentMessaging?.recipient(reference) ?? .failure(.noOpenWindow)
    }

    private var agentMessaging: AgentMessaging? {
        (modelContext ?? frontmostWindow?.context).map { AgentMessaging(context: $0, coordinator: agentCoordinator) }
    }
}
