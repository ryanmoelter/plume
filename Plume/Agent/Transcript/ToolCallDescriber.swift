import Foundation

/// A tool call's two row lines: a plain-English action and the specifics
/// behind it. The model's own description wins where the call carries one;
/// otherwise a fixed pattern per tool writes it. No model is involved.
nonisolated struct ToolCallLines: Equatable {
    let description: String
    /// `.code` where the description is a command standing in for prose.
    let descriptionStyle: ToolCallSummary.DetailStyle
    /// Whether the model wrote the description, rather than a pattern here.
    let isModelWritten: Bool
    /// Omitted when the description already says everything.
    let specifics: String?
    let specificsStyle: ToolCallSummary.DetailStyle

    init(
        description: String, descriptionStyle: ToolCallSummary.DetailStyle = .prose, isModelWritten: Bool = false,
        specifics: String?, specificsStyle: ToolCallSummary.DetailStyle
    ) {
        self.description = description
        self.descriptionStyle = descriptionStyle
        self.isModelWritten = isModelWritten
        self.specifics = specifics
        self.specificsStyle = specificsStyle
    }
}

nonisolated enum ToolCallDescriber {
    static let maxArgumentLength = 80

    static func lines(name: String, input: [String: JSONValue]) -> ToolCallLines? {
        switch name {
        case "Bash", "Monitor": return command(name: name, input: input)
        case "Agent": return agent(input)
        case "Read": return read(input)
        case "Edit": return edit(input)
        case "Write": return write(input)
        case "Grep": return grep(input)
        case "Glob": return glob(input)
        case "WebFetch": return webFetch(input)
        case "WebSearch": return webSearch(input)
        case "SendMessage": return sendMessage(input)
        case "Skill": return skill(input)
        case "Workflow": return workflow(input)
        case "Artifact": return artifact(input)
        case "TodoWrite": return plain("Update the todo list")
        case "ToolSearch": return toolSearch(input)
        case "AskUserQuestion": return askUserQuestion(input)
        case "TaskStop": return taskStop(input)
        case "EnterWorktree": return worktree(input, enter: true)
        case "ExitWorktree": return worktree(input, enter: false)
        case "ExitPlanMode": return plain("Propose a plan")
        case "NotebookEdit": return notebookEdit(input)
        case "LSP": return lsp(input)
        default:
            if let tool = CodexAgentTool(rawValue: name) { return codexAgentTool(tool, input) }
            guard name.hasPrefix("mcp__") else { return nil }
            return mcp(name: name, input: input)
        }
    }

    /// Codex reports a change as paths and diffs rather than an `Edit` input.
    /// `counts` is nil unless every diff is complete, since a cut diff counts
    /// only the lines it kept.
    static func fileChange(paths: [String], counts: (added: Int, removed: Int)?) -> ToolCallLines? {
        guard let first = paths.first else { return nil }
        let counts = counts.map { " (+\($0.added) −\($0.removed))" } ?? ""
        guard paths.count == 1 else {
            return ToolCallLines(
                description: "Edit \(paths.count) files\(counts)",
                specifics: paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "),
                specificsStyle: .code
            )
        }
        return ToolCallLines(
            description: "Edit \(basename(first))\(counts)",
            specifics: parentFolder(first), specificsStyle: .code
        )
    }

    // MARK: Patterns

    private static func command(name: String, input: [String: JSONValue]) -> ToolCallLines? {
        let command = input["command"]?.stringValue.map(firstLine)
        if let described = text(input["description"]) {
            return ToolCallLines(
                description: described, isModelWritten: true, specifics: command?.nonEmpty, specificsStyle: .code
            )
        }
        guard let command, !command.isEmpty else { return nil }
        return ToolCallLines(description: command, descriptionStyle: .code, specifics: nil, specificsStyle: .code)
    }

    private static func agent(_ input: [String: JSONValue]) -> ToolCallLines? {
        let kind = input["model"]?.stringValue.map { "\($0.capitalized) subagent" }
            ?? input["subagent_type"]?.stringValue
        guard let description = text(input["description"]) else {
            return kind.map { ToolCallLines(description: "Run a subagent", specifics: $0, specificsStyle: .prose) }
        }
        return ToolCallLines(
            description: description, isModelWritten: true, specifics: kind, specificsStyle: .prose
        )
    }

    private static func read(_ input: [String: JSONValue]) -> ToolCallLines? {
        guard let path = input["file_path"]?.stringValue else { return nil }
        var description = "Read \(basename(path))"
        let offset = input["offset"]?.intValue
        let limit = input["limit"]?.intValue
        switch (offset, limit) {
        case (let offset?, let limit?) where limit > 0: description += ", lines \(offset)–\(offset + limit - 1)"
        case (let offset?, _): description += ", from line \(offset)"
        case (nil, let limit?) where limit > 0: description += ", lines 1–\(limit)"
        default: break
        }
        return ToolCallLines(description: description, specifics: parentFolder(path), specificsStyle: .code)
    }

    private static func edit(_ input: [String: JSONValue]) -> ToolCallLines? {
        guard let path = input["file_path"]?.stringValue else { return nil }
        var description = "Edit \(basename(path))"
        if input["replace_all"]?.boolValue != true,
           let diff = FileDiffBuilder.diff(name: "Edit", input: input), diff.truncatedLineCount == 0 {
            description += " (+\(diff.addedCount) −\(diff.removedCount))"
        }
        return ToolCallLines(description: description, specifics: parentFolder(path), specificsStyle: .code)
    }

    /// Whether the file existed is a disk question, so a write says only
    /// that it wrote.
    private static func write(_ input: [String: JSONValue]) -> ToolCallLines? {
        guard let path = input["file_path"]?.stringValue else { return nil }
        return ToolCallLines(
            description: "Write \(basename(path))", specifics: parentFolder(path), specificsStyle: .code
        )
    }

    private static func grep(_ input: [String: JSONValue]) -> ToolCallLines? {
        guard let pattern = input["pattern"]?.stringValue else { return nil }
        var description = "Search for `\(firstLine(pattern))`"
        if let path = text(input["path"]) { description += " in \(abbreviateHome(path))" }
        let facets = [
            input["glob"]?.stringValue.map { "glob \($0)" },
            input["type"]?.stringValue.map { "type \($0)" },
            input["output_mode"]?.stringValue.map { $0.replacingOccurrences(of: "_", with: " ") },
        ].compactMap { $0 }
        return ToolCallLines(
            description: description,
            specifics: facets.isEmpty ? nil : facets.joined(separator: " · "),
            specificsStyle: .code
        )
    }

    private static func glob(_ input: [String: JSONValue]) -> ToolCallLines? {
        guard let pattern = input["pattern"]?.stringValue else { return nil }
        return ToolCallLines(
            description: "Find files matching `\(pattern)`",
            specifics: text(input["path"]).map(abbreviateHome), specificsStyle: .code
        )
    }

    private static func webFetch(_ input: [String: JSONValue]) -> ToolCallLines? {
        guard let urlString = input["url"]?.stringValue else { return nil }
        let host = URL(string: urlString)?.host
        return ToolCallLines(
            description: host.map { "Fetch a page from \($0)" } ?? "Fetch a page",
            specifics: urlString, specificsStyle: .code
        )
    }

    private static func webSearch(_ input: [String: JSONValue]) -> ToolCallLines? {
        guard let query = text(input["query"]) else { return nil }
        let extended = input["mode"]?.stringValue == "extended"
        return ToolCallLines(
            description: "Search the web: \(query)",
            specifics: extended ? "Extended search" : nil, specificsStyle: .prose
        )
    }

    private static func sendMessage(_ input: [String: JSONValue]) -> ToolCallLines? {
        let recipient = text(input["to"])
        guard let summary = text(input["summary"]) else {
            return recipient.map { ToolCallLines(description: "Message \($0)", specifics: nil, specificsStyle: .prose) }
        }
        return ToolCallLines(
            description: summary, isModelWritten: true,
            specifics: recipient.map { "To \($0)" }, specificsStyle: .prose
        )
    }

    private static func codexAgentTool(_ tool: CodexAgentTool, _ input: [String: JSONValue]) -> ToolCallLines {
        let quiet = input["quiet"]?.boolValue == true ? "Quiet" : nil
        switch tool {
        case .listAgents:
            return plain("List the agents open in Plume")
        case .messageAgent:
            let recipient = text(input["to"]).flatMap { UUID(uuidString: $0) == nil ? $0 : nil }
            return ToolCallLines(
                description: "Message \(recipient ?? "another agent")", specifics: text(input["text"]), specificsStyle: .prose
            )
        case .watchQuota:
            let levels = input["at"]?.arrayValue?.compactMap(wholeNumber).map { "\($0)%" }.joined(separator: ", ").nonEmpty
            return ToolCallLines(
                description: "Watch the quota",
                specifics: [levels.map { "At \($0)" }, quiet].compactMap(\.self).joined(separator: " · ").nonEmpty,
                specificsStyle: .prose
            )
        case .unwatchQuota:
            return plain("Stop watching the quota")
        }
    }

    /// `intValue` traps on a number too large for an `Int`.
    private static func wholeNumber(_ value: JSONValue) -> Int? {
        guard case .number(let number) = value else { return nil }
        return Int(exactly: number)
    }

    private static func skill(_ input: [String: JSONValue]) -> ToolCallLines? {
        guard let skill = input["skill"]?.stringValue else { return nil }
        return ToolCallLines(
            description: "Run the \(skill) skill", specifics: text(input["args"]), specificsStyle: .code
        )
    }

    private static func workflow(_ input: [String: JSONValue]) -> ToolCallLines? {
        guard let name = ToolCallSummary.workflowName(input: input) else { return plain("Run a workflow") }
        return plain("Run the \(name) workflow")
    }

    private static func artifact(_ input: [String: JSONValue]) -> ToolCallLines? {
        let action = input["action"]?.stringValue ?? "publish"
        guard action == "publish" else { return plain("\(action.capitalized) artifacts") }
        guard let title = text(input["title"]) else { return plain("Publish an artifact") }
        return plain("Publish the artifact \(title)")
    }

    private static func toolSearch(_ input: [String: JSONValue]) -> ToolCallLines? {
        guard let query = text(input["query"]) else { return plain("Look up tools") }
        return plain("Look up tools: \(query)")
    }

    private static func askUserQuestion(_ input: [String: JSONValue]) -> ToolCallLines? {
        let count = input["questions"]?.arrayValue?.count ?? 1
        return plain(count > 1 ? "Ask you \(count) questions" : "Ask you a question")
    }

    private static func taskStop(_ input: [String: JSONValue]) -> ToolCallLines? {
        ToolCallLines(
            description: "Stop a background task",
            specifics: (input["task_id"] ?? input["shell_id"])?.stringValue, specificsStyle: .code
        )
    }

    private static func worktree(_ input: [String: JSONValue], enter: Bool) -> ToolCallLines? {
        guard enter else {
            return plain(input["action"]?.stringValue == "remove" ? "Exit and remove the worktree" : "Exit the worktree")
        }
        guard let name = text(input["name"]) ?? text(input["path"]).map(basename) else { return plain("Enter a worktree") }
        return plain("Enter worktree \(name)")
    }

    private static func notebookEdit(_ input: [String: JSONValue]) -> ToolCallLines? {
        guard let path = input["notebook_path"]?.stringValue else { return plain("Edit a notebook") }
        return ToolCallLines(
            description: "Edit notebook \(basename(path))", specifics: parentFolder(path), specificsStyle: .code
        )
    }

    private static func lsp(_ input: [String: JSONValue]) -> ToolCallLines? {
        let operation = input["operation"]?.stringValue.map(words) ?? "Look up code"
        let path = input["filePath"]?.stringValue ?? input["file_path"]?.stringValue
        return ToolCallLines(
            description: path.map { "\(operation.capitalizedFirst) in \(basename($0))" } ?? operation.capitalizedFirst,
            specifics: path.flatMap(parentFolder), specificsStyle: .code
        )
    }

    // MARK: MCP

    private static let serverNames = ["plume-linear": "Linear", "plume": "Plume"]
    private static let identifyingKeys = ["title", "summary", "query", "name", "id", "identifier", "url", "path"]

    private static func mcp(name: String, input: [String: JSONValue]) -> ToolCallLines? {
        let parts = name.split(separator: "__", omittingEmptySubsequences: true)
        guard parts.count >= 3 else { return nil }
        let rawServer = String(parts[1])
        let server = serverNames[rawServer] ?? serverName(rawServer)
        var tool = String(parts[2...].joined(separator: " "))
        let bareServer = rawServer.replacingOccurrences(of: "claude_ai_", with: "")
        let prefixes = rawServer == bareServer ? [rawServer] : [rawServer, bareServer]
        // Once only, so a tool whose own name starts with the server's keeps it.
        strip: for prefix in prefixes {
            for separator in ["-", "_"] where tool.lowercased().hasPrefix(prefix.lowercased() + separator) {
                tool.removeFirst(prefix.count + 1)
                break strip
            }
        }
        var description = "\(server) · \(words(tool))"
        let identifying = identifyingKeys.first { text(input[$0]) != nil }
        if let identifying, let value = text(input[identifying]) {
            description += ": \(ellipsis(value, to: maxArgumentLength))"
        }
        let rest = input.keys.sorted()
            .filter { $0 != identifying }
            .compactMap { key -> String? in
                guard let value = scalar(input[key]) else { return nil }
                return "\(key): \(ellipsis(value, to: 40))"
            }
        return ToolCallLines(
            description: description,
            specifics: rest.isEmpty ? nil : rest.prefix(4).joined(separator: " · "),
            specificsStyle: .prose
        )
    }

    private static func serverName(_ raw: String) -> String {
        var name = raw
        for prefix in ["claude_ai_", "claude.ai "] where name.hasPrefix(prefix) { name.removeFirst(prefix.count) }
        let spaced = words(name)
        return spaced.prefix(1).uppercased() + spaced.dropFirst()
    }

    private static func scalar(_ value: JSONValue?) -> String? {
        switch value {
        case .string(let string)?: text(.string(string))
        case .number(let number)?: Int(exactly: number).map(String.init) ?? String(number)
        case .bool(let bool)?: String(bool)
        default: nil
        }
    }

    // MARK: Helpers

    private static func plain(_ description: String) -> ToolCallLines {
        ToolCallLines(description: description, specifics: nil, specificsStyle: .prose)
    }

    /// The first non-blank line, trimmed, capped for layout.
    private static func text(_ value: JSONValue?) -> String? {
        guard let raw = value?.stringValue else { return nil }
        let line = firstLine(raw)
        return line.isEmpty ? nil : ToolCallSummary.elide(line, to: ToolCallSummary.maxFullDetailLength)
    }

    private static func firstLine(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n", maxSplits: 1).first
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
    }

    private static func words(_ identifier: String) -> String {
        identifier.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
            .lowercased()
    }

    private static func ellipsis(_ text: String, to length: Int) -> String {
        text.count > length ? String(text.prefix(length)) + "…" : text
    }

    private static func basename(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    /// The containing folder with the home directory as `~`, and only the last
    /// two components of a deep one.
    private static func parentFolder(_ path: String) -> String? {
        let folder = (path as NSString).deletingLastPathComponent
        return folder.isEmpty ? nil : shorten(folder)
    }

    private static func abbreviateHome(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }

    private static func shorten(_ path: String) -> String {
        let shown = abbreviateHome(path)
        let components = shown.split(separator: "/", omittingEmptySubsequences: true)
        guard components.count > 3 else { return shown }
        return "…/" + components.suffix(2).joined(separator: "/")
    }
}

private extension String {
    nonisolated var nonEmpty: String? { isEmpty ? nil : self }

    nonisolated var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
