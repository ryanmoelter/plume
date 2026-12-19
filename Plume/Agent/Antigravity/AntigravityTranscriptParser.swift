import Foundation

/// A nested `invoke_subagent` call and its launch result discovered inside an
/// Antigravity transcript JSONL file.
nonisolated struct NestedSubagentSpawn: Equatable, Sendable {
    let toolUseID: String
    let conversationID: String
    var logPath: String?
    var role: String?
    var typeName: String?
    var prompt: String?
    var model: String?
}

/// Result of parsing an Antigravity `.system_generated/logs/transcript.jsonl`.
nonisolated struct ParsedTranscript: Sendable {
    var transcript: Transcript
    var derivedStatus: TaskStatus
    var model: String?
    var lastModified: Date?
    var liveWork: SubagentLiveWork
    var nestedSpawns: [NestedSubagentSpawn]
}

/// Pure, stateless parser for Antigravity's `.system_generated/logs/transcript.jsonl`
/// format.
nonisolated enum AntigravityTranscriptParser {
    // MARK: - Public Entry Points

    /// Reads and parses a transcript from a local path or `file://` URI.
    static func parse(path: String) -> ParsedTranscript? {
        guard let localPath = localPath(fromURIOrPath: path) else { return nil }
        return parse(fileURL: URL(fileURLWithPath: localPath))
    }

    /// Reads and parses a transcript file from disk.
    static func parse(fileURL: URL) -> ParsedTranscript? {
        let path = fileURL.path
        let fingerprint = FileFingerprint(path: path)
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return parse(data: data, lastModified: fingerprint?.modifiedAt)
    }

    /// Parses raw JSONL bytes into a `ParsedTranscript`.
    static func parse(data: Data, lastModified: Date? = nil) -> ParsedTranscript {
        var parser = State(lastModified: lastModified)
        let decoder = JSONDecoder()
        let endsWithNewline = data.last == UInt8(ascii: "\n")
        let rawSlices = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
        let lastNonEmptyIndex = rawSlices.lastIndex { slice in
            !slice.drop { $0 == UInt8(ascii: "\r") || $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") }.isEmpty
        }
        for (index, slice) in rawSlices.enumerated() {
            let trimmed = slice.drop { $0 == UInt8(ascii: "\r") || $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") }
            guard !trimmed.isEmpty else { continue }
            guard let line = try? decoder.decode(RawLine.self, from: Data(trimmed)) else {
                if !endsWithNewline && index == lastNonEmptyIndex {
                    parser.hasTruncatedTrailingLine = true
                }
                continue
            }
            parser.consume(line)
        }
        return parser.finish()
    }

    /// Parses JSONL text into a `ParsedTranscript`.
    static func parse(jsonl: String, lastModified: Date? = nil) -> ParsedTranscript {
        parse(data: Data(jsonl.utf8), lastModified: lastModified)
    }

    // MARK: - Reusable Parsing Helpers

    /// Converts a `file://` URI or plain absolute filesystem path to a local path.
    static func localPath(fromURIOrPath raw: String) -> String? {
        guard let trimmed = raw.trimmedNonEmpty else { return nil }
        if trimmed.hasPrefix("file://") {
            if let url = URL(string: trimmed), url.isFileURL {
                return url.path.isEmpty ? nil : url.path
            }
            let stripped = String(trimmed.dropFirst("file://".count))
            let decoded = stripped.removingPercentEncoding ?? stripped
            return decoded.hasPrefix("/") ? decoded : nil
        }
        return trimmed.hasPrefix("/") ? trimmed : nil
    }

    /// Extracts the first `{ conversationId, logAbsoluteUri }` launch result
    /// embedded in tool output text.
    static func parseSubagentLaunchResult(_ text: String) -> (conversationID: String, logPath: String?)? {
        parseSubagentLaunchResults(text).first
    }

    /// Extracts every `{ conversationId, logAbsoluteUri }` launch result
    /// embedded in tool output text, in order of appearance.
    static func parseSubagentLaunchResults(_ text: String) -> [(conversationID: String, logPath: String?)] {
        var results: [(conversationID: String, logPath: String?)] = []
        var seen: Set<String> = []
        let decoder = JSONDecoder()

        for candidate in jsonObjectSubstrings(in: text) {
            guard let data = candidate.data(using: .utf8),
                  let object = try? decoder.decode(JSONValue.self, from: data),
                  case .object(let fields) = object
            else { continue }
            let rawID = fields["conversationId"]?.stringValue
                ?? fields["conversation_id"]?.stringValue
            guard let conversationID = rawID?.trimmedNonEmpty,
                  seen.insert(conversationID).inserted
            else { continue }
            let rawLog = fields["logAbsoluteUri"]?.stringValue
                ?? fields["log_absolute_uri"]?.stringValue
                ?? fields["logPath"]?.stringValue
                ?? fields["transcriptPath"]?.stringValue
            let logPath = rawLog.flatMap(localPath(fromURIOrPath:))
            results.append((conversationID: conversationID, logPath: logPath))
        }
        return results
    }

    /// Extracts every `{ conversationId, logAbsoluteUri }` launch result from a
    /// structured `JSONValue`, inspecting object fields directly before falling
    /// back to embedded JSON text scanning.
    static func parseSubagentLaunchResults(from value: JSONValue) -> [(conversationID: String, logPath: String?)] {
        var results: [(conversationID: String, logPath: String?)] = []
        var indexByID: [String: Int] = [:]
        collectSubagentLaunchResults(from: value, into: &results, indexByID: &indexByID)
        return results
    }

    private static func collectSubagentLaunchResults(
        from value: JSONValue,
        into results: inout [(conversationID: String, logPath: String?)],
        indexByID: inout [String: Int]
    ) {
        switch value {
        case .string(let text):
            for entry in parseSubagentLaunchResults(text) {
                if let existingIndex = indexByID[entry.conversationID] {
                    if results[existingIndex].logPath == nil, let logPath = entry.logPath {
                        results[existingIndex].logPath = logPath
                    }
                } else {
                    indexByID[entry.conversationID] = results.count
                    results.append(entry)
                }
            }
        case .array(let array):
            for item in array {
                collectSubagentLaunchResults(from: item, into: &results, indexByID: &indexByID)
            }
        case .object(let fields):
            if let rawID = fields["conversationId"]?.stringValue ?? fields["conversation_id"]?.stringValue,
               let conversationID = rawID.trimmedNonEmpty {
                let rawLog = fields["logAbsoluteUri"]?.stringValue
                    ?? fields["log_absolute_uri"]?.stringValue
                    ?? fields["logPath"]?.stringValue
                    ?? fields["transcriptPath"]?.stringValue
                let logPath = rawLog.flatMap(localPath(fromURIOrPath:))
                if let existingIndex = indexByID[conversationID] {
                    if results[existingIndex].logPath == nil, let logPath {
                        results[existingIndex].logPath = logPath
                    }
                } else {
                    indexByID[conversationID] = results.count
                    results.append((conversationID: conversationID, logPath: logPath))
                }
            }
            for key in fields.keys.sorted() {
                if let child = fields[key] {
                    collectSubagentLaunchResults(from: child, into: &results, indexByID: &indexByID)
                }
            }
        case .number, .bool, .null:
            break
        }
    }

    /// Extracts a `runId` / `workflowId` from a structured `JSONValue`,
    /// inspecting object keys directly before falling back to embedded JSON
    /// text scanning.
    static func extractWorkflowRunID(from value: JSONValue) -> String? {
        switch value {
        case .string(let text):
            return extractWorkflowRunID(from: text)
        case .array(let array):
            for item in array {
                if let runID = extractWorkflowRunID(from: item) { return runID }
            }
            return nil
        case .object(let fields):
            if let runID = fields["runId"]?.stringValue?.trimmedNonEmpty
                ?? fields["workflowId"]?.stringValue?.trimmedNonEmpty {
                return runID
            }
            for key in fields.keys.sorted() {
                if let child = fields[key], let runID = extractWorkflowRunID(from: child) {
                    return runID
                }
            }
            return nil
        case .number, .bool, .null:
            return nil
        }
    }

    /// Extracts a `runId` / `workflowId` from embedded JSON objects in text.
    static func extractWorkflowRunID(from text: String) -> String? {
        let decoder = JSONDecoder()
        for candidate in jsonObjectSubstrings(in: text) {
            guard let data = candidate.data(using: .utf8),
                  let value = try? decoder.decode(JSONValue.self, from: data)
            else { continue }
            if let runID = value["runId"]?.stringValue?.trimmedNonEmpty
                ?? value["workflowId"]?.stringValue?.trimmedNonEmpty {
                return runID
            }
        }
        return nil
    }

    /// Strips Antigravity's `<SYSTEM_MESSAGE>\n[Message] ... content=...` wrapper
    /// so subagent prompts display cleanly as user messages.
    static func stripSystemMessageWrapper(_ raw: String) -> String {
        let openTag = "<SYSTEM_MESSAGE>"
        let closeTag = "</SYSTEM_MESSAGE>"
        guard raw.contains(openTag) else {
            return raw.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Scan forward for the `<SYSTEM_MESSAGE>` block whose trimmed body
        // starts with `[Message]` so prompts mentioning `<SYSTEM_MESSAGE>` are
        // not truncated.
        var searchStart = raw.startIndex
        var firstBlockInner: String?
        while let openRange = raw.range(of: openTag, range: searchStart..<raw.endIndex) {
            let afterOpen = raw[openRange.upperBound...]
            let inner: Substring
            if let closeRange = afterOpen.range(of: closeTag, options: .backwards) {
                inner = afterOpen[..<closeRange.lowerBound]
            } else {
                inner = afterOpen
            }
            let trimmedInner = inner.trimmingCharacters(in: .whitespacesAndNewlines)
            if firstBlockInner == nil && !trimmedInner.isEmpty {
                firstBlockInner = trimmedInner
            }
            if trimmedInner.hasPrefix("[Message]"),
               let contentMarker = trimmedInner.range(of: "content=") {
                return String(trimmedInner[contentMarker.upperBound...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            searchStart = openRange.upperBound
        }

        return firstBlockInner ?? raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Unquotes JSON-encoded string arg values such as `"\"git status\""` -> `"git status"`.
    static func unquoteJSONValue(_ value: JSONValue) -> JSONValue {
        switch value {
        case .string(let raw):
            return .string(unquoteJSONString(raw))
        case .array(let items):
            return .array(items.map(unquoteJSONValue))
        case .object(let fields):
            return .object(fields.mapValues(unquoteJSONValue))
        case .number, .bool, .null:
            return value
        }
    }

    /// Unquotes a string only if it is itself a valid JSON-encoded string literal.
    static func unquoteJSONString(_ raw: String) -> String {
        guard raw.count >= 2, raw.first == "\"", raw.last == "\"" else { return raw }
        guard let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(String.self, from: data)
        else { return raw }
        return decoded
    }

    /// Unquotes all entries in a tool call argument dictionary.
    static func unquotedArgs(_ args: [String: JSONValue]?) -> [String: JSONValue] {
        guard let args else { return [:] }
        return args.mapValues(unquoteJSONValue)
    }

    /// Maps an Antigravity tool name and its raw arguments to Plume's canonical
    /// tool name and normalized input dictionary for `ToolCallDescriber` /
    /// `ToolCallSummary`.
    static func normalizeToolCall(name rawName: String, args: [String: JSONValue]) -> (name: String, input: [String: JSONValue]) {
        switch rawName {
        case "run_command":
            var input: [String: JSONValue] = [:]
            if let command = stringArg(args["CommandLine"]) ?? stringArg(args["command"]) {
                input["command"] = .string(command)
            }
            if let summary = stringArg(args["toolSummary"]) ?? stringArg(args["description"]) {
                input["description"] = .string(summary)
            }
            return ("Bash", input)

        case "read_file":
            var input: [String: JSONValue] = [:]
            if let path = stringArg(args["Path"]) ?? stringArg(args["file_path"]) {
                input["file_path"] = .string(path)
            }
            let startLine = intArg(args["StartLine"])
            let endLine = intArg(args["EndLine"])
            if let startLine {
                input["offset"] = .number(Double(startLine))
                if let endLine, endLine >= startLine {
                    input["limit"] = .number(Double(endLine - startLine + 1))
                }
            } else if let endLine, endLine > 0 {
                input["limit"] = .number(Double(endLine))
            }
            return ("Read", input)

        case "edit_file":
            var input: [String: JSONValue] = [:]
            if let path = stringArg(args["Path"]) ?? stringArg(args["file_path"]) {
                input["file_path"] = .string(path)
            }
            if let old = stringArg(args["Target"]) ?? stringArg(args["old_string"]) {
                input["old_string"] = .string(old)
            }
            if let new = stringArg(args["Replacement"]) ?? stringArg(args["new_string"]) {
                input["new_string"] = .string(new)
            }
            return ("Edit", input)

        case "write_file":
            var input: [String: JSONValue] = [:]
            if let path = stringArg(args["Path"]) ?? stringArg(args["file_path"]) {
                input["file_path"] = .string(path)
            }
            if let content = stringArg(args["Content"]) ?? stringArg(args["content"]) {
                input["content"] = .string(content)
            }
            return ("Write", input)

        case "search_web":
            var input: [String: JSONValue] = [:]
            if let query = stringArg(args["query"]) ?? stringArg(args["Query"]) {
                input["query"] = .string(query)
            }
            return ("WebSearch", input)

        case "invoke_subagent":
            var input: [String: JSONValue] = [:]
            if let typeName = stringArg(args["TypeName"]) ?? stringArg(args["subagent_type"]) {
                input["subagent_type"] = .string(typeName)
            }
            let role = stringArg(args["Role"])
            let prompt = stringArg(args["Prompt"]) ?? stringArg(args["prompt"])
            if let description = role ?? prompt.map(firstLine) {
                input["description"] = .string(description)
            }
            if let prompt {
                input["prompt"] = .string(prompt)
            }
            if let model = stringArg(args["Model"]) ?? stringArg(args["model"]), model != "inherit" {
                input["model"] = .string(model)
            }
            return ("Agent", input)

        case "run_workflow":
            var input: [String: JSONValue] = [:]
            if let description = stringArg(args["Description"]) ?? stringArg(args["name"]) {
                input["name"] = .string(description)
            }
            if let script = stringArg(args["Script"]) ?? stringArg(args["script"]) {
                input["script"] = .string(script)
            }
            if let scriptPath = stringArg(args["ScriptPath"]) ?? stringArg(args["scriptPath"]) {
                input["scriptPath"] = .string(scriptPath)
            }
            return ("Workflow", input)

        default:
            return (rawName, args)
        }
    }

    // MARK: - Internal Models & State

    private struct RawToolCall: Decodable {
        let id: String?
        let name: String?
        let args: [String: JSONValue]?
    }

    private struct RawLine: Decodable {
        let step_index: Int?
        let source: String?
        let type: String?
        let status: String?
        let created_at: String?
        let model: String?
        let input_tokens: Int?
        let cache_read_tokens: Int?
        let cache_creation_tokens: Int?
        let output_tokens: Int?
        let thinking: String?
        let content: String?
        let exit_code: Int?
        let tool_calls: [RawToolCall]?
    }

    private struct PendingToolCall {
        let messageIndex: Int
        let blockIndex: Int
        let toolUseID: String
        let rawName: String
        let args: [String: JSONValue]
    }

    private struct State {
        let lastModified: Date?
        var messages: [ChatMessage] = []
        var pendingToolCalls: [PendingToolCall] = []
        var nestedSpawns: [NestedSubagentSpawn] = []
        var seenNestedConversationIDs: Set<String> = []
        var model: String?
        var latestUsage: TranscriptUsage?
        var startedAt: Date?
        var lastActivityAt: Date?
        var lastStopReason: String?
        var lineCount = 0
        var lastLineType: String?
        var lastLineStatus: String?
        var hasTruncatedTrailingLine = false

        mutating func consume(_ line: RawLine) {
            lineCount += 1
            let lineType = line.type?.uppercased()
            let source = line.source?.uppercased()
            let status = line.status?.uppercased()
            lastLineType = lineType
            lastLineStatus = status

            let timestamp = line.created_at.flatMap(AntigravityTranscriptParser.parseISO8601)
            if let timestamp {
                if startedAt == nil { startedAt = timestamp }
                lastActivityAt = timestamp
            }

            if let reportedModel = line.model?.trimmedNonEmpty {
                model = reportedModel
            }

            if line.input_tokens != nil || line.cache_read_tokens != nil
                || line.cache_creation_tokens != nil || line.output_tokens != nil {
                latestUsage = TranscriptUsage(
                    inputTokens: line.input_tokens,
                    cacheCreationInputTokens: line.cache_creation_tokens,
                    cacheReadInputTokens: line.cache_read_tokens,
                    outputTokens: line.output_tokens
                )
            }

            let stepIndex = line.step_index ?? (lineCount - 1)

            if lineType == "SYSTEM_MESSAGE" || (source == "SYSTEM" && lineType != "GENERIC") {
                guard let content = line.content else { return }
                let stripped = AntigravityTranscriptParser.stripSystemMessageWrapper(content)
                guard !stripped.isEmpty else { return }
                lastStopReason = nil
                messages.append(ChatMessage(
                    id: "step-\(stepIndex)",
                    role: .user,
                    blocks: [.markdown(stripped)],
                    timestamp: timestamp,
                    lastWrittenAt: timestamp
                ))
                return
            }

            if lineType == "USER_INPUT" || source == "USER_EXPLICIT" {
                guard let content = line.content?.trimmedNonEmpty else { return }
                lastStopReason = nil
                messages.append(ChatMessage(
                    id: "step-\(stepIndex)",
                    role: .user,
                    blocks: [.markdown(content)],
                    timestamp: timestamp,
                    lastWrittenAt: timestamp
                ))
                return
            }

            if lineType == "PLANNER_RESPONSE" {
                var blocks: [ChatBlock] = []
                if let thinking = line.thinking?.trimmedNonEmpty {
                    blocks.append(.thinking(thinking))
                }
                if let content = line.content?.trimmedNonEmpty {
                    blocks.append(.markdown(content))
                }

                let calls = line.tool_calls ?? []
                let messageIndex = messages.count
                var queued: [PendingToolCall] = []

                for (callIndex, call) in calls.enumerated() {
                    let rawName = call.name?.trimmedNonEmpty ?? "Tool"
                    let toolUseID = call.id?.trimmedNonEmpty ?? "step-\(stepIndex)-call-\(callIndex)"
                    let unquoted = AntigravityTranscriptParser.unquotedArgs(call.args)
                    let normalized = AntigravityTranscriptParser.normalizeToolCall(name: rawName, args: unquoted)
                    let summary = ToolCallSummary(name: normalized.name, input: normalized.input)
                    let input = ToolCallInputRendering.render(
                        name: normalized.name,
                        input: normalized.input,
                        prettyJSON: AntigravityTranscriptParser.prettyJSON(normalized.input)
                    )
                    let toolCall = ToolCall(
                        id: toolUseID,
                        name: normalized.name,
                        summary: summary,
                        input: input
                    )
                    let blockIndex = blocks.count
                    blocks.append(.toolCall(toolCall))
                    queued.append(PendingToolCall(
                        messageIndex: messageIndex,
                        blockIndex: blockIndex,
                        toolUseID: toolUseID,
                        rawName: rawName,
                        args: unquoted
                    ))
                }

                if !calls.isEmpty {
                    lastStopReason = "tool_use"
                } else if status == "DONE" {
                    lastStopReason = "end_turn"
                } else {
                    lastStopReason = nil
                }

                if !blocks.isEmpty {
                    messages.append(ChatMessage(
                        id: "step-\(stepIndex)",
                        role: .assistant,
                        blocks: blocks,
                        timestamp: timestamp,
                        lastWrittenAt: timestamp,
                        stopReason: lastStopReason
                    ))
                    pendingToolCalls.append(contentsOf: queued)
                }
                return
            }

            if lineType == "GENERIC" {
                guard !pendingToolCalls.isEmpty else { return }
                let pending = pendingToolCalls.removeFirst()
                let contentText = line.content ?? ""
                let didFail = (line.exit_code ?? 0) != 0 || status == "ERROR" || status == "FAILED"

                if pending.messageIndex < messages.count,
                   pending.blockIndex < messages[pending.messageIndex].blocks.count,
                   case .toolCall(var existing) = messages[pending.messageIndex].blocks[pending.blockIndex] {
                    existing.result = contentText
                    existing.didFail = didFail
                    messages[pending.messageIndex].blocks[pending.blockIndex] = .toolCall(existing)
                    if let timestamp {
                        messages[pending.messageIndex].lastWrittenAt = timestamp
                    }
                }

                if pending.rawName == "invoke_subagent",
                   let launch = AntigravityTranscriptParser.parseSubagentLaunchResult(contentText),
                   seenNestedConversationIDs.insert(launch.conversationID).inserted {
                    let rawModel = AntigravityTranscriptParser.stringArg(pending.args["Model"])
                        ?? AntigravityTranscriptParser.stringArg(pending.args["model"])
                    nestedSpawns.append(NestedSubagentSpawn(
                        toolUseID: pending.toolUseID,
                        conversationID: launch.conversationID,
                        logPath: launch.logPath,
                        role: AntigravityTranscriptParser.stringArg(pending.args["Role"]),
                        typeName: AntigravityTranscriptParser.stringArg(pending.args["TypeName"]),
                        prompt: AntigravityTranscriptParser.stringArg(pending.args["Prompt"]),
                        model: rawModel == "inherit" ? nil : rawModel
                    ))
                }
                return
            }
        }

        func finish() -> ParsedTranscript {
            let derivedStatus = deriveStatus()
            let transcript = Transcript(
                messages: messages,
                latestUsage: latestUsage,
                model: model,
                startedAt: startedAt,
                lastActivityAt: lastActivityAt,
                lastStopReason: lastStopReason
            )
            return ParsedTranscript(
                transcript: transcript,
                derivedStatus: derivedStatus,
                model: model,
                lastModified: lastModified ?? lastActivityAt,
                liveWork: SubagentLiveWork(messages: messages),
                nestedSpawns: nestedSpawns
            )
        }

        private func deriveStatus() -> TaskStatus {
            if hasTruncatedTrailingLine {
                return .working
            }
            guard lineCount > 0 else { return .notStarted }
            if lastLineStatus == "RUNNING" || lastLineStatus == "IN_PROGRESS" {
                return .working
            }
            if !pendingToolCalls.isEmpty {
                return .working
            }
            if lastLineType != "GENERIC", lastLineStatus == "ERROR" || lastLineStatus == "FAILED" {
                return .error
            }
            if lastLineStatus == "CANCELLED" || lastLineStatus == "INTERRUPTED" {
                return .interrupted
            }
            if lastLineType == "PLANNER_RESPONSE", lastLineStatus == "DONE" {
                return .done
            }
            return .working
        }
    }

    // MARK: - Private Utilities

    private static func parseISO8601(_ raw: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(raw))
    }

    private static func stringArg(_ value: JSONValue?) -> String? {
        value?.stringValue?.trimmedNonEmpty
    }

    private static func intArg(_ value: JSONValue?) -> Int? {
        if let int = value?.intValue { return int }
        if let text = value?.stringValue?.trimmedNonEmpty, let parsed = Int(text) {
            return parsed
        }
        return nil
    }

    private static func firstLine(of text: String) -> String {
        text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
    }

    private static func prettyJSON(_ dict: [String: JSONValue]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(JSONValue.object(dict)) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Scans `text` for top-level balanced `{ ... }` JSON object substrings,
    /// respecting quoted strings and escapes.
    static func jsonObjectSubstrings(in text: String) -> [String] {
        var objects: [String] = []
        var index = text.startIndex
        var depth = 0
        var start: String.Index?
        var inString = false
        var escaped = false

        while index < text.endIndex {
            let ch = text[index]
            if inString {
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
            } else if ch == "\"" {
                inString = true
            } else if ch == "{" {
                if depth == 0 { start = index }
                depth += 1
            } else if ch == "}", depth > 0 {
                depth -= 1
                if depth == 0, let open = start {
                    objects.append(String(text[open...index]))
                    start = nil
                }
            }
            index = text.index(after: index)
        }
        return objects
    }
}
