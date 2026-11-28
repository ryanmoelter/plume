import Foundation

/// Which file of a diff a line number counts in.
nonisolated enum DiffSide: String, Hashable, Sendable, Codable {
    /// Line numbers at the base, for lines the change removed.
    case old
    /// Line numbers in the changed file.
    case new
}
