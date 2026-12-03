import Foundation

/// A readable name for an MCP tool, parsed from `mcp__<server>__<tool>`.
nonisolated struct MCPToolLabel: Equatable {
    let server: String
    let tool: String

    var title: String { "\(server) · \(tool)" }

    /// With `serverName`, the raw configured name from `mcp_server`, the
    /// server half keeps its casing and punctuation. Without it, the server
    /// is parsed from the tool name, which the CLI has already normalized.
    init?(toolName: String, serverName: String? = nil) {
        let prefix = "mcp__"
        guard toolName.hasPrefix(prefix) else { return nil }
        let rest = toolName.dropFirst(prefix.count)
        if let serverName, !serverName.isEmpty {
            let serverPrefix = Self.normalized(serverName) + "__"
            let rawTool = rest.hasPrefix(serverPrefix)
                ? String(rest.dropFirst(serverPrefix.count))
                : rest.components(separatedBy: "__").last ?? ""
            let displayServer = Self.stripConnectorPrefix(serverName)
            guard !rawTool.isEmpty, !displayServer.isEmpty else { return nil }
            server = displayServer
            tool = Self.toolName(rawTool)
            return
        }
        guard let separator = rest.range(of: "__") else { return nil }
        let rawServer = String(rest[..<separator.lowerBound])
        let rawTool = String(rest[separator.upperBound...])
        guard !rawServer.isEmpty, !rawTool.isEmpty else { return nil }
        server = Self.serverName(rawServer)
        tool = Self.toolName(rawTool)
    }

    /// The CLI replaces every character outside `[a-zA-Z0-9_-]` with `_`. For
    /// a `claude.ai ` connector it also collapses runs of `_` and trims a
    /// leading or trailing `_`.
    private static func normalized(_ serverName: String) -> String {
        var result = String(serverName.map { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") ? $0 : "_" })
        guard serverName.hasPrefix("claude.ai ") else { return result }
        var collapsed = ""
        for character in result where !(character == "_" && collapsed.last == "_") {
            collapsed.append(character)
        }
        result = collapsed
        if result.hasPrefix("_") { result.removeFirst() }
        if result.hasSuffix("_") { result.removeLast() }
        return result
    }

    private static func stripConnectorPrefix(_ serverName: String) -> String {
        let prefix = "claude.ai "
        guard serverName.hasPrefix(prefix) else { return serverName }
        let stripped = serverName.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
        return stripped.isEmpty ? serverName : stripped
    }

    private static func words(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "_" || $0 == "-" }).map(String.init)
    }

    private static func serverName(_ raw: String) -> String {
        let connectorPrefix = "claude_ai_"
        let stripped = raw.hasPrefix(connectorPrefix) && raw.count > connectorPrefix.count
            ? String(raw.dropFirst(connectorPrefix.count))
            : raw
        return words(stripped).map { word in
            word == word.lowercased() ? word.prefix(1).uppercased() + word.dropFirst() : word
        }.joined(separator: " ")
    }

    private static func toolName(_ raw: String) -> String {
        let phrase = words(raw).joined(separator: " ")
        return phrase.prefix(1).uppercased() + phrase.dropFirst()
    }
}
