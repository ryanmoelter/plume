import Testing
@testable import Plume

struct MCPToolLabelTests {
    @Test func connectorServerDropsItsPrefix() throws {
        let label = try #require(MCPToolLabel(toolName: "mcp__claude_ai_CircleCI__get_run_failure_report"))
        #expect(label.server == "CircleCI")
        #expect(label.tool == "Get run failure report")
        #expect(label.title == "CircleCI · Get run failure report")
    }

    @Test func connectorServerWithUnderscoresBecomesWords() throws {
        let label = try #require(MCPToolLabel(toolName: "mcp__claude_ai_Google_Drive__search_files"))
        #expect(label.server == "Google Drive")
    }

    @Test func plainServerIsCapitalized() throws {
        let label = try #require(MCPToolLabel(toolName: "mcp__plume__start_session"))
        #expect(label.title == "Plume · Start session")
    }

    @Test func dashedServerBecomesWords() throws {
        let label = try #require(MCPToolLabel(toolName: "mcp__plume-linear__save_issue"))
        #expect(label.server == "Plume Linear")
    }

    @Test func dashedToolBecomesWords() throws {
        let label = try #require(MCPToolLabel(toolName: "mcp__claude_ai_Notion__notion-search"))
        #expect(label.tool == "Notion search")
    }

    @Test func nonMCPAndMalformedNamesAreRejected() {
        #expect(MCPToolLabel(toolName: "Bash") == nil)
        #expect(MCPToolLabel(toolName: "mcp__plume") == nil)
        #expect(MCPToolLabel(toolName: "mcp____tool") == nil)
        #expect(MCPToolLabel(toolName: "mcp__plume__") == nil)
    }
}
