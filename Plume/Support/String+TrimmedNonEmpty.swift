import Foundation

nonisolated extension String {
    /// The string with surrounding whitespace trimmed, or nil when nothing
    /// is left.
    var trimmedNonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
