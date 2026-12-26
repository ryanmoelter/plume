import Foundation

/// What a `type: "user"` transcript line actually is.
///
/// Claude Code writes far more than typed messages as user lines: a skill's
/// whole body, a slash command and its output, a shell command run with `!`,
/// notifications, and interruptions all arrive with `role: "user"`. Rendering
/// them as prose puts words in the user's mouth, so the chat classifies each
/// line and renders injected ones as a compact marker instead.
nonisolated enum InjectedContent: Equatable {
    /// Genuinely typed by the user.
    case userMessage
    /// Text the user pasted, which Claude Code wraps before sending. Unlike
    /// every other wrapper here it holds the user's own words, so it reads as
    /// prose rather than a marker.
    case pastedContent
    /// A message another Claude session sent this one, or one a subagent of
    /// this session sent back to it. A subagent names itself only by its
    /// id; `TranscriptParser` resolves that to the spawning call's
    /// description where the transcript has one.
    case agentMessage(name: String?, subagentID: String? = nil)
    /// A skill's body, injected when the skill is invoked.
    case skill(name: String)
    /// A slash command the user ran, from its `<command-name>` block.
    case slashCommand(name: String, arguments: String? = nil)
    /// A slash command's output, named by the command that produced it when
    /// the preceding line identified one.
    case commandOutput(command: String? = nil)
    /// The boilerplate Claude Code prepends when a local command runs.
    case commandCaveat
    /// A shell command run from the composer with `!`.
    case shellCommand(command: String)
    /// That shell command's output.
    case shellOutput
    /// A background task reporting back.
    case taskNotification
    /// The user pressed escape mid-turn.
    case interrupted
    /// Guidance the harness injected, not something the user wrote.
    case systemNote
    /// The summary a compaction wrote back as context. Thousands of words,
    /// and none of them the user's.
    case compactSummary
    /// A note about a session this one started, or the one that started it.
    /// The chat shows it as one line that selects that session's tab.
    case sideSessionEvent(SideSessionEvent)
    /// A continue Plume sends, after a usage limit or a reply that stopped
    /// early. It shows as a short "Continue" rather than the whole prompt.
    case limitContinue

    /// Whether this should render as the user's own prose.
    var isUserProse: Bool {
        switch self {
        case .userMessage, .pastedContent: return true
        default: return false
        }
    }

    /// Whether the user produced this line: their own words, a slash or `!`
    /// command they ran, or an interruption. Everything else is something
    /// Claude Code, Plume or another session wrote under the user's role.
    var isSentByUser: Bool {
        switch self {
        case .userMessage, .pastedContent, .shellCommand, .interrupted, .limitContinue: true
        case .slashCommand: slashCommandLine != nil
        default: false
        }
    }

    /// Whether this renders as a bubble in another agent's voice.
    var isAgentMessage: Bool {
        if case .agentMessage = self { return true }
        return false
    }

    /// A slash command, as the user typed it: `/name arguments`.
    var slashCommandLine: (line: String, nameLength: Int)? {
        // A name with a space is the classifier's fallback for a line that
        // named no command, which has no line to show.
        guard case .slashCommand(let name, let arguments) = self, !name.contains(" ") else { return nil }
        let command = name.hasPrefix("/") ? name : "/\(name)"
        guard let arguments else { return (command, command.count) }
        return ("\(command) \(arguments)", command.count)
    }

    /// The slash command a message typed into the composer runs, before
    /// Claude Code expands it into the `<command-name>` form the transcript
    /// records. A leading token with a second `/` is a path, not a command.
    static func typedSlashCommand(_ text: String) -> InjectedContent? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        let token = trimmed.prefix { !$0.isWhitespace }
        guard token.count > 1, !token.dropFirst().contains("/") else { return nil }
        let arguments = trimmed.dropFirst(token.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return .slashCommand(name: String(token), arguments: arguments.isEmpty ? nil : arguments)
    }

    /// Whether this is a `!` command or its output, which render together as
    /// one block rather than as a marker.
    var isShell: Bool {
        switch self {
        case .shellCommand, .shellOutput: return true
        default: return false
        }
    }

    /// A short label for the marker row. Nil for a real message, which has no
    /// marker.
    var markerLabel: String? {
        switch self {
        case .userMessage, .pastedContent: return nil
        case .agentMessage(let name, let subagentID):
            return "Message from \(name ?? (subagentID == nil ? "another agent" : "a subagent"))"
        case .skill(let name): return "Skill: \(name)"
        case .slashCommand(let name, let arguments):
            guard let arguments else { return name }
            return "\(name) \(arguments)"
        case .commandOutput(let command):
            guard let command else { return "Command output" }
            return "Output of \(command)"
        case .commandCaveat: return "Command caveat"
        case .shellCommand(let command): return command
        case .shellOutput: return "Shell output"
        case .taskNotification: return "Background task finished"
        case .interrupted: return "Interrupted"
        case .systemNote: return "System note"
        case .compactSummary: return "Compacted context"
        case .sideSessionEvent(let event): return event.summary
        case .limitContinue: return "Continue"
        }
    }

    /// An SF Symbol for the marker row.
    var markerSymbol: String {
        switch self {
        case .userMessage, .pastedContent: return "person"
        case .agentMessage: return "bubble.left.and.bubble.right"
        case .skill: return "wand.and.stars"
        case .slashCommand, .commandOutput: return "chevron.forward.square"
        case .commandCaveat: return "info.circle"
        case .shellCommand, .shellOutput: return "terminal"
        case .taskNotification: return StatusSymbol.terminalInput.name
        case .interrupted: return StatusSymbol.interruption.name
        case .systemNote: return "info.circle"
        case .compactSummary: return "arrow.down.right.and.arrow.up.left"
        case .sideSessionEvent(let event) where event.kind == .quotaAlert: return "chart.pie"
        case .sideSessionEvent(let event) where event.kind == .messageRemoved: return "bubble.left.and.bubble.right"
        case .sideSessionEvent(let event): return event.fromParent ? "arrow.turn.left.up" : "arrow.turn.down.right"
        case .limitContinue: return "arrow.clockwise"
        }
    }

    /// How an expanded body reads.
    enum BodyStyle {
        case monospaced
        case markdown
    }

    /// A command's output is prose and tables — a `/context` dump is a
    /// markdown table — as is a compaction summary. The rest are literal
    /// wrapper blocks and command output that monospace serves better.
    var bodyStyle: BodyStyle {
        switch self {
        case .commandOutput, .commandCaveat, .compactSummary, .pastedContent, .agentMessage, .limitContinue:
            return .markdown
        default: return .monospaced
        }
    }

    /// The text to show in the expanded body. A markdown body loses its
    /// wrapper tag, so the row renders the content rather than the
    /// transcript's XML.
    func bodyText(_ raw: String) -> String {
        switch self {
        case .agentMessage(_, let subagentID):
            let tag = subagentID == nil ? Self.agentMessageTag : Self.subagentMessageTag
            guard let body = Self.element(named: tag, in: raw)?.body else { return raw }
            return subagentID == nil ? body : Self.subagentReport(body)
        default:
            return bodyStyle == .markdown ? Self.unwrapped(raw) : raw
        }
    }

    /// The contents of a string that is entirely one `<tag>…</tag>` element,
    /// or the string unchanged when it is anything else.
    private static func unwrapped(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<"), !trimmed.hasPrefix("</"),
              let openEnd = trimmed.firstIndex(of: ">")
        else { return text }
        let name = String(
            trimmed[trimmed.index(after: trimmed.startIndex)..<openEnd].prefix { !$0.isWhitespace }
        )
        guard !name.isEmpty,
              let closeStart = closeTagStart(of: name, endingAt: trimmed.endIndex, in: trimmed)
        else { return text }
        let openAfter = trimmed.index(after: openEnd)
        guard openAfter <= closeStart else { return text }
        return String(trimmed[openAfter..<closeStart]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Where the close tag for `name` begins, when the string ends with one.
    ///
    /// Claude Code's paste wrapper repeats the open tag's attributes in the
    /// close tag — `</pasted_content id="fc7b">` — so a plain `</name>`
    /// suffix test never matches. Anything between the name and the final
    /// `>` is accepted as long as the tag closes the string.
    private static func closeTagStart(
        of name: String,
        endingAt end: String.Index,
        in text: String
    ) -> String.Index? {
        guard text[..<end].hasSuffix(">") else { return nil }
        let open = "</\(name)"
        guard let range = text.range(of: open, options: .backwards, range: text.startIndex..<end)
        else { return nil }
        let afterName = text[range.upperBound..<text.index(before: end)]
        // A longer name that merely starts with this one closes a different
        // element.
        guard afterName.first.map({ $0.isWhitespace }) ?? true else { return nil }
        return range.lowerBound
    }

    /// The open tag's attribute text and body of the `<name …>…</name>`
    /// element in the string, wherever it sits.
    private static func element(named name: String, in text: String) -> (attributes: String, body: String)? {
        guard let openStart = text.range(of: "<\(name)"),
              let openEnd = text[openStart.upperBound...].firstIndex(of: ">")
        else { return nil }
        let attributes = String(text[openStart.upperBound..<openEnd])
        guard attributes.isEmpty || attributes.first!.isWhitespace else { return nil }
        let bodyStart = text.index(after: openEnd)
        // The last close, since a report can quote the tag in its own body.
        guard let close = text.range(of: "</\(name)>", options: .backwards, range: bodyStart..<text.endIndex)
        else { return nil }
        let body = String(text[bodyStart..<close.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (attributes, body)
    }

    private static let agentMessageTag = "cross-session-message"
    private static let subagentMessageTag = "agent-message"

    /// A subagent's final report opens with one line of harness framing and
    /// arrives with every line indented two spaces, which markdown would
    /// otherwise read as nesting.
    private static func subagentReport(_ body: String) -> String {
        var lines = body.components(separatedBy: "\n")
        if lines.first?.hasPrefix("[Subagent hand-back]") == true {
            lines.removeFirst()
        }
        return lines
            .map { $0.hasPrefix("  ") ? String($0.dropFirst(2)) : $0 }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Whether the text holds the element on a line of its own. Claude Code
    /// wraps a peer's message in boilerplate on both sides, so the tag opens
    /// a line rather than the text; requiring that keeps prose that mentions
    /// the tag mid-sentence the user's.
    private static func opensLine(_ tag: String, in trimmed: String) -> Bool {
        trimmed.hasPrefix("<\(tag)") || trimmed.range(of: "\n<\(tag)") != nil
    }

    /// One attribute's value from an open tag's attribute text.
    private static func attribute(_ name: String, in attributes: String) -> String? {
        guard let key = attributes.range(of: "\(name)=\"") else { return nil }
        guard let close = attributes[key.upperBound...].firstIndex(of: "\"") else { return nil }
        let value = String(attributes[key.upperBound..<close])
        return value.isEmpty ? nil : value
    }

    /// Classifies one user line from its text and `isMeta` flag.
    ///
    /// `isMeta` alone is not enough: it catches a skill body and the caveat
    /// block, but a slash command's expansion and its stdout are both
    /// `isMeta: false` and have to be recognized by their wrapper tag. A
    /// compaction summary carries neither marker and is only knowable from
    /// its own flag, so that is checked first.
    static func classify(
        text: String,
        isMeta: Bool,
        isCompactSummary: Bool = false,
        precedingCommand: String? = nil
    ) -> InjectedContent {
        if isCompactSummary { return .compactSummary }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)

        // `<command-name>` and `<command-message>` appear in either order,
        // so the name is searched for rather than expected at the front.
        if trimmed.hasPrefix("<command-name>") || trimmed.hasPrefix("<command-message>") {
            return .slashCommand(
                name: tagged(trimmed, "command-name") ?? "Slash command",
                arguments: tagged(trimmed, "command-args")
            )
        }
        if trimmed.hasPrefix("<bash-input>") {
            return .shellCommand(command: tagged(trimmed, "bash-input") ?? "Shell command")
        }
        if trimmed.hasPrefix("<local-command-caveat") {
            return .commandCaveat
        }
        if trimmed.hasPrefix("<local-command-stdout") {
            return .commandOutput(command: precedingCommand)
        }
        if trimmed.hasPrefix("<bash-stdout") || trimmed.hasPrefix("<bash-stderr") {
            return .shellOutput
        }
        if trimmed.hasPrefix("<task-notification") {
            return .taskNotification
        }
        if trimmed.hasPrefix("<\(SideSessionEvent.tag)") {
            return .sideSessionEvent(SideSessionEvent.decoding(
                body: element(named: SideSessionEvent.tag, in: trimmed)?.body ?? ""
            ))
        }
        if trimmed.hasPrefix("<pasted_content") {
            return .pastedContent
        }
        if opensLine(agentMessageTag, in: trimmed),
           let element = element(named: agentMessageTag, in: trimmed) {
            return .agentMessage(name: attribute("from-name", in: element.attributes))
        }
        if opensLine(subagentMessageTag, in: trimmed),
           let element = element(named: subagentMessageTag, in: trimmed) {
            return .agentMessage(name: nil, subagentID: attribute("from", in: element.attributes) ?? "")
        }
        if Self.injectedWrapperTags.contains(where: { trimmed.hasPrefix("<\($0)") }) {
            return .systemNote
        }
        if trimmed.hasPrefix("[Request interrupted") {
            return .interrupted
        }
        if let name = skillName(trimmed) {
            return .skill(name: name)
        }
        if trimmed == limitContinuePrompt || trimmed == stoppedEarlyContinuePrompt {
            return .limitContinue
        }
        // A meta line that matched nothing above is still not the user's
        // prose — better an unlabeled marker than words they never wrote.
        return isMeta ? .systemNote : .userMessage
    }

    private static let injectedWrapperTags = ["system-reminder", "system_instruction"]

    /// The CLI's own resume prompt after a usage limit, which Plume sends verbatim.
    static let limitContinuePrompt = "You can continue now. Continue the task you were working on when the usage limit was reached; do not repeat work that is already complete."
    /// Plume's own, after a reply that stopped early; the limit prompt would
    /// tell Claude about a limit that never happened.
    static let stoppedEarlyContinuePrompt = "Your previous reply stopped before it finished. Continue the task from where you left off; do not repeat work that is already complete."

    /// Complete `<system-reminder>`, `<system_instruction>` and
    /// `<side-sessions-event>` blocks at the front of a typed message, and the
    /// prose after them. Claude Code prepends the worktree note and Conductor
    /// its instructions this way, and Plume its notes from other sessions, so
    /// classifying the whole text would hide the user's prompt.
    static func splittingLeadingSystemReminders(_ text: String) -> (reminders: [String], rest: String) {
        var reminders: [String] = []
        var remaining = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        let tags = injectedWrapperTags + [SideSessionEvent.tag]
        while let tag = tags.first(where: { remaining.hasPrefix("<\($0)>") }),
              let end = remaining.range(of: "</\(tag)>") {
            reminders.append(String(remaining[..<end.upperBound]))
            remaining = remaining[end.upperBound...].drop(while: { $0.isWhitespace })
        }
        return (reminders, String(remaining))
    }

    /// The leading blocks `splittingLeadingSystemReminders` found, classified.
    /// A note from another session is a reminder for the model followed by
    /// its event; the event row stands for both, so the reminder is dropped.
    static func classifyingLeading(_ blocks: [String]) -> [(kind: InjectedContent, text: String)] {
        let kinds = blocks.map { classify(text: $0, isMeta: true) }
        return blocks.indices.compactMap { index in
            let isEventNext = kinds.indices.contains(index + 1) && kinds[index + 1].isSideSessionEvent
            if kinds[index] == .systemNote, isEventNext { return nil }
            return (kinds[index], blocks[index])
        }
    }

    /// A run of a user turn's text: Plume's notes, or what surrounds them.
    enum SessionNoteRun: Equatable {
        case notes([ChatBlock])
        case text(String)
    }

    /// `text` split at the notes from other sessions and Plume, which open a
    /// paragraph wherever a merged turn put them. Nil when it holds none.
    static func splittingSessionNotes(_ text: String) -> [SessionNoteRun]? {
        let event = "<\(SideSessionEvent.tag)>"
        guard text.contains(event) else { return nil }
        var runs: [SessionNoteRun] = []
        var pending = ""
        func closeText() {
            let trimmed = pending.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { runs.append(.text(trimmed)) }
            pending = ""
        }
        var remaining = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while !remaining.isEmpty {
            let split = splittingLeadingSystemReminders(remaining)
            if split.reminders.contains(where: { $0.hasPrefix(event) }) {
                closeText()
                runs.append(.notes(classifyingLeading(split.reminders).map { .injected($0.kind, text: $0.text) }))
                remaining = split.rest
            } else if let paragraph = remaining.range(of: "\n\n<") {
                pending += remaining[..<paragraph.lowerBound] + "\n\n"
                remaining = String(remaining[remaining.index(before: paragraph.upperBound)...])
            } else {
                pending += remaining
                remaining = ""
            }
        }
        closeText()
        return runs.contains { if case .notes = $0 { true } else { false } } ? runs : nil
    }

    /// The blocks of a user turn that holds notes, with `textBlocks` drawing
    /// the text around them. Nil when it holds none.
    static func blocksSplittingSessionNotes(_ text: String, textBlocks: (String) -> [ChatBlock]) -> [ChatBlock]? {
        splittingSessionNotes(text)?.flatMap { run in
            switch run {
            case .notes(let notes): notes
            case .text(let text): textBlocks(text)
            }
        }
    }

    var isSideSessionEvent: Bool {
        if case .sideSessionEvent = self { return true }
        return false
    }

    /// The text inside the first `<tag>…</tag>` in the string.
    private static func tagged(_ text: String, _ tag: String) -> String? {
        guard let open = text.range(of: "<\(tag)>"),
              let close = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex)
        else { return nil }
        let cleaned = text[open.upperBound..<close.lowerBound]
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// A skill body opens with its own base directory, whose last path
    /// component is the skill's name.
    private static let skillPrefix = "Base directory for this skill:"

    private static func skillName(_ text: String) -> String? {
        guard text.hasPrefix(skillPrefix) else { return nil }
        let rest = text.dropFirst(skillPrefix.count)
        guard let line = rest.split(separator: "\n", maxSplits: 1).first else { return nil }
        let path = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? nil : name
    }
}
