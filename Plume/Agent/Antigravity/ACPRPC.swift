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
            "clientCapabilities": .object([:]),
            "clientInfo": .object([
                "name": .string(clientName),
                "title": .string(clientTitle),
                "version": .string(clientVersion)
            ])
        ])
    }

    static func sessionNewParams(
        cwd: String,
        mcpServers: [JSONValue] = [],
        systemPromptAppend: String? = nil
    ) -> JSONValue {
        var params: [String: JSONValue] = [
            "cwd": .string(cwd),
            "mcpServers": .array(mcpServers)
        ]
        if let append = systemPromptAppend?.trimmingCharacters(in: .whitespacesAndNewlines),
           !append.isEmpty {
            params["_meta"] = .object([
                "antigravity": .object([
                    "systemPrompt": .object([
                        "append": .string(append)
                    ])
                ])
            ])
        }
        return .object(params)
    }

    static func sessionLoadParams(
        sessionID: String,
        cwd: String,
        mcpServers: [JSONValue] = []
    ) -> JSONValue {
        .object([
            "sessionId": .string(sessionID),
            "cwd": .string(cwd),
            "mcpServers": .array(mcpServers)
        ])
    }

    static func sessionResumeParams(
        sessionID: String,
        cwd: String,
        mcpServers: [JSONValue] = []
    ) -> JSONValue {
        .object([
            "sessionId": .string(sessionID),
            "cwd": .string(cwd),
            "mcpServers": .array(mcpServers)
        ])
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
        let supportsResume: Bool
        let promptCapabilities: PromptCapabilities

        init(
            loadSession: Bool = false,
            supportsResume: Bool = false,
            promptCapabilities: PromptCapabilities = PromptCapabilities()
        ) {
            self.loadSession = loadSession
            self.supportsResume = supportsResume
            self.promptCapabilities = promptCapabilities
        }

        init(initializeResult: JSONValue) {
            let caps = initializeResult["agentCapabilities"] ?? initializeResult
            self.loadSession = caps["loadSession"]?.boolValue ?? false
            let resumeValue = caps["sessionCapabilities"]?["resume"]
            self.supportsResume = (resumeValue?.objectValue != nil) || (resumeValue?.boolValue == true)
            self.promptCapabilities = PromptCapabilities(json: caps["promptCapabilities"])
        }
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
