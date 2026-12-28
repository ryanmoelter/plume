import Foundation

/// JSON-RPC 2.0 envelope and ACP v1 payload helpers for `agy acp`.
nonisolated enum ACPRPC {
    static let protocolVersion = 1

    /// Either JSON-RPC request ID form. Plume mints integers; the server may
    /// send either an integer or a string.
    enum RequestID: Hashable, Codable, Sendable {
        case number(Int)
        case string(String)

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let value = try? container.decode(Int.self) {
                self = .number(value)
            } else {
                self = .string(try container.decode(String.self))
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .number(let value): try container.encode(value)
            case .string(let value): try container.encode(value)
            }
        }

        init?(json: JSONValue) {
            switch json {
            case .number(let value):
                guard let intValue = Int(exactly: value) else { return nil }
                self = .number(intValue)
            case .string(let value):
                self = .string(value)
            default:
                return nil
            }
        }

        var json: JSONValue {
            switch self {
            case .number(let value): .number(Double(value))
            case .string(let value): .string(value)
            }
        }

        /// Distinguishes numeric `5` from string `"5"` when keyed as a string.
        var stableKey: String {
            switch self {
            case .number(let value): "number:\(value)"
            case .string(let value): "string:\(value)"
            }
        }
    }

    /// The error codes the ACP v1 specification gives a meaning of its own.
    enum ErrorCode {
        static let authenticationRequired = -32000
        /// What `session/load` answers for a conversation that doesn't exist.
        static let resourceNotFound = -32002
    }

    struct ErrorBody: Decodable, Equatable, Sendable {
        let code: Int
        let message: String
        let data: JSONValue?

        init(code: Int, message: String, data: JSONValue? = nil) {
            self.code = code
            self.message = message
            self.data = data
        }

        init?(json: JSONValue) {
            guard case .object(let fields) = json,
                  case .string(let message)? = fields["message"]
            else { return nil }
            let code: Int
            if case .number(let value)? = fields["code"],
               let exact = Int(exactly: value) {
                code = exact
            } else {
                code = 0
            }
            let data = fields["data"].flatMap { $0 == .null ? nil : $0 }
            self.init(code: code, message: message, data: data)
        }
    }

    enum Incoming: Equatable, Sendable {
        case response(id: RequestID, result: JSONValue)
        case failure(id: RequestID, error: ErrorBody)
        case serverRequest(id: RequestID, method: String, params: JSONValue)
        case notification(method: String, params: JSONValue)
    }

    /// Forgiving JSON-RPC 2.0 decoder: accepts lines whether `"jsonrpc"` is
    /// present or omitted, routing purely by JSON-RPC message shape.
    static func decode(line: String) -> Incoming? {
        guard let data = line.data(using: .utf8),
              let root = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object(let fields) = root
        else { return nil }

        let id = fields["id"].flatMap(RequestID.init(json:))

        if case .string(let method)? = fields["method"] {
            let params = fields["params"] ?? .null
            if let id {
                return .serverRequest(id: id, method: method, params: params)
            }
            return .notification(method: method, params: params)
        }

        guard let id else { return nil }
        if let error = fields["error"], error != .null {
            let body = ErrorBody(json: error) ?? Self.fallbackErrorBody(from: error)
            return .failure(id: id, error: body)
        }
        guard let result = fields["result"] else { return nil }
        return .response(id: id, result: result)
    }

    private static func fallbackErrorBody(from error: JSONValue) -> ErrorBody {
        let code: Int
        let data: JSONValue?
        if case .object(let fields) = error {
            if case .number(let value)? = fields["code"],
               let exact = Int(exactly: value) {
                code = exact
            } else {
                code = 0
            }
            data = fields["data"].flatMap { $0 == .null ? nil : $0 }
        } else {
            code = 0
            data = nil
        }
        let message = error.stringValue ?? "JSON-RPC error \(code)"
        return ErrorBody(code: code, message: message, data: data)
    }

    // MARK: - Envelope Encoding

    static func encodeRequest(id: RequestID, method: String, params: JSONValue) -> String? {
        encodeObject([
            "jsonrpc": .string("2.0"),
            "id": id.json,
            "method": .string(method),
            "params": params
        ])
    }

    static func encodeNotification(method: String, params: JSONValue? = nil) -> String? {
        var fields: [String: JSONValue] = [
            "jsonrpc": .string("2.0"),
            "method": .string(method)
        ]
        if let params, params != .null {
            fields["params"] = params
        }
        return encodeObject(fields)
    }

    static func encodeResponse(id: RequestID, result: JSONValue) -> String? {
        encodeObject([
            "jsonrpc": .string("2.0"),
            "id": id.json,
            "result": result
        ])
    }

    static func encodeError(id: RequestID, code: Int, message: String, data: JSONValue? = nil) -> String? {
        var error: [String: JSONValue] = [
            "code": .number(Double(code)),
            "message": .string(message)
        ]
        if let data, data != .null {
            error["data"] = data
        }
        return encodeObject([
            "jsonrpc": .string("2.0"),
            "id": id.json,
            "error": .object(error)
        ])
    }

    private static func encodeObject(_ fields: [String: JSONValue]) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let data = try? encoder.encode(JSONValue.object(fields)) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Outgoing ACP v1 Payloads

    static func initializeParams(
        clientName: String = "plume",
        clientTitle: String = "Plume",
        clientVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    ) -> JSONValue {
        .object([
            "protocolVersion": .number(Double(protocolVersion)),
            "clientCapabilities": .object([
                "elicitation": .object([
                    "form": .object([:])
                ])
            ]),
            "clientInfo": .object([
                "name": .string(clientName),
                "title": .string(clientTitle),
                "version": .string(clientVersion)
            ])
        ])
    }

    private static func antigravityMeta(
        systemPromptAppend: String? = nil,
        eagerMcpServers: [String] = []
    ) -> JSONValue? {
        var antigravity: [String: JSONValue] = [:]
        if let append = systemPromptAppend?.trimmingCharacters(in: .whitespacesAndNewlines),
           !append.isEmpty {
            antigravity["systemPrompt"] = .object([
                "append": .string(append)
            ])
        }
        if !eagerMcpServers.isEmpty {
            antigravity["eagerMcpServers"] = .array(eagerMcpServers.map(JSONValue.string))
        }
        guard !antigravity.isEmpty else { return nil }
        return .object(["antigravity": .object(antigravity)])
    }

    static func sessionNewParams(
        cwd: String,
        mcpServers: [JSONValue] = [],
        additionalDirectories: [String] = [],
        systemPromptAppend: String? = nil,
        eagerMcpServers: [String] = []
    ) -> JSONValue {
        var params: [String: JSONValue] = [
            "cwd": .string(cwd),
            "mcpServers": .array(mcpServers)
        ]
        let directories = additionalDirectories.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !directories.isEmpty {
            params["additionalDirectories"] = .array(directories.map(JSONValue.string))
        }
        if let meta = antigravityMeta(
            systemPromptAppend: systemPromptAppend,
            eagerMcpServers: eagerMcpServers
        ) {
            params["_meta"] = meta
        }
        return .object(params)
    }

    static func sessionLoadParams(
        sessionID: String,
        cwd: String,
        mcpServers: [JSONValue] = [],
        additionalDirectories: [String] = [],
        eagerMcpServers: [String] = []
    ) -> JSONValue {
        var params: [String: JSONValue] = [
            "sessionId": .string(sessionID),
            "cwd": .string(cwd),
            "mcpServers": .array(mcpServers)
        ]
        let directories = additionalDirectories.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !directories.isEmpty {
            params["additionalDirectories"] = .array(directories.map(JSONValue.string))
        }
        if let meta = antigravityMeta(eagerMcpServers: eagerMcpServers) {
            params["_meta"] = meta
        }
        return .object(params)
    }

    static func sessionResumeParams(
        sessionID: String,
        cwd: String,
        mcpServers: [JSONValue] = [],
        additionalDirectories: [String] = [],
        eagerMcpServers: [String] = []
    ) -> JSONValue {
        var params: [String: JSONValue] = [
            "sessionId": .string(sessionID),
            "cwd": .string(cwd),
            "mcpServers": .array(mcpServers)
        ]
        let directories = additionalDirectories.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !directories.isEmpty {
            params["additionalDirectories"] = .array(directories.map(JSONValue.string))
        }
        if let meta = antigravityMeta(eagerMcpServers: eagerMcpServers) {
            params["_meta"] = meta
        }
        return .object(params)
    }

    static func sessionListParams(cwd: String?, cursor: String? = nil) -> JSONValue {
        var params: [String: JSONValue] = [:]
        if let cwd, !cwd.isEmpty {
            params["cwd"] = .string(cwd)
        }
        if let cursor, !cursor.isEmpty {
            params["cursor"] = .string(cursor)
        }
        return .object(params)
    }

    static func promptBlocks(
        from blocks: [UserContentBlock],
        supportsImages: Bool
    ) -> [JSONValue] {
        var result: [JSONValue] = []
        for block in blocks {
            switch block {
            case .text(let text):
                result.append(.object([
                    "type": .string("text"),
                    "text": .string(text)
                ]))
            case .image(let image):
                guard supportsImages else { continue }
                result.append(.object([
                    "type": .string("image"),
                    "data": .string(image.base64),
                    "mimeType": .string(image.mediaType)
                ]))
            }
        }
        return result
    }

    static func sessionPromptParams(
        sessionID: String,
        prompt: [JSONValue]
    ) -> JSONValue {
        .object([
            "sessionId": .string(sessionID),
            "prompt": .array(prompt)
        ])
    }

    static func sessionCancelParams(sessionID: String) -> JSONValue {
        .object([
            "sessionId": .string(sessionID)
        ])
    }

    static func setConfigOptionParams(
        sessionID: String,
        configID: String,
        value: String
    ) -> JSONValue {
        .object([
            "sessionId": .string(sessionID),
            "configId": .string(configID),
            "value": .string(value)
        ])
    }

    static func setModeParams(sessionID: String, modeID: String) -> JSONValue {
        .object([
            "sessionId": .string(sessionID),
            "modeId": .string(modeID)
        ])
    }

    static func setModelParams(sessionID: String, modelID: String) -> JSONValue {
        .object([
            "sessionId": .string(sessionID),
            "modelId": .string(modelID)
        ])
    }

    static func permissionSelectedResponse(optionID: String) -> JSONValue {
        .object([
            "outcome": .object([
                "outcome": .string("selected"),
                "optionId": .string(optionID)
            ])
        ])
    }

    static func permissionCancelledResponse() -> JSONValue {
        .object([
            "outcome": .object([
                "outcome": .string("cancelled")
            ])
        ])
    }

    static func elicitationAcceptResult(content: [String: JSONValue]) -> JSONValue {
        .object([
            "action": .string("accept"),
            "content": .object(content)
        ])
    }

    static func elicitationDeclineResult(cancelled: Bool) -> JSONValue {
        .object([
            "action": .string(cancelled ? "cancel" : "decline")
        ])
    }

    /// Parsed `elicitation/create` form request and answer encoder matching
    /// `agy acp`'s schema conventions (`qN` + optional companion `qN_other`).
    struct ElicitationForm: Equatable, Sendable {
        struct Option: Equatable, Sendable {
            let const: String
            let title: String
        }

        enum FieldKind: Equatable, Sendable {
            case singleSelect([Option])
            case multiSelect([Option])
            case freeText
        }

        struct Field: Equatable, Sendable {
            let key: String
            let otherKey: String?
            let kind: FieldKind
            let question: InteractiveToolPayload.AskedQuestion
            let isRequired: Bool
        }

        let toolCallID: String?
        let message: String?
        let fields: [Field]

        var questions: [InteractiveToolPayload.AskedQuestion] {
            fields.map(\.question)
        }

        init?(params: JSONValue) {
            if let mode = params["mode"]?.stringValue, mode != "form" {
                return nil
            }
            guard let schema = params["requestedSchema"],
                  let schemaObject = schema.objectValue
            else { return nil }

            if let schemaType = schemaObject["type"]?.stringValue, schemaType != "object" {
                return nil
            }
            guard let properties = schemaObject["properties"]?.objectValue, !properties.isEmpty else {
                return nil
            }

            let requiredKeys = Set((schemaObject["required"]?.arrayValue ?? []).compactMap(\.stringValue))
            let message = params["message"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let nonEmptyMessage = (message?.isEmpty == false) ? message : nil
            let toolCallID = params["toolCallId"]?.stringValue

            // Parse all property kinds first so required-field validation and
            // companion `<base>_other` pairing see exact parsed types.
            var parsedKinds: [String: FieldKind] = [:]
            for (key, property) in properties {
                guard property.objectValue != nil,
                      let kind = Self.parseFieldKind(property: property)
                else { continue }
                parsedKinds[key] = kind
            }

            // Reject schemas with any unsupported or missing required field.
            for requiredKey in requiredKeys where parsedKinds[requiredKey] == nil {
                return nil
            }

            // Pair `<base>_other` only when `<base>` is single/multi-select and
            // `<base>_other` is a plain string free-text field.
            var companionOtherByBase: [String: String] = [:]
            var consumedOtherKeys = Set<String>()
            for key in properties.keys where key.hasSuffix("_other") {
                let base = String(key.dropLast("_other".count))
                guard !base.isEmpty,
                      let baseKind = parsedKinds[base],
                      let otherKind = parsedKinds[key],
                      otherKind == .freeText
                else { continue }
                switch baseKind {
                case .singleSelect, .multiSelect:
                    companionOtherByBase[base] = key
                    consumedOtherKeys.insert(key)
                case .freeText:
                    break
                }
            }

            let primaryKeys = properties.keys
                .filter { !consumedOtherKeys.contains($0) && parsedKinds[$0] != nil }
                .sorted(by: Self.compareFieldKeys)

            var rawFields: [(key: String, otherKey: String?, kind: FieldKind, header: String, questionText: String, isRequired: Bool)] = []
            for key in primaryKeys {
                guard let property = properties[key],
                      let rawKind = parsedKinds[key]
                else { continue }
                let otherKey = companionOtherByBase[key]

                let kind: FieldKind
                switch rawKind {
                case .singleSelect(let options):
                    kind = .singleSelect(Self.disambiguateOptions(options))
                case .multiSelect(let options):
                    kind = .multiSelect(Self.disambiguateOptions(options))
                case .freeText:
                    kind = .freeText
                }

                let rawTitle = property["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let rawDescription = property["description"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = (rawTitle?.isEmpty == false) ? rawTitle : nil
                let description = (rawDescription?.isEmpty == false) ? rawDescription : nil

                let header: String
                let questionText: String
                if let title, let description, title != description {
                    header = title
                    questionText = description
                } else if let description {
                    header = ""
                    questionText = description
                } else if let title {
                    header = ""
                    questionText = title
                } else if primaryKeys.count == 1, let nonEmptyMessage {
                    header = ""
                    questionText = nonEmptyMessage
                } else {
                    header = ""
                    questionText = key
                }

                rawFields.append((
                    key: key,
                    otherKey: otherKey,
                    kind: kind,
                    header: header,
                    questionText: questionText,
                    isRequired: requiredKeys.contains(key)
                ))
            }

            // Disambiguate duplicate question texts so every AskedQuestion.question is unique.
            var questionCounts: [String: Int] = [:]
            for field in rawFields {
                questionCounts[field.questionText, default: 0] += 1
            }
            let prefixedTexts = rawFields.map { field -> String in
                guard questionCounts[field.questionText, default: 0] > 1 else {
                    return field.questionText
                }
                if !field.header.isEmpty {
                    return "\(field.header): \(field.questionText)"
                }
                return "\(field.questionText) (\(field.key))"
            }
            var prefixedCounts: [String: Int] = [:]
            for text in prefixedTexts {
                prefixedCounts[text, default: 0] += 1
            }
            var seenQuestions = Set<String>()
            var parsedFields: [Field] = []
            for (index, field) in rawFields.enumerated() {
                var finalQuestion = prefixedTexts[index]
                if prefixedCounts[finalQuestion, default: 0] > 1 || seenQuestions.contains(finalQuestion) {
                    finalQuestion = "\(field.questionText) (\(field.key))"
                }
                if !seenQuestions.insert(finalQuestion).inserted {
                    var suffix = 2
                    var candidate = "\(finalQuestion) (\(suffix))"
                    while !seenQuestions.insert(candidate).inserted {
                        suffix += 1
                        candidate = "\(finalQuestion) (\(suffix))"
                    }
                    finalQuestion = candidate
                }

                let askOptions: [InteractiveToolPayload.AskedQuestion.Option]
                let multiSelect: Bool
                switch field.kind {
                case .singleSelect(let options):
                    multiSelect = false
                    askOptions = options.map { .init(label: $0.title, description: "") }
                case .multiSelect(let options):
                    multiSelect = true
                    askOptions = options.map { .init(label: $0.title, description: "") }
                case .freeText:
                    multiSelect = false
                    askOptions = []
                }

                parsedFields.append(Field(
                    key: field.key,
                    otherKey: field.otherKey,
                    kind: field.kind,
                    question: InteractiveToolPayload.AskedQuestion(
                        id: field.key,
                        header: field.header,
                        question: finalQuestion,
                        multiSelect: multiSelect,
                        options: askOptions
                    ),
                    isRequired: field.isRequired
                ))
            }

            guard !parsedFields.isEmpty else { return nil }
            self.toolCallID = toolCallID
            self.message = nonEmptyMessage
            self.fields = parsedFields
        }

        func encodeAnswers(_ answers: [String: String]) -> [String: JSONValue] {
            var content: [String: JSONValue] = [:]
            for field in fields {
                guard let raw = answers[field.question.question] ?? answers[field.key] else { continue }
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }

                switch field.kind {
                case .singleSelect(let options):
                    if let matched = options.first(where: { $0.title == trimmed })
                        ?? options.first(where: { $0.const == trimmed }) {
                        content[field.key] = .string(matched.const)
                    } else if let otherKey = field.otherKey {
                        content[otherKey] = .string(trimmed)
                    } else {
                        content[field.key] = .string(trimmed)
                    }

                case .multiSelect(let options):
                    let parsed = Self.splitMultiSelectAnswer(trimmed, options: options)
                    var values = parsed.consts
                    if let other = parsed.other {
                        if let otherKey = field.otherKey {
                            content[otherKey] = .string(other)
                        } else {
                            values.append(other)
                        }
                    }
                    if !values.isEmpty {
                        content[field.key] = .array(values.map(JSONValue.string))
                    }

                case .freeText:
                    content[field.key] = .string(trimmed)
                }
            }
            return content
        }

        private static func parseFieldKind(property: JSONValue) -> FieldKind? {
            if let oneOf = property["oneOf"]?.arrayValue, !oneOf.isEmpty {
                let options = parseChoiceOptions(oneOf)
                return options.isEmpty ? nil : .singleSelect(options)
            }
            if property["type"]?.stringValue == "array",
               let anyOf = property["items"]?["anyOf"]?.arrayValue,
               !anyOf.isEmpty {
                let options = parseChoiceOptions(anyOf)
                return options.isEmpty ? nil : .multiSelect(options)
            }
            if property["type"]?.stringValue == "string" {
                return .freeText
            }
            return nil
        }

        private static func parseChoiceOptions(_ raw: [JSONValue]) -> [Option] {
            raw.compactMap { entry in
                let rawConst = entry["const"]?.stringValue
                let rawTitle = entry["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = (rawTitle?.isEmpty == false) ? rawTitle : nil
                guard let constValue = rawConst ?? title else { return nil }
                return Option(const: constValue, title: title ?? constValue)
            }
        }

        private static func disambiguateOptions(_ options: [Option]) -> [Option] {
            var counts: [String: Int] = [:]
            for option in options {
                counts[option.title, default: 0] += 1
            }
            var result = options.map { option -> Option in
                if counts[option.title, default: 0] > 1 {
                    return Option(const: option.const, title: "\(option.title) (\(option.const))")
                }
                return option
            }
            var seen = Set<String>()
            for index in result.indices {
                let candidate = result[index].title
                if !seen.insert(candidate).inserted {
                    var suffix = 2
                    var unique = "\(candidate) (\(suffix))"
                    while !seen.insert(unique).inserted {
                        suffix += 1
                        unique = "\(candidate) (\(suffix))"
                    }
                    result[index] = Option(const: result[index].const, title: unique)
                }
            }
            return result
        }

        private static func splitMultiSelectAnswer(
            _ raw: String,
            options: [Option]
        ) -> (consts: [String], other: String?) {
            let candidatesByTitle = options.sorted { $0.title.count > $1.title.count }
            let candidatesByConst = options.sorted { $0.const.count > $1.const.count }
            let separator = ", "

            var remaining = raw[...]
            var consts: [String] = []
            var seenConsts = Set<String>()
            var otherParts: [String] = []

            while !remaining.isEmpty {
                while remaining.hasPrefix(" ") || remaining.hasPrefix("\t") {
                    remaining = remaining.dropFirst()
                }
                guard !remaining.isEmpty else { break }

                if let matched = matchOptionPrefix(in: remaining, candidates: candidatesByTitle, key: \.title, separator: separator)
                    ?? matchOptionPrefix(in: remaining, candidates: candidatesByConst, key: \.const, separator: separator) {
                    if seenConsts.insert(matched.option.const).inserted {
                        consts.append(matched.option.const)
                    }
                    remaining = matched.rest
                    continue
                }

                if let range = remaining.range(of: separator) {
                    let segment = remaining[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !segment.isEmpty {
                        otherParts.append(segment)
                    }
                    remaining = remaining[range.upperBound...]
                } else {
                    let segment = remaining.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !segment.isEmpty {
                        otherParts.append(segment)
                    }
                    break
                }
            }

            let joinedOther = otherParts.joined(separator: separator).trimmingCharacters(in: .whitespacesAndNewlines)
            return (consts, joinedOther.isEmpty ? nil : joinedOther)
        }

        private static func matchOptionPrefix(
            in text: Substring,
            candidates: [Option],
            key: KeyPath<Option, String>,
            separator: String
        ) -> (option: Option, rest: Substring)? {
            for candidate in candidates {
                let token = candidate[keyPath: key]
                guard !token.isEmpty else { continue }
                if text == token {
                    return (candidate, text[text.endIndex...])
                }
                let prefix = token + separator
                if text.hasPrefix(prefix) {
                    return (candidate, text.dropFirst(prefix.count))
                }
            }
            return nil
        }

        private static func compareFieldKeys(_ lhs: String, _ rhs: String) -> Bool {
            switch (questionIndex(of: lhs), questionIndex(of: rhs)) {
            case (let l?, let r?):
                return l != r ? l < r : lhs < rhs
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            case (nil, nil):
                return lhs < rhs
            }
        }

        private static func questionIndex(of key: String) -> Int? {
            guard key.hasPrefix("q"), key.count > 1 else { return nil }
            let digits = key.dropFirst()
            guard digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(digits)
        }
    }

    // MARK: - Parsed ACP v1 Structures

    struct PromptCapabilities: Equatable, Sendable {
        let image: Bool
        let audio: Bool
        let embeddedContext: Bool

        init(image: Bool = false, audio: Bool = false, embeddedContext: Bool = false) {
            self.image = image
            self.audio = audio
            self.embeddedContext = embeddedContext
        }

        init(json: JSONValue?) {
            self.image = json?["image"]?.boolValue ?? false
            self.audio = json?["audio"]?.boolValue ?? false
            self.embeddedContext = json?["embeddedContext"]?.boolValue ?? false
        }
    }

    struct AgentCapabilities: Equatable, Sendable {
        let loadSession: Bool
        let supportsList: Bool
        let supportsResume: Bool
        let supportsAdditionalDirectories: Bool
        let promptCapabilities: PromptCapabilities

        init(
            loadSession: Bool = false,
            supportsList: Bool = false,
            supportsResume: Bool = false,
            supportsAdditionalDirectories: Bool = false,
            promptCapabilities: PromptCapabilities = PromptCapabilities()
        ) {
            self.loadSession = loadSession
            self.supportsList = supportsList
            self.supportsResume = supportsResume
            self.supportsAdditionalDirectories = supportsAdditionalDirectories
            self.promptCapabilities = promptCapabilities
        }

        init(initializeResult: JSONValue) {
            let caps = initializeResult["agentCapabilities"] ?? initializeResult
            self.loadSession = caps["loadSession"]?.boolValue ?? caps["load_session"]?.boolValue ?? false
            let listValue = caps["sessionCapabilities"]?["list"] ?? caps["session_capabilities"]?["list"]
            self.supportsList = (listValue?.objectValue != nil) || (listValue?.boolValue == true)
            let resumeValue = caps["sessionCapabilities"]?["resume"] ?? caps["session_capabilities"]?["resume"]
            self.supportsResume = (resumeValue?.objectValue != nil) || (resumeValue?.boolValue == true)
            let additionalDirsValue = caps["sessionCapabilities"]?["additionalDirectories"]
                ?? caps["session_capabilities"]?["additionalDirectories"]
                ?? caps["sessionCapabilities"]?["additional_directories"]
                ?? caps["session_capabilities"]?["additional_directories"]
            self.supportsAdditionalDirectories = (additionalDirsValue?.objectValue != nil)
                || (additionalDirsValue?.boolValue == true)
            self.promptCapabilities = PromptCapabilities(json: caps["promptCapabilities"])
        }
    }

    struct ListedSession: Equatable, Sendable {
        let sessionID: String
        let cwd: String
        let title: String?
        let updatedAt: Date?

        init(
            sessionID: String,
            cwd: String,
            title: String? = nil,
            updatedAt: Date? = nil
        ) {
            self.sessionID = sessionID
            self.cwd = cwd
            self.title = title
            self.updatedAt = updatedAt
        }

        init?(json: JSONValue) {
            let rawID = json["sessionId"]?.stringValue ?? json["session_id"]?.stringValue
            guard let id = rawID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                return nil
            }
            let cwd = json["cwd"]?.stringValue ?? ""
            let rawTitle = json["title"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (rawTitle?.isEmpty == false) ? rawTitle : nil
            let rawUpdatedAt = json["updatedAt"]?.stringValue ?? json["updated_at"]?.stringValue
            let updatedAt = rawUpdatedAt.flatMap(ACPRPC.parseISO8601Date)
            self.init(sessionID: id, cwd: cwd, title: title, updatedAt: updatedAt)
        }
    }

    struct SessionListResponse: Equatable, Sendable {
        let sessions: [ListedSession]
        let nextCursor: String?

        init(sessions: [ListedSession] = [], nextCursor: String? = nil) {
            self.sessions = sessions
            self.nextCursor = nextCursor
        }

        init(json: JSONValue) {
            self.sessions = (json["sessions"]?.arrayValue ?? []).compactMap(ListedSession.init(json:))
            let rawCursor = json["nextCursor"]?.stringValue ?? json["next_cursor"]?.stringValue
            let trimmedCursor = rawCursor?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.nextCursor = (trimmedCursor?.isEmpty == false) ? trimmedCursor : nil
        }
    }

    static func parseISO8601Date(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(trimmed))
            ?? (try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(trimmed))
    }

    struct ConfigOptionChoice: Equatable, Sendable {
        let value: String
        let name: String
        let description: String?
        let group: String?
    }

    struct ConfigOption: Equatable, Sendable {
        let id: String
        let name: String
        let description: String?
        let category: String?
        let type: String?
        let currentValue: String?
        let options: [ConfigOptionChoice]

        init?(json: JSONValue) {
            guard let id = json["id"]?.stringValue, !id.isEmpty else { return nil }
            self.id = id
            self.name = json["name"]?.stringValue ?? id
            self.description = json["description"]?.stringValue
            self.category = json["category"]?.stringValue
            self.type = json["type"]?.stringValue
            self.currentValue = json["currentValue"]?.stringValue
            self.options = Self.parseChoices(json["options"]?.arrayValue ?? [])
        }

        private static func parseChoices(_ raw: [JSONValue]) -> [ConfigOptionChoice] {
            var choices: [ConfigOptionChoice] = []
            for entry in raw {
                if let nested = entry["options"]?.arrayValue {
                    let groupName = entry["name"]?.stringValue ?? entry["group"]?.stringValue
                    for item in nested {
                        guard let value = item["value"]?.stringValue else { continue }
                        choices.append(ConfigOptionChoice(
                            value: value,
                            name: item["name"]?.stringValue ?? value,
                            description: item["description"]?.stringValue,
                            group: groupName
                        ))
                    }
                } else if let value = entry["value"]?.stringValue {
                    choices.append(ConfigOptionChoice(
                        value: value,
                        name: entry["name"]?.stringValue ?? value,
                        description: entry["description"]?.stringValue,
                        group: nil
                    ))
                }
            }
            return choices
        }
    }

    struct ModeInfo: Equatable, Sendable {
        let id: String
        let name: String
        let description: String?

        init?(json: JSONValue) {
            guard let id = json["id"]?.stringValue, !id.isEmpty else { return nil }
            self.id = id
            self.name = json["name"]?.stringValue ?? id
            self.description = json["description"]?.stringValue
        }
    }

    struct ModesState: Equatable, Sendable {
        let currentModeID: String?
        let availableModes: [ModeInfo]

        init?(json: JSONValue?) {
            guard let json, json.objectValue != nil else { return nil }
            self.currentModeID = json["currentModeId"]?.stringValue
            self.availableModes = (json["availableModes"]?.arrayValue ?? []).compactMap(ModeInfo.init(json:))
        }
    }

    struct ModelInfo: Equatable, Sendable {
        let modelID: String
        let name: String
        let description: String?

        init?(json: JSONValue) {
            guard let id = json["modelId"]?.stringValue ?? json["id"]?.stringValue, !id.isEmpty else {
                return nil
            }
            self.modelID = id
            self.name = json["name"]?.stringValue ?? id
            self.description = json["description"]?.stringValue
        }
    }

    struct ModelsState: Equatable, Sendable {
        let currentModelID: String?
        let availableModels: [ModelInfo]

        init?(json: JSONValue?) {
            guard let json, json.objectValue != nil else { return nil }
            self.currentModelID = json["currentModelId"]?.stringValue
            self.availableModels = (json["availableModels"]?.arrayValue ?? []).compactMap(ModelInfo.init(json:))
        }
    }

    struct SessionConfiguration: Equatable, Sendable {
        let configOptions: [ConfigOption]
        let modes: ModesState?
        let models: ModelsState?

        init(json: JSONValue) {
            self.configOptions = (json["configOptions"]?.arrayValue ?? []).compactMap(ConfigOption.init(json:))
            self.modes = ModesState(json: json["modes"])
            self.models = ModelsState(json: json["models"])
        }

        func configOption(category: String, fallbackIDs: [String] = []) -> ConfigOption? {
            if let byCategory = configOptions.first(where: { $0.category == category }) {
                return byCategory
            }
            return configOptions.first { fallbackIDs.contains($0.id) }
        }
    }

    struct PermissionOption: Equatable, Sendable {
        let optionID: String
        let name: String
        let kind: String?

        init?(json: JSONValue) {
            guard let optionID = json["optionId"]?.stringValue, !optionID.isEmpty else { return nil }
            self.optionID = optionID
            self.name = json["name"]?.stringValue ?? optionID
            self.kind = json["kind"]?.stringValue
        }

        var allowsAction: Bool {
            switch kind {
            case "allow_once", "allow_always":
                return true
            case "reject_once", "reject_always":
                return false
            default:
                let lowered = optionID.lowercased()
                return !lowered.contains("reject") && !lowered.contains("deny") && !lowered.contains("cancel")
            }
        }
    }

    /// Parsed `session/prompt` response. Token counts under `usage` are the
    /// cumulative sum across every LLM call in that turn, not current context
    /// window occupancy (which arrives in `usage_update` notifications).
    struct PromptResponse: Equatable, Sendable {
        let stopReason: String?
        let errorMessage: String?
        let inputTokens: Int?
        let outputTokens: Int?
        let totalTokens: Int?
        let cachedReadTokens: Int?
        let cachedWriteTokens: Int?
        let thoughtTokens: Int?
        let costUSD: Double?

        init(json: JSONValue) {
            self.stopReason = json["stopReason"]?.stringValue
            let rawError = json["error"]?.stringValue
                ?? json["error"]?["message"]?.stringValue
                ?? json["message"]?.stringValue
            let trimmedError = rawError?.trimmingCharacters(in: .whitespacesAndNewlines)
            self.errorMessage = (trimmedError?.isEmpty == false) ? trimmedError : nil
            let usage = json["usage"]
            self.inputTokens = usage?["inputTokens"]?.intValue
            self.outputTokens = usage?["outputTokens"]?.intValue
            self.totalTokens = usage?["totalTokens"]?.intValue
            self.cachedReadTokens = usage?["cachedReadTokens"]?.intValue
            self.cachedWriteTokens = usage?["cachedWriteTokens"]?.intValue
            self.thoughtTokens = usage?["thoughtTokens"]?.intValue
            if let cost = json["cost"] ?? usage?["cost"],
               let amount = cost["amount"]?.doubleValue {
                let currency = cost["currency"]?.stringValue
                self.costUSD = (currency == nil || currency == "USD") ? amount : nil
            } else {
                self.costUSD = nil
            }
        }
    }
}
