import Foundation

@MainActor
struct CodexChildSessionTools {
    let role: PlumeMCPServer.Role
    /// Passed what the user's approval of the call covers, if they gave one.
    let run: (PlumeMCPServer.ToolCall, ChildSessionPermissions.Terms?) async -> PlumeMCPServer.ToolResult
    /// What a start with these arguments would do now.
    var startTerms: ([String: JSONValue]) -> ChildSessionPermissions.Terms? = { _ in nil }

    var definitions: [JSONValue] {
        role.tools.map { tool in
            var description = ChildSessionFormats.description(of: tool, role: role)
            if tool == .sendMessage, role.parentID != nil {
                description += " The final reply from a turn your parent started reaches it automatically. Finish your turn after sending so Plume can deliver queued notes."
            } else if tool == .startSession {
                description += " A Codex parent starts fresh sessions only. Use a native subagent for a quick lookup that must finish before you continue. Reports arrive as later turns; do not poll."
            }
            return .object([
                "type": .string("function"),
                "name": .string(tool.codexName),
                "description": .string(description),
                "inputSchema": ChildSessionFormats.inputSchema(of: tool, role: role, parentProvider: .codex)
            ])
        }
    }

    func call(_ params: JSONValue, toolUseID: String?) -> PlumeMCPServer.ToolCall? {
        guard params["namespace"] == nil || params["namespace"] == .null,
              let name = params["tool"]?.stringValue,
              let tool = role.tools.first(where: { $0.codexName == name }),
              let arguments = params["arguments"]?.objectValue
        else { return nil }
        return .init(tool: tool, arguments: arguments, toolUseID: toolUseID)
    }
}

nonisolated extension PlumeMCPTool {
    var codexName: String { "plume_" + rawValue }

    func matches(_ name: String) -> Bool { name == qualifiedName || name == codexName }
}
