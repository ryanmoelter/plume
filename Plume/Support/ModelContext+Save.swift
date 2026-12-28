import Foundation
import os
import SwiftData

extension ModelContext {
    /// For a save that has nobody to report to. `what` names the change in
    /// the log. A failed save's changes stay in the context for the next one.
    func saveOrLog(_ what: String) {
        do {
            try save()
        } catch {
            Log.app.error("Could not save \(what, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }
}
