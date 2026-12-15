#if DEBUG
import AppKit
import Foundation
import SwiftData

/// Names a tab by `tabID` or by a substring of its title, or the frontmost
/// window's selected tab when both are omitted. The rest builds the `result`
/// event the turn ends with; `isError` defaults to false.
nonisolated struct InjectTurnEndParams: Decodable, Equatable {
    var tabID: UUID?
    var label: String?
    var terminalReason: String?
    var isError: Bool?
    var text: String?
    var apiErrorStatus: Int?
    var denials: [Denial]?

    nonisolated struct Denial: Decodable, Equatable {
        var toolName: String
        var toolUseID: String?
        var input: [String: JSONValue]?
    }

    var turnResult: TurnResult {
        let isError = isError ?? false
        return TurnResult(
            subtype: isError ? "error_during_execution" : "success",
            isError: isError,
            text: text,
            totalCostUSD: nil,
            contextWindow: nil,
            inputTokens: nil,
            cacheReadInputTokens: nil,
            cacheCreationInputTokens: nil,
            outputTokens: nil,
            permissionDenials: (denials ?? []).map {
                PermissionDenial(toolName: $0.toolName, toolUseID: $0.toolUseID, input: $0.input ?? [:])
            },
            terminalReason: terminalReason,
            apiErrorStatus: apiErrorStatus
        )
    }
}

/// `recovery` is the banner's control value, nil when the turn end showed none.
nonisolated struct InjectTurnEndResult: Encodable, Equatable {
    let tabID: UUID
    let status: String
    let lastError: String?
    let recovery: String?
    let autoContinueAt: Double?
}

/// `injectTurnEnd`: ends a live headless tab's turn with a synthetic `result`,
/// through the same path a streamed one takes, so every recovery banner can be
/// driven without a real usage limit or classifier abort.
@MainActor
enum ControlTurnRecoveryCommands {
    static func injectTurnEnd(
        _ params: InjectTurnEndParams,
        in context: ModelContext,
        engine: StatusEngine = .shared
    ) async throws -> InjectTurnEndResult {
        let tab = try target(params, in: context)
        guard let session = AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession else {
            throw ControlError.unsupported("tab \(tab.id) has no live Claude headless session")
        }
        session.handle(.result(params.turnResult))
        await UsageInjection.settle(NSApp.windows)
        let recovery = session.turnRecovery
        return InjectTurnEndResult(
            tabID: tab.id,
            status: engine.status(forTab: tab.id).rawValue,
            lastError: session.lastError,
            recovery: recovery.reason.map { TurnRecoveryText.controlValue($0, autoContinueAt: recovery.autoContinueAt) },
            autoContinueAt: recovery.autoContinueAt?.timeIntervalSince1970
        )
    }

    private static func target(_ params: InjectTurnEndParams, in context: ModelContext) throws -> TaskTab {
        let tasks = try ControlTabCommands.liveTasks(in: context)
        if params.tabID != nil || params.label != nil {
            return try ControlTabCommands.tab(id: params.tabID, label: params.label, among: tasks)
        }
        guard let taskID = CLICommandHandler.shared.frontmostWindow?.selectedTaskID(),
              let task = tasks.first(where: { $0.id == taskID })
        else { throw ControlError.notFound("a selected task") }
        guard let tab = task.orderedTabs.first(where: { $0.id == task.selectedTabID }) ?? task.orderedTabs.first
        else { throw ControlError.notFound("a tab in the selected task") }
        return tab
    }
}
#endif
