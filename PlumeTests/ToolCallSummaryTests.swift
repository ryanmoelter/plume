import Testing
@testable import Plume

/// The collapsed one-liner: which detail each tool contributes, which face it
/// asks for, and where a long one is cut.
struct ToolCallSummaryTests {
    @Test func bashUsesTheFirstLineOfTheCommand() {
        let summary = ToolCallSummary(name: "Bash", input: ["command": .string("git status")])
        #expect(summary.detail == "git status")
        #expect(summary.detailStyle == .code)
        #expect(summary.plainText == "git status")
    }

    @Test func bashTakesOnlyTheFirstLineOfAMultilineCommand() {
        let summary = ToolCallSummary(name: "Bash", input: ["command": .string("git status\ngit diff")])
        #expect(summary.detail == "git status")
    }

    @Test func theRowsDetailKeepsALongCommandWholeUpToTheCap() {
        let longCommand = String(repeating: "x", count: 300)
        let summary = ToolCallSummary(name: "Bash", input: ["command": .string(longCommand)])
        #expect(summary.name == "Bash")
        #expect(summary.detail == longCommand)
    }

    @Test func thePathologicalCommandIsCappedForLayout() {
        let command = String(repeating: "x", count: 10_000)
        let summary = ToolCallSummary(name: "Bash", input: ["command": .string(command)])
        #expect(summary.detail?.count == ToolCallSummary.maxFullDetailLength)
    }

    @Test func plainTextCutsTheDetailAtSixtyCharacters() {
        let summary = ToolCallSummary(name: "Bash", input: ["command": .string(String(repeating: "x", count: 100))])
        #expect(summary.shortDetail?.count == 60)
        #expect(summary.plainText == "\(String(repeating: "x", count: 60))…")
    }

    @Test func aDetailAtTheLimitIsKeptWhole() {
        let command = String(repeating: "x", count: 60)
        let summary = ToolCallSummary(name: "Bash", input: ["command": .string(command)])
        #expect(summary.shortDetail == command)
    }

    @Test func plainTextMarksOnlyACutDescription() {
        let short = ToolCallSummary(name: "Bash", input: ["command": .string("ls")])
        let long = ToolCallSummary(
            name: "Bash", input: ["command": .string(String(repeating: "x", count: 100))]
        )
        #expect(!short.plainText.hasSuffix("…"))
        #expect(long.plainText.hasSuffix("…"))
    }

    @Test func readUsesTheFileBasename() {
        let summary = ToolCallSummary(
            name: "Read", input: ["file_path": .string("/Users/me/Plume/CLAUDE.md")]
        )
        #expect(summary.detail == "CLAUDE.md")
        #expect(summary.detailStyle == .code)
    }

    @Test func writeUsesTheFileBasename() {
        let summary = ToolCallSummary(
            name: "Write", input: ["file_path": .string("/tmp/out.swift")]
        )
        #expect(summary.detail == "out.swift")
    }

    @Test func editUsesTheFileBasename() {
        let summary = ToolCallSummary(
            name: "Edit", input: ["file_path": .string("/tmp/out.swift")]
        )
        #expect(summary.detail == "out.swift")
    }

    @Test func grepUsesThePattern() {
        let summary = ToolCallSummary(name: "Grep", input: ["pattern": .string("TODO")])
        #expect(summary.detail == "TODO")
        #expect(summary.detailStyle == .code)
    }

    @Test func globUsesThePattern() {
        let summary = ToolCallSummary(name: "Glob", input: ["pattern": .string("**/*.swift")])
        #expect(summary.detail == "**/*.swift")
        #expect(summary.detailStyle == .code)
    }

    @Test func agentCombinesSubagentTypeAndDescriptionAsProse() {
        let summary = ToolCallSummary(
            name: "Agent",
            input: ["subagent_type": .string("Explore"), "description": .string("find the parser")]
        )
        #expect(summary.detail == "Explore: find the parser")
        #expect(summary.detailStyle == .prose)
    }

    @Test func skillUsesTheSkillName() {
        let summary = ToolCallSummary(name: "Skill", input: ["skill": .string("debug")])
        #expect(summary.detail == "debug")
        #expect(summary.detailStyle == .code)
    }

