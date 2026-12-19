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

    @Test func dottedServerNameKeepsItsPunctuation() throws {
        let label = try #require(MCPToolLabel(toolName: "mcp__claude_ai_Raindrop_io__search_help_docs", serverName: "claude.ai Raindrop.io"))
        #expect(label.server == "Raindrop.io")
        #expect(label.tool == "Search help docs")
    }

    @Test func realServerNameDropsConnectorPrefix() throws {
        let label = try #require(MCPToolLabel(toolName: "mcp__claude_ai_CircleCI__list_runs", serverName: "claude.ai CircleCI"))
        #expect(label.title == "CircleCI · List runs")
    }

    @Test func doubleUnderscoreInServerNameDoesNotSplitTheTool() throws {
        let label = try #require(MCPToolLabel(toolName: "mcp__my__server__do_thing", serverName: "my__server"))
        #expect(label.server == "my__server")
        #expect(label.tool == "Do thing")
    }

    @Test func plainServerNameKeepsItsCasing() throws {
        let label = try #require(MCPToolLabel(toolName: "mcp__plume-linear__list_teams", serverName: "plume-linear"))
        #expect(label.title == "plume-linear · List teams")
    }

    @Test func absentServerNameFallsBackToTheParse() throws {
        let label = try #require(MCPToolLabel(toolName: "mcp__claude_ai_Linear__list_teams", serverName: nil))
        #expect(label.title == "Linear · List teams")
    }

    @Test func connectorNameCollapsesUnderscoreRuns() throws {
        let label = try #require(MCPToolLabel(toolName: "mcp__claude_ai_Foo_beta__some__tool", serverName: "claude.ai Foo (beta)"))
        #expect(label.title == "Foo (beta) · Some tool")
    }

    @Test func mismatchedServerNameTakesTheLastSegment() throws {
        let label = try #require(MCPToolLabel(toolName: "mcp__a__b__tool_x", serverName: "other"))
        #expect(label.tool == "Tool x")
    }
}
