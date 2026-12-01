import Foundation

/// A readable name for an MCP tool, parsed from `mcp__<server>__<tool>`.
nonisolated struct MCPToolLabel: Equatable {
    let server: String
    let tool: String

    var title: String { "\(server) · \(tool)" }

    init?(toolName: String) {
        let prefix = "mcp__"
        guard toolName.hasPrefix(prefix) else { return nil }
        let rest = toolName.dropFirst(prefix.count)
        guard let separator = rest.range(of: "__") else { return nil }
        let rawServer = String(rest[..<separator.lowerBound])
        let rawTool = String(rest[separator.upperBound...])
        guard !rawServer.isEmpty, !rawTool.isEmpty else { return nil }
        server = Self.serverName(rawServer)
        tool = Self.toolName(rawTool)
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