    @Test func webFetchUsesTheURLHost() {
        let summary = ToolCallSummary(
            name: "WebFetch", input: ["url": .string("https://docs.swift.org/reference")]
        )
        #expect(summary.detail == "docs.swift.org")
        #expect(summary.detailStyle == .code)
    }

    @Test func unknownToolsFallBackToTheBareName() {
        let summary = ToolCallSummary(name: "SomeFutureTool", input: [:])
        #expect(summary.detail == nil)
        #expect(summary.plainText == "SomeFutureTool")
    }

    @Test func missingExpectedInputFallsBackToTheBareName() {
        let summary = ToolCallSummary(name: "Bash", input: [:])
        #expect(summary.detail == nil)
        #expect(summary.plainText == "Bash")
    }

    @Test func anArtifactPublishShowsItsTitleAsProse() {
        let summary = ToolCallSummary(name: "Artifact", input: ["file_path": .string("/tmp/notes.html"), "title": .string("Release notes")])
        #expect(summary.detail == "Release notes")
        #expect(summary.detailStyle == .prose)
    }

    @Test func anUntitledArtifactPublishShowsNoFileName() {
        let summary = ToolCallSummary(name: "Artifact", input: ["file_path": .string("/tmp/notes.html")])
        #expect(summary.detail == nil)
    }

    @Test func anyOtherArtifactActionShowsTheAction() {
        let summary = ToolCallSummary(name: "Artifact", input: ["action": .string("list")])
        #expect(summary.detail == "list")
    }
}

struct ToolCallInputRenderingTests {
    @Test func bashRendersTheFullMultilineCommandAsShellCode() {
        let command = "git status\ngit diff --stat"
        let rendering = ToolCallInputRendering.render(
            name: "Bash",
            input: ["command": .string(command)],
            prettyJSON: "{\"command\":\"git status\\ngit diff --stat\"}"
        )
        #expect(rendering == .code(language: "sh", text: command))
    }

    /// The escaped `\n` of the JSON form never reaches the block.
    @Test func aHeredocKeepsItsRealNewlines() {
        let command = "python3 - <<'PY'\nprint(\"hi\")\nPY"
        let rendering = ToolCallInputRendering.render(
            name: "Bash",
            input: ["command": .string(command)],
            prettyJSON: "{}"
        )
        guard case .code(_, let text) = rendering else {
            Issue.record("expected shell code")
            return
        }
        #expect(text.split(separator: "\n").count == 3)
        #expect(!text.contains("\\n"))
    }

    @Test func nonBashToolsRenderAsJSON() {
        let json = "{\"file_path\":\"/tmp/out.swift\"}"
        let rendering = ToolCallInputRendering.render(
            name: "Read",
            input: ["file_path": .string("/tmp/out.swift")],
            prettyJSON: json
        )
        #expect(rendering == .json(json))
    }

    @Test func bashWithNoCommandKeyDegradesToJSON() {
        let json = "{}"
        let rendering = ToolCallInputRendering.render(name: "Bash", input: [:], prettyJSON: json)
        #expect(rendering == .json(json))
    }

    @Test func bashAndMonitorReadTheirDescription() {
        let bash = ToolCallSummary(
            name: "Bash", input: ["command": .string("swift test"), "description": .string("Run the unit tests")]
        )
        #expect(bash.description == "Run the unit tests")
        #expect(bash.detail == "swift test")
        let monitor = ToolCallSummary(
            name: "Monitor", input: ["command": .string("tail -f log"), "description": .string("Watch the log")]
        )
        #expect(monitor.description == "Watch the log")
    }

    @Test func sendMessageReadsItsSummary() {
        let summary = ToolCallSummary(
            name: "SendMessage", input: ["to": .string("a"), "summary": .string("Asked for a status")]
        )
        #expect(summary.description == "Asked for a status")
    }

    @Test func aToolWithNoPatternHasNoDescription() {
        #expect(ToolCallSummary(name: "SomeFutureTool", input: ["description": .string("find it")]).description == nil)
    }

    @Test func aBlankOrMissingDescriptionFallsBackToTheCommand() {
        for input: [String: JSONValue] in [
            ["command": .string("ls")],
            ["command": .string("ls"), "description": .string("  \n ")],
            ["command": .string("ls"), "description": .string("")]
        ] {
            #expect(ToolCallSummary(name: "Bash", input: input).description == "ls")
        }
    }

