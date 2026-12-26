import Foundation

struct CodexTurnProgress: Equatable {
    enum Status: String {
        case pending, inProgress, completed, skipped, failed

        var label: String {
            switch self {
            case .pending: "Pending"
            case .inProgress: "Active"
            case .completed: "Done"
            case .skipped: "Skipped"
            case .failed: "Failed"
            }
        }

        init?(codexRawValue: String) {
            switch codexRawValue {
            case "pending": self = .pending
            case "inProgress": self = .inProgress
            case "completed": self = .completed
            default: return nil
            }
        }

        init?(acpRawValue: String) {
            switch acpRawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "", "pending": self = .pending
            case "in_progress", "inprogress": self = .inProgress
            case "completed", "done": self = .completed
            case "skipped": self = .skipped
            case "failed": self = .failed
            default: return nil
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
                  let status = Status(codexRawValue: raw) else { return nil }
            return Step(text: text, status: status)
        }
    }

    init(acpEntries: [JSONValue]) {
        steps = acpEntries.compactMap { value in
            guard let text = value["content"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { return nil }
            let status: Status
            if let rawValue = value["status"], rawValue != .null {
                guard let raw = rawValue.stringValue,
                      let parsed = Status(acpRawValue: raw) else { return nil }
                status = parsed
            } else {
                status = .pending
            }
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
