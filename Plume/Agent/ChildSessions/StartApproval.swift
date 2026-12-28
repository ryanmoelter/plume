import Foundation

/// The user's answer to a child session's start that Plume asked about itself.
nonisolated enum StartApproval: Equatable {
    case allowed
    case denied(String)
    /// The call stopped waiting before the user answered.
    case withdrawn
}

/// A session whose chat can ask the user before its agent starts a child,
/// for a start the provider's CLI didn't ask about.
@MainActor
protocol StartApprovalAsking: AgentSession {
    /// Waits for the answer. An interrupt or the process exiting withdraws the request, as
    /// cancelling the task does.
    func askToStart(_ permission: PendingPermission) async -> StartApproval
}

/// The `askToStart` calls of one session that wait for the user.
@MainActor
final class StartApprovals {
    private static let idPrefix = "plume-start-"
    private var waiting: [String: CheckedContinuation<StartApproval, Never>] = [:]

    static func mintID() -> String { idPrefix + UUID().uuidString.lowercased() }

    /// Whether Plume raised the request, so no CLI waits for its response.
    static func raised(_ permission: PendingPermission) -> Bool { permission.id.hasPrefix(idPrefix) }

    /// Raises the request with `raise` and waits for its answer. Cancelling
    /// the task withdraws it.
    func answer(to id: String, raise: () -> Void) async -> StartApproval {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else { return continuation.resume(returning: .withdrawn) }
                waiting[id] = continuation
                raise()
            }
        } onCancel: {
            Task { @MainActor in self.settle(id, .withdrawn) }
        }
    }

    func settle(_ id: String, _ answer: StartApproval) {
        waiting.removeValue(forKey: id)?.resume(returning: answer)
    }

    func settle(_ id: String, _ decision: PermissionDecision) {
        switch decision {
        case .allow: settle(id, .allowed)
        case .deny(let message): settle(id, .denied(message))
        }
    }

    func withdrawAll() {
        for id in waiting.keys { settle(id, .withdrawn) }
    }
}