    @Test func aDescriptionIsTrimmedToItsFirstLineAndCapped() {
        let multiline = ToolCallSummary(
            name: "Bash", input: ["command": .string("ls"), "description": .string("\n Run it \nthen more")]
        )
        #expect(multiline.description == "Run it")
        let long = ToolCallSummary(
            name: "Bash",
            input: ["command": .string("ls"), "description": .string(String(repeating: "x", count: 900))]
        )
        #expect(long.description?.count == ToolCallSummary.maxFullDetailLength)
    }

    @Test func plainTextPrefersTheDescription() {
        let summary = ToolCallSummary(
            name: "Bash", input: ["command": .string("swift test"), "description": .string("Run the unit tests")]
        )
        #expect(summary.plainText == "Run the unit tests")
        let long = ToolCallSummary(
            name: "Bash",
            input: ["command": .string("ls"), "description": .string(String(repeating: "x", count: 100))]
        )
        #expect(long.plainText == "\(String(repeating: "x", count: 60))…")
    }

    @Test func aDescriptionAloneNeverRepeatsTheToolName() {
        let summary = ToolCallSummary(name: "Read", input: ["file_path": .string("/r/b.swift")])
        #expect(summary.description == "Read b.swift")
        #expect(summary.plainText == "Read b.swift")
    }

    @Test func plainTextWithoutADescriptionReadsTheCommand() {
        let summary = ToolCallSummary(name: "Bash", input: ["command": .string("swift test")])
        #expect(summary.plainText == "swift test")
        #expect(summary.shortDetail == "swift test")
    }
}

/// The row's two lines for every tool: the description and the specifics.
@MainActor
struct ToolCallDescriptionTests {
    private func lines(_ name: String, _ input: [String: JSONValue]) -> (String?, String?) {
        let summary = ToolCallSummary(name: name, input: input)
        return (summary.description, summary.specifics)
    }

    @Test func bashUsesTheModelsDescriptionOverTheCommand() {
        let (description, specifics) = lines("Bash", ["command": .string("swift test\nls"), "description": .string("Run the tests")])
        #expect(description == "Run the tests")
        #expect(specifics == "swift test")
    }

    @Test func bashWithoutADescriptionLeadsWithTheCommand() {
        let (description, specifics) = lines("Bash", ["command": .string("git status\ngit diff")])
        #expect(description == "git status")
        #expect(specifics == nil)
    }

    @Test func monitorMirrorsBash() {
        let (description, specifics) = lines("Monitor", ["command": .string("tail -f log"), "description": .string("Watch the log")])
        #expect(description == "Watch the log")
        #expect(specifics == "tail -f log")
    }

    @Test func agentUsesItsDescriptionAndModelOrType() {
        #expect(lines("Agent", ["description": .string("Find the parser"), "model": .string("sonnet")]) == ("Find the parser", "Sonnet subagent"))
        #expect(lines("Agent", ["description": .string("Find the parser"), "subagent_type": .string("Explore")]) == ("Find the parser", "Explore"))
    }

