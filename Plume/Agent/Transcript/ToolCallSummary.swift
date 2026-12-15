import Foundation

/// A tool call's collapsed one-liner: the tool's name, and the one detail it
/// carries beside it.
///
/// Two fields rather than a formatted string, because the halves render
/// differently — the name as prose, a code-shaped detail in monospace.
/// `ToolCallRow` builds the styled text; nothing here knows a font.
nonisolated struct ToolCallSummary: Equatable {
    /// Whether the detail is a machine token the user could type back — a
    /// command, a path, a pattern — or human prose that would read badly in
    /// monospace.
    nonisolated enum DetailStyle: Equatable {
        case code
        case prose
    }

    static let maxDetailLength = 60
    /// Bounds what the row lays out for a pathological one-line command.
    static let maxFullDetailLength = 500

    let name: String
    /// Capped at `maxFullDetailLength`, without a marker: the row draws it on
    /// one line and truncates what does not fit its width.
    let detail: String?
    let detailStyle: DetailStyle
    /// The row's first line: a plain-English action. The call's own
    /// `description` or `summary` where its input carries one, else the
    /// per-tool pattern in `ToolCallDescriber`. Nil only for a tool with no
    /// pattern, which the row names instead. Prose, capped like `detail`.
    let description: String?
    /// The row's second line, beneath the description. Nil when the
    /// description says everything.
    let specifics: String?
    let specificsStyle: DetailStyle

    init(
        name: String, detail: String? = nil, detailStyle: DetailStyle = .code, description: String? = nil,
        specifics: String? = nil, specificsStyle: DetailStyle = .code
    ) {
        self.name = name
        self.detail = detail
        self.detailStyle = detailStyle
        self.description = description
        self.specifics = specifics
        self.specificsStyle = specificsStyle
    }

    init(name: String, input: [String: JSONValue]) {
        self.name = name
        let lines = ToolCallDescriber.lines(name: name, input: input)
        self.description = lines.map { Self.elide($0.description, to: Self.maxFullDetailLength) }
        self.specifics = lines?.specifics.map { Self.elide($0, to: Self.maxFullDetailLength) }
        self.specificsStyle = lines?.specificsStyle ?? .code
        guard let detail = Self.detail(name: name, input: input) else {
            self.detail = nil
            self.detailStyle = .prose
            return
        }
        self.detail = Self.elide(detail.text, to: Self.maxFullDetailLength)
        self.detailStyle = detail.style
    }

    /// The detail elided to `maxDetailLength`, for a caller that wants a
    /// short string rather than a row the view truncates.
    var shortDetail: String? {
        detail.map { Self.elide($0, to: Self.maxDetailLength) }
    }

    /// The one-liner as plain text, for anywhere that cannot carry fonts.
    var plainText: String {
        if let description {
            let short = Self.elide(description, to: Self.maxDetailLength)
            return "\(name): \(short)\(short.count < description.count ? "…" : "")"
        }
        guard let shortDetail else { return name }
        return "\(name): \(shortDetail)…"
    }

    private static func detail(
        name: String,
        input: [String: JSONValue]
    ) -> (text: String, style: DetailStyle)? {
        switch name {
        case "Bash":
            guard let command = input["command"]?.stringValue else { return nil }
            let firstLine = command.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? command
            return (firstLine, .code)
        case "Read", "Write", "Edit":
            guard let path = input["file_path"]?.stringValue else { return nil }
            return ((path as NSString).lastPathComponent, .code)
        case "Grep", "Glob":
            guard let pattern = input["pattern"]?.stringValue else { return nil }
            return (pattern, .code)
        case "Agent":
            let subagentType = input["subagent_type"]?.stringValue ?? "?"
            let description = input["description"]?.stringValue ?? ""
            return ("\(subagentType): \(description)", .prose)
        case "Skill":
            guard let skill = input["skill"]?.stringValue else { return nil }
            return (skill, .code)
        case "Artifact":
            let action = input["action"]?.stringValue ?? "publish"
            guard action == "publish" else { return (action, .code) }
            guard let title = input["title"]?.stringValue else { return nil }
            return (title, .prose)
        case SentUserFiles.toolName:
            guard let sent = SentUserFiles(name: name, input: input) else { return nil }
            return (sent.caption ?? sent.files.map(\.lastPathComponent).joined(separator: ", "), .prose)
        case WorkflowLaunch.toolName:
            return workflowName(input: input).map { ($0, .prose) }
        case "WebFetch":
            guard let urlString = input["url"]?.stringValue else { return nil }
            return (URL(string: urlString)?.host ?? urlString, .code)
        default:
            return nil
        }
    }

    /// A call names its workflow directly, inside the script it sends, or
    /// through the file a run saved its script to, `<name>-<runId>.js`.
    static func workflowName(input: [String: JSONValue]) -> String? {
        if let name = input["name"]?.stringValue, !name.isEmpty { return name }
        if let script = input["script"]?.stringValue, let name = WorkflowScriptMeta(script: script)?.name {
            return name
        }
        guard let path = input["scriptPath"]?.stringValue else { return nil }
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        guard let runSuffix = stem.range(of: "-wf_", options: .backwards) else { return stem.isEmpty ? nil : stem }
        return String(stem[..<runSuffix.lowerBound])
    }

    static func elide(_ text: String, to length: Int) -> String {
        guard text.count > length else { return text }
        let cutoff = text.index(text.startIndex, offsetBy: length)
        return String(text[..<cutoff])
    }
}

/// Decides how a tool call's raw input should render. Bash's full, unelided
/// `command` renders as shell code, an `Edit` or `Write` as the change it
/// makes; every other tool keeps the pretty-printed JSON.
nonisolated enum ToolCallInputRendering {
    static func render(name: String, input: [String: JSONValue], prettyJSON: String) -> ToolCallInput {
        if name == "Bash", let command = input["command"]?.stringValue {
            return .code(language: "sh", text: command)
        }
        if let diff = FileDiffBuilder.diff(name: name, input: input) {
            return .diff(diff)
        }
        return .json(prettyJSON)
    }
}
