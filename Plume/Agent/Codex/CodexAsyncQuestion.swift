import Foundation

nonisolated struct CodexAsyncQuestion: Identifiable, Equatable {
    let id: String
    let turnID: String
    let questions: [InteractiveToolPayload.AskedQuestion]

    init?(item: JSONValue, turnID: String) {
        guard item["type"]?.stringValue == "agentMessage",
              let itemID = item["id"]?.stringValue, !itemID.isEmpty,
              let entries = item["questions"]?.arrayValue else { return nil }
        let questions = entries.enumerated().compactMap { index, entry -> InteractiveToolPayload.AskedQuestion? in
            guard let title = entry["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !title.isEmpty else { return nil }
            var labels: Set<String> = []
            let options = entry["options"]?.arrayValue?.compactMap { value -> InteractiveToolPayload.AskedQuestion.Option? in
                guard let label = value.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !label.isEmpty, labels.insert(label).inserted else { return nil }
                return .init(label: label, description: "")
            } ?? []
            return .init(id: String(index), header: "", question: title, multiSelect: false, options: options)
        }
        guard !questions.isEmpty else { return nil }
        self.id = CodexItemStore.messageID(itemID: itemID, turnID: turnID)
        self.turnID = turnID
        self.questions = questions
    }

    /// Whether the user typed any of `answers` rather than picking an option.
    func isTyped(_ answers: [String: String]) -> Bool {
        questions.contains { question in
            guard let answer = answers[question.id]?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
            return !question.options.contains { $0.label == answer }
        }
    }

    func reply(answers: [String: String]) -> String? {
        let lines = questions.compactMap { question -> String? in
            guard let text = answers[question.id] else { return nil }
            let answer = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !answer.isEmpty else { return nil }
            return "\(question.question)\n\(answer)"
        }
        return lines.count == questions.count ? lines.joined(separator: "\n\n") : nil
    }
}
