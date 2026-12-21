#if DEBUG
import AppKit
import Foundation
import SwiftData

/// Names a tab by `tabID` or by a substring of its title, or the frontmost
/// window's selected tab when both are omitted. The rest builds the `result`
/// event the turn ends with; `isError` defaults to false. `exitedMidTurn`
/// instead ends the tab's `claude` process mid-turn, and ignores the rest.
nonisolated struct InjectTurnEndParams: Decodable, Equatable {
    var tabID: UUID?
    var label: String?
    var terminalReason: String?
    var stopReason: String?
    var exitedMidTurn: Bool?
    var isError: Bool?
    var text: String?
    var apiErrorStatus: Int?
    var apiError: String?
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
            stopReason: stopReason,
            terminalReason: terminalReason,
            apiErrorStatus: apiErrorStatus,
            apiError: apiError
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

/// Names a tab as `InjectTurnEndParams` does. `ageMinutes` (default 5, may
/// be fractional) is how long ago the cut-off turn began; `clear` unsets it.
nonisolated struct MarkTurnCutOffParams: Decodable, Equatable {
    var tabID: UUID?
    var label: String?
    var ageMinutes: Double?
    var clear: Bool?
}

/// `turnInFlightSince` in epoch seconds, read back from the marker; nil once cleared.
nonisolated struct MarkTurnCutOffResult: Encodable, Equatable {
    let tabID: UUID
    let turnInFlightSince: Double?
}

/// `injectTurnEnd`: ends a live headless tab's turn with a synthetic `result`
/// handed to `HeadlessSession.handle`, so every recovery banner can be driven
/// without a real usage limit, classifier abort or early stop.
@MainActor
enum ControlTurnRecoveryCommands {
    static func injectTurnEnd(
        _ params: InjectTurnEndParams,
        in context: ModelContext,
        engine: StatusEngine = .shared
    ) async throws -> InjectTurnEndResult {
        let tab = try target(tabID: params.tabID, label: params.label, in: context)
        guard let session = AgentSessionManager.shared.existingSession(for: tab.id) as? HeadlessSession else {
            throw ControlError.unsupported("tab \(tab.id) has no live Claude headless session")
        }
        if params.exitedMidTurn == true {
            if let exiting = session.debugKillMidTurn() {
                await exiting.waitUntilExited()
            } else {
                session.debugBeginTurn()
                session.debugExit(status: 1, errorLine: "claude exited unexpectedly")
            }
            // The exit reaches the session through a main-actor task of its own.
            for _ in 0..<50 where !session.hasExited {
                try await Task.sleep(for: .milliseconds(100))
            }
        } else {
            session.debugBeginTurn()
            session.handle(.result(params.turnResult))
        }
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

    /// Writes or removes the tab's turn-in-flight marker, as a quit mid-turn
    /// leaves it, so the next launch of the app finds a cut-off turn.
    static func markTurnCutOff(
        _ params: MarkTurnCutOffParams,
        in context: ModelContext,
        markers: TurnInFlightMarkers = .shared
    ) async throws -> MarkTurnCutOffResult {
        let tab = try target(tabID: params.tabID, label: params.label, in: context)
        let since = params.clear == true ? nil : Date().addingTimeInterval(-(params.ageMinutes ?? 5) * 60)
        markers.record(since, tabID: tab.id)
        let written = await markers.start(tabID: tab.id)
        return MarkTurnCutOffResult(tabID: tab.id, turnInFlightSince: written?.timeIntervalSince1970)
    }

    private static func target(tabID: UUID?, label: String?, in context: ModelContext) throws -> TaskTab {
        let tasks = try ControlTabCommands.liveTasks(in: context)
        if tabID != nil || label != nil {
            return try ControlTabCommands.tab(id: tabID, label: label, among: tasks)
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
