import Foundation

/// A `close_session` call's arguments, validated.
nonisolated struct CloseSessionRequest: Equatable {
    var sessionID: String
    /// Interrupts a running turn before closing, instead of refusing.
    var force = false

    static func parse(_ arguments: [String: JSONValue]) -> Result<CloseSessionRequest, ChildSessionError> {
        guard let id = arguments["session_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
            return .failure(.invalid("session_id is required"))
        }
        return .success(CloseSessionRequest(sessionID: id, force: arguments["force"]?.boolValue ?? false))
    }
}