    @Test func readNamesTheFileAndLinesOnlyWhenGiven() {
        let path = JSONValue.string("/opt/proj/Tests/TurnRecoveryTests.swift")
        #expect(lines("Read", ["file_path": path]) == ("Read TurnRecoveryTests.swift", "/opt/proj/Tests"))
        #expect(lines("Read", ["file_path": path, "offset": .number(432), "limit": .number(20)]).0
            == "Read TurnRecoveryTests.swift, lines 432–451")
        #expect(lines("Read", ["file_path": path, "offset": .number(10)]).0 == "Read TurnRecoveryTests.swift, from line 10")
        #expect(lines("Read", ["file_path": path, "limit": .number(5)]).0 == "Read TurnRecoveryTests.swift, lines 1–5")
    }

    @Test func aDeepParentFolderKeepsItsLastTwoComponents() {
        #expect(lines("Read", ["file_path": .string("/a/b/c/d/e/f.txt")]).1 == "…/d/e")
    }

    @Test func editCarriesItsLineCounts() {
        let input: [String: JSONValue] = [
            "file_path": .string("/opt/docs/plan.md"),
            "old_string": .string("one\ntwo"),
            "new_string": .string("one\nTWO\nthree\nfour"),
        ]
        #expect(lines("Edit", input) == ("Edit plan.md (+3 −1)", "/opt/docs"))
    }

    @Test func editWithoutAnInputDiffHasNoCounts() {
        #expect(lines("Edit", ["file_path": .string("/opt/docs/plan.md")]).0 == "Edit plan.md")
    }

    @Test func writeNeverClaimsToCreate() {
        #expect(lines("Write", ["file_path": .string("/opt/docs/plan.md"), "content": .string("x")]) == ("Write plan.md", "/opt/docs"))
    }

    @Test func grepNamesThePatternScopeAndFacets() {
        let input: [String: JSONValue] = [
            "pattern": .string("turnKey("), "path": .string("Plume/UI/Chat"),
            "glob": .string("*.swift"), "output_mode": .string("files_with_matches"),
        ]
        #expect(lines("Grep", input) == ("Search for `turnKey(` in Plume/UI/Chat", "glob *.swift · files with matches"))
        #expect(lines("Grep", ["pattern": .string("TODO")]) == ("Search for `TODO`", nil))
    }

    @Test func globNamesThePatternAndPath() {
        #expect(lines("Glob", ["pattern": .string("**/ChatTurn*.swift"), "path": .string("Plume")])
            == ("Find files matching `**/ChatTurn*.swift`", "Plume"))
    }

    @Test func webFetchNamesTheHostAndKeepsTheURL() {
        #expect(lines("WebFetch", ["url": .string("https://developer.apple.com/documentation/swiftui")])
            == ("Fetch a page from developer.apple.com", "https://developer.apple.com/documentation/swiftui"))
    }

    @Test func webSearchFlagsExtendedMode() {
        #expect(lines("WebSearch", ["query": .string("swift testing")]) == ("Search the web: swift testing", nil))
        #expect(lines("WebSearch", ["query": .string("swift testing"), "mode": .string("extended")]).1 == "Extended search")
    }

    @Test func sendMessageUsesItsSummaryAndRecipient() {
        #expect(lines("SendMessage", ["to": .string("parent"), "summary": .string("Reported back")]) == ("Reported back", "To parent"))
        #expect(lines("SendMessage", ["to": .string("parent")]).0 == "Message parent")
    }

    @Test func skillNamesTheSkillAndShowsArgs() {
        #expect(lines("Skill", ["skill": .string("implement"), "args": .string("PLUME-1")]) == ("Run the implement skill", "PLUME-1"))
    }

    @Test func theRemainingToolsGetAShortAction() {
        #expect(lines("TodoWrite", [:]).0 == "Update the todo list")
        #expect(lines("AskUserQuestion", [:]).0 == "Ask you a question")
        #expect(lines("AskUserQuestion", ["questions": .array([.null, .null])]).0 == "Ask you 2 questions")
        #expect(lines("ExitPlanMode", [:]).0 == "Propose a plan")
        #expect(lines("EnterWorktree", ["name": .string("ux-review-plume-626")]).0 == "Enter worktree ux-review-plume-626")
        #expect(lines("ExitWorktree", ["action": .string("keep")]).0 == "Exit the worktree")
        #expect(lines("ToolSearch", ["query": .string("select:Read")]).0 == "Look up tools: select:Read")
        #expect(lines("TaskStop", ["task_id": .string("b12")]) == ("Stop a background task", "b12"))
        #expect(lines("NotebookEdit", ["notebook_path": .string("/opt/n/a.ipynb")]) == ("Edit notebook a.ipynb", "/opt/n"))
        #expect(lines("Workflow", ["name": .string("review")]).0 == "Run the review workflow")
        #expect(lines("Artifact", ["title": .string("Notes")]).0 == "Publish the artifact Notes")
        #expect(lines("LSP", ["operation": .string("goToDefinition"), "filePath": .string("/opt/a/B.swift")]).0
            == "Go to definition in B.swift")
    }

    @Test func mcpToolsReadServerToolAndTheIdentifyingArgument() {
        let linear = lines("mcp__plume-linear__save_issue", ["title": .string("Show a working turn's thoughts"), "team": .string("Plume"), "estimate": .number(3)])
        #expect(linear.0 == "Linear · save issue: Show a working turn's thoughts")
        #expect(linear.1 == "estimate: 3 · team: Plume")
        #expect(lines("mcp__plume__send_message", ["to": .string("x")]).0 == "Plume · send message")
    }

    @Test func anyMcpServerGetsAReadableName() {
        #expect(lines("mcp__claude_ai_Notion__notion-fetch", ["id": .string("abc")]).0 == "Notion · fetch: abc")
        #expect(lines("mcp__my-server__list_things", [:]) == ("My server · list things", nil))
    }

    @Test func anMcpToolNamedAfterItsServerLosesThePrefixOnce() {
        #expect(lines("mcp__linear__linear_linear_sync", [:]).0 == "Linear · linear sync")
    }

    @Test func unknownToolsKeepTheirName() {
        let summary = ToolCallSummary(name: "SomeFutureTool", input: ["x": .string("y")])
        #expect(summary.description == nil)
        #expect(summary.specifics == nil)
    }

    @Test func aLongArgumentIsCutWithAMarker() {
        let description = lines("mcp__s__t", ["title": .string(String(repeating: "x", count: 200))]).0
        #expect(description == "S · t: \(String(repeating: "x", count: 80))…")
    }

    @Test func codexFileChangesCountTheirLines() {
        let one = ToolCallDescriber.fileChange(paths: ["/opt/a/b.swift"], counts: (2, 1))
        #expect(one?.description == "Edit b.swift (+2 −1)")
        #expect(one?.specifics == "/opt/a")
        let many = ToolCallDescriber.fileChange(paths: ["/x/a.swift", "/y/b.swift"], counts: (3, 0))
        #expect(many?.description == "Edit 2 files (+3 −0)")
        #expect(many?.specifics == "a.swift, b.swift")
    }

    @Test func aCodexFileChangeWithoutCountsNamesOnlyTheFile() {
        #expect(ToolCallDescriber.fileChange(paths: ["/opt/a/b.swift"], counts: nil)?.description == "Edit b.swift")
    }

    @Test func aTruncatedEditShowsNoCounts() {
        let input: [String: JSONValue] = [
            "file_path": .string("/opt/docs/plan.md"),
            "old_string": .string(""),
            "new_string": .string((0..<500).map(String.init).joined(separator: "\n")),
        ]
        #expect(lines("Edit", input).0 == "Edit plan.md")
    }

    @Test func aReplaceAllEditShowsNoCounts() {
        let input: [String: JSONValue] = [
            "file_path": .string("/opt/docs/plan.md"),
            "old_string": .string("a"), "new_string": .string("b"), "replace_all": .bool(true),
        ]
        #expect(lines("Edit", input).0 == "Edit plan.md")
    }

    @Test func aHugeIntegerArgumentDoesNotTrap() {
        let description = lines("mcp__s__t", ["title": .string("x"), "count": .number(1e20)]).1
        #expect(description == "count: 1e+20")
    }

    @Test func linesPassedToTheSummaryAreCapped() {
        let long = String(repeating: "x", count: 900)
        let summary = ToolCallSummary(
            name: "Bash", lines: ToolCallLines(description: long, specifics: long, specificsStyle: .code)
        )
        #expect(summary.description?.count == ToolCallSummary.maxFullDetailLength)
        #expect(summary.specifics?.count == ToolCallSummary.maxFullDetailLength)
    }

    @Test func onlyTheModelsOwnDescriptionIsMarkedModelWritten() {
        let described = ToolCallSummary(name: "Bash", input: ["command": .string("ls"), "description": .string("List")])
        let bare = ToolCallSummary(name: "Bash", input: ["command": .string("ls")])
        let read = ToolCallSummary(name: "Read", input: ["file_path": .string("/a/b.swift")])
        #expect(described.descriptionIsModelWritten)
        #expect(!bare.descriptionIsModelWritten)
        #expect(bare.descriptionStyle == .code)
        #expect(!read.descriptionIsModelWritten)
    }

    @Test func theLiveLabelReadsTheDescriptionForAnyTool() {
        let summary = ToolCallSummary(name: "Read", input: ["file_path": .string("/opt/t/TurnRecoveryTests.swift")])
        let call = ToolCall(id: "r", name: "Read", summary: summary, input: .json("{}"))
        #expect(ChatTurnCollapse.activity(of: call) == .describedTool(name: "Read", description: "Read TurnRecoveryTests.swift"))
    }
}
