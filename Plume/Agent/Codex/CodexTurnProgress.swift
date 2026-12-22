import Foundation

struct CodexTurnProgress: Equatable {
    enum Status: String {
        case pending, inProgress, completed

        var label: String {
            switch self {
            case .pending: "Pending"
            case .inProgress: "Active"
            case .completed: "Done"
            }
        }
    }

    struct Step: Equatable {
        var text: String
        var status: Status
    }

    var steps: [Step]

    init(plan: [JSONValue]) {
        steps = plan.compactMap { value in
            guard let text = value["step"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, let raw = value["status"]?.stringValue,
                  let status = Status(rawValue: raw) else { return nil }
            return Step(text: text, status: status)
        }
    }

    var count: String {
        "\(steps.filter { $0.status == .completed }.count)/\(steps.count)"
    }

    var sidebarStep: Step? {
        steps.first { $0.status == .inProgress } ?? steps.first { $0.status == .pending }
    }
}
