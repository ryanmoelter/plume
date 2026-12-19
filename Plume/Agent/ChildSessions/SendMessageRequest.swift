import Foundation

/// A `send_message` call's arguments, validated.
nonisolated struct SendMessageRequest: Equatable {
    var to: String
    var message: String
    /// Delivers to a working child after its current tool call. A child's
    /// message to its parent ignores it.
    var sendNow = false

    static func parse(_ arguments: [String: JSONValue]) -> Result<SendMessageRequest, ChildSessionError> {
        guard let to = arguments["to"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !to.isEmpty else {
            return .failure(.invalid("to is required"))
        }
        guard let message = arguments["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !message.isEmpty
        else { return .failure(.invalid("message is required")) }
        return .success(SendMessageRequest(to: to, message: message, sendNow: arguments["send_now"]?.boolValue ?? false))
    }

    /// What the result says for a message to a child. `working` is whether
    /// the child was mid-turn when it was sent, and `sentNow` whether the
    /// running turn took it.
    static func delivery(working: Bool, sendNow: Bool, sentNow: Bool) -> ChildSessionFormats.Delivery {
        guard working else { return .sent }
        guard sendNow else { return .queued }
        return sentNow ? .sentNow : .queuedNotSentNow
    }
}
