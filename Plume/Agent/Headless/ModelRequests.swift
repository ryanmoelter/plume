import Foundation

/// Decides which model the picker returns to when the CLI refuses a
/// `set_model`.
///
/// The picker moves optimistically. Replies arrive in request order, so only
/// the latest request's refusal reverts; an older one's would undo a newer
/// choice. The revert goes to the last selection the CLI accepted, since the
/// one showing before the refused request may itself have been refused.
nonisolated struct ModelRequests {
    struct Selection: Equatable {
        var model: AgentModel?
        var requestedID: String?
        var followsDefault = false
        /// False when the model came from a default, so the tab isn't pinned.
        var isUserChosen = false
    }

    private var accepted = Selection()
    private var latestRequestID: String?

    /// Records what the process launched on.
    mutating func confirm(_ selection: Selection) {
        accepted = selection
    }

    /// Records the model `init` reports, which resolves whatever was asked for.
    mutating func confirm(running model: AgentModel?) {
        accepted.model = model
    }

    mutating func didRequest(id: String) {
        latestRequestID = id
    }

    /// A newer choice stands without being asked for, so no refusal still on
    /// its way may undo it.
    mutating func didFailToRequest() {
        latestRequestID = nil
    }

    /// The selection to return to, or nil to keep the one showing.
    mutating func applyReply(requestID: String, selection: Selection, isError: Bool) -> Selection? {
        let isLatest = requestID == latestRequestID
        let previous = accepted
        if isLatest { latestRequestID = nil }
        guard isError else {
            // A reply that doesn't name its model leaves the last known one.
            accepted = selection
            accepted.model = selection.model ?? previous.model
            return nil
        }
        guard isLatest else { return nil }
        // A launch that named no model still has to replace the refused ID.
        var selection = accepted
        selection.requestedID = selection.requestedID ?? selection.model?.id
        return selection
    }
}
