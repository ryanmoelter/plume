#if DEBUG
import Foundation

/// Stands in for the `claude` process behind a `HeadlessSession`, so the cards
/// that need a live agent show with no CLI, account or network. It speaks the
/// wire format of `docs/headless-protocol.md`.
///
/// Its turn asks a permission, then a question, then for a plan's approval.
/// Each answer brings the next, and the last starts over, until an interrupt
/// ends the turn. A message then starts another. It answers any `/btw`.
final class FakeClaudeCLI {
    private weak var session: HeadlessSession?
    private let delay: Duration
    private var requestCount = 0
    /// The turn that is running, or nil between turns.
    private var turnID: UUID?

    /// The session keeps the fake alive.
    @discardableResult
    static func attach(to session: HeadlessSession, delay: Duration = .milliseconds(800)) -> FakeClaudeCLI {
        let fake = FakeClaudeCLI(session: session, delay: delay)
        session.debugLineSink = { fake.receive($0) }
        fake.startTurn()
        return fake
    }

    private init(session: HeadlessSession, delay: Duration) {
        self.session = session
        self.delay = delay
    }

    private func receive(_ line: String) {
        guard let message = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { return }
        switch message["type"] as? String {
        case "control_response":
            askNextAfterDelay()
        case "control_request":
            guard let id = message["request_id"] as? String, let request = message["request"] as? [String: Any] else { return }
            answer(request, id: id)
        case "user":
            if turnID == nil {
                startTurn()
            } else {
                // The next model request takes in a message sent mid-turn.
                afterDelay { $0.reply(["type": "system", "subtype": "status", "status": "requesting"]) }
            }
        default:
            break
        }
    }

    private func answer(_ request: [String: Any], id: String) {
        switch request["subtype"] as? String {
        case "side_question":
            reply(["type": "system", "subtype": "control_request_progress", "request_id": id, "status": "started"])
            afterDelay { $0.succeed(id, ["response": Self.sideAnswer, "synthetic": false]) }
        case "interrupt":
            succeed(id)
            reply(["type": "control_cancel_request", "request_id": "fake-\(requestCount)"])
            endTurn()
        default:
            succeed(id)
        }
    }

    private func startTurn() {
        turnID = UUID()
        askNextAfterDelay()
    }

    private func askNextAfterDelay() {
        guard let turnID else { return }
        afterDelay { if $0.turnID == turnID { $0.askNext() } }
    }

    private func askNext() {
        let request = Self.requests[requestCount % Self.requests.count]
        requestCount += 1
        reply([
            "type": "control_request", "request_id": "fake-\(requestCount)",
            "request": request.merging(["subtype": "can_use_tool"]) { current, _ in current },
        ])
    }

    private func succeed(_ id: String, _ response: [String: Any] = [:]) {
        reply(["type": "control_response", "response": ["subtype": "success", "request_id": id, "response": response]])
    }

    private func endTurn() {
        turnID = nil
        reply(["type": "result", "subtype": "success", "is_error": false, "result": ""])
    }

    private func reply(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message),
              let decoded = StreamJSONDecoder.decode(line: String(decoding: data, as: UTF8.self))
        else { return }
        session?.handle(decoded)
    }

    private func afterDelay(_ action: @escaping (FakeClaudeCLI) -> Void) {
        Task {
            try? await Task.sleep(for: delay)
            action(self)
        }
    }

    static let plan = """
        # Add a farewell

        1. Add a `--farewell` flag
        2. Print the farewell after the greeting
        3. Cover both in `GreeterTests`
        """

    private static let sideAnswer = """
        `--name` defaults to **world**, so `greeter` on its own still prints:

        ```
        Hello, world
        ```
        """

    private static let requests: [[String: Any]] = [
        [
            "tool_name": "Bash",
            "input": ["command": "swift test --filter GreeterTests", "description": "Run the greeter tests"],
            "description": "Run the greeter tests",
            "permission_suggestions": [[
                "type": "addRules", "behavior": "allow", "destination": "localSettings",
                "rules": [["toolName": "Bash", "ruleContent": "swift test:*"]],
            ]],
        ],
        [
            "tool_name": "AskUserQuestion",
            "input": ["questions": [[
                "header": "Greeting", "question": "Which greeting should be the default?", "multiSelect": false,
                "options": [
                    ["label": "Hello", "description": "Matches the current output"],
                    ["label": "Good day", "description": "More formal"],
                ],
            ]]],
        ],
        [
            "tool_name": "ExitPlanMode",
            "input": ["plan": plan],
        ],
    ]
}
#endif
