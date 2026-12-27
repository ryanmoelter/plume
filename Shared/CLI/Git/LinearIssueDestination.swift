import Foundation

nonisolated enum LinearIssueDestination: String, Codable, CaseIterable, Identifiable, Sendable {
    /// The in-app issue tab, behind the Issues lab.
    case plume
    case linear

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .plume: "Plume"
        case .linear: "Linear"
        }
    }
}
