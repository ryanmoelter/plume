import Foundation
import Testing
@testable import Plume

struct AntigravityTranscriptParserTests {
    @Test func parsesFullTranscriptWithSystemWrapperThinkingToolsUsageAndFinalReply() throws {
        let jsonl = #"""
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-19T09:29:24Z","content":"The following is a <SYSTEM_MESSAGE> not actually sent by the user.\n\n<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-19T09:29:24Z sender=parent priority=MESSAGE_PRIORITY_HIGH content=Inspect git status and read README.md.\n</SYSTEM_MESSAGE>"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:29:25Z","model":"gemini-helium-medium","input_tokens":7898,"cache_read_tokens":1200,"output_tokens":837,"thinking":"First check the repo status.","tool_calls":[{"name":"run_command","args":{"CommandLine":"\"git status\"","toolSummary":"\"Check git status\""}},{"name":"read_file","args":{"Path":"\"/repo/README.md\"","StartLine":10,"EndLine":25}}]}
        {"step_index":2,"source":"MODEL","type":"GENERIC","status":"DONE","exit_code":0,"created_at":"2026-12-19T09:29:26Z","content":"On branch main"}
        {"step_index":3,"source":"MODEL","type":"GENERIC","status":"DONE","exit_code":0,"created_at":"2026-12-19T09:29:27Z","content":"# Plume"}
        {"step_index":4,"source":"USER_EXPLICIT","type":"USER_INPUT","status":"DONE","created_at":"2026-12-19T09:29:30Z","content":"Thanks, summarize it."}
        {"step_index":5,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:29:32Z","model":"gemini-helium-medium","input_tokens":3942,"cache_read_tokens":63688,"output_tokens":53,"content":"Repository is clean."}
        """#

        let parsed = AntigravityTranscriptParser.parse(jsonl: jsonl)

        #expect(parsed.derivedStatus == .done)
        #expect(parsed.model == "gemini-helium-medium")
        #expect(parsed.transcript.model == "gemini-helium-medium")
        #expect(parsed.transcript.latestUsage?.inputTokens == 3942)
        #expect(parsed.transcript.latestUsage?.cacheReadInputTokens == 63688)
        #expect(parsed.transcript.latestUsage?.outputTokens == 53)
        #expect(parsed.transcript.messages.count == 4)

        // Step 0: stripped SYSTEM_MESSAGE shown as user message
        let promptMessage = parsed.transcript.messages[0]
        #expect(promptMessage.role == .user)
        #expect(promptMessage.blocks == [.markdown("Inspect git status and read README.md.")])

        // Step 1: thinking + mapped tool calls paired sequentially with GENERIC results
        let plannerMessage = parsed.transcript.messages[1]
        #expect(plannerMessage.role == .assistant)
        #expect(plannerMessage.blocks.count == 3)
        #expect(plannerMessage.blocks[0] == .thinking("First check the repo status."))

        guard case .toolCall(let bashCall) = plannerMessage.blocks[1] else {
            Issue.record("Expected first tool call to be Bash")
            return
        }
        #expect(bashCall.name == "Bash")
        #expect(bashCall.summary.description == "Check git status")
        #expect(bashCall.summary.specifics == "git status")
        #expect(bashCall.result == "On branch main")
        #expect(bashCall.didFail == false)
        if case .code(let language, let command) = bashCall.input {
            #expect(language == "sh")
            #expect(command == "git status")
        } else {
            Issue.record("Expected Bash tool call input to render as shell code")
        }

        guard case .toolCall(let readCall) = plannerMessage.blocks[2] else {
            Issue.record("Expected second tool call to be Read")
            return
        }
        #expect(readCall.name == "Read")
        #expect(readCall.summary.description == "Read README.md, lines 10–25")
        #expect(readCall.result == "# Plume")
        #expect(readCall.didFail == false)

        // Step 4: USER_INPUT
        let userInput = parsed.transcript.messages[2]
        #expect(userInput.role == .user)
        #expect(userInput.blocks == [.markdown("Thanks, summarize it.")])

        // Step 5: final reply
        let finalMessage = parsed.transcript.messages[3]
        #expect(finalMessage.role == .assistant)
        #expect(finalMessage.blocks == [.markdown("Repository is clean.")])
        #expect(finalMessage.stopReason == "end_turn")
        #expect(parsed.liveWork.activity == .working)
    }

    @Test func mapsRemainingToolNamesAndFallsBackForUnknownTools() {
        let edit = AntigravityTranscriptParser.normalizeToolCall(
            name: "edit_file",
            args: AntigravityTranscriptParser.unquotedArgs([
                "Path": .string("\"/tmp/a.swift\""),
                "Target": .string("\"old\""),
                "Replacement": .string("\"new\"")
            ])
        )
        #expect(edit.name == "Edit")
        #expect(edit.input["file_path"] == .string("/tmp/a.swift"))
        #expect(edit.input["old_string"] == .string("old"))
        #expect(edit.input["new_string"] == .string("new"))

        let write = AntigravityTranscriptParser.normalizeToolCall(
            name: "write_file",
            args: AntigravityTranscriptParser.unquotedArgs(["Path": .string("\"/tmp/b.swift\""), "Content": .string("\"hi\"")])
        )
        #expect(write.name == "Write")
        #expect(write.input["file_path"] == .string("/tmp/b.swift"))

        let search = AntigravityTranscriptParser.normalizeToolCall(
            name: "search_web",
            args: AntigravityTranscriptParser.unquotedArgs(["query": .string("\"swift testing\"")])
        )
        #expect(search.name == "WebSearch")
        #expect(search.input["query"] == .string("swift testing"))

        let agent = AntigravityTranscriptParser.normalizeToolCall(
            name: "invoke_subagent",
            args: AntigravityTranscriptParser.unquotedArgs([
                "TypeName": .string("\"research\""),
                "Role": .string("\"Parser Reader\""),
                "Prompt": .string("\"Read the parser\"")
            ])
        )
        #expect(agent.name == "Agent")
        #expect(agent.input["subagent_type"] == .string("research"))
        #expect(agent.input["description"] == .string("Parser Reader"))

        let workflow = AntigravityTranscriptParser.normalizeToolCall(
            name: "run_workflow",
            args: AntigravityTranscriptParser.unquotedArgs(["Description": .string("\"Build pipeline\"")])
        )
        #expect(workflow.name == "Workflow")
        #expect(workflow.input["name"] == .string("Build pipeline"))

        let custom = AntigravityTranscriptParser.normalizeToolCall(
            name: "custom_tool",
            args: AntigravityTranscriptParser.unquotedArgs(["foo": .string("\"bar\"")])
        )
        #expect(custom.name == "custom_tool")
        #expect(custom.input["foo"] == .string("bar"))
    }

    @Test func unquotedJSONStringLeavesPlainStringsUntouched() {
        #expect(AntigravityTranscriptParser.unquoteJSONString("\"git status\"") == "git status")
        #expect(AntigravityTranscriptParser.unquoteJSONString("\"echo \\\"hi\\\"\"") == "echo \"hi\"")
        #expect(AntigravityTranscriptParser.unquoteJSONString("git status") == "git status")
        #expect(AntigravityTranscriptParser.unquoteJSONString("\"unterminated") == "\"unterminated")
    }

    @Test func derivesWorkingAndLiveWorkForUnansweredToolCall() {
        let jsonl = #"""
        {"step_index":0,"source":"SYSTEM","type":"SYSTEM_MESSAGE","status":"DONE","created_at":"2026-12-19T09:29:24Z","content":"<SYSTEM_MESSAGE>\n[Message] timestamp=2026-12-19T09:29:24Z sender=p content=Run tests\n</SYSTEM_MESSAGE>"}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:29:25Z","tool_calls":[{"name":"run_command","args":{"CommandLine":"\"swift test\"","toolSummary":"\"Run unit tests\""}}]}
        """#

        let parsed = AntigravityTranscriptParser.parse(jsonl: jsonl)

        #expect(parsed.derivedStatus == .working)
        #expect(parsed.liveWork.activity.toolLabel == "Run unit tests")
        #expect(parsed.liveWork.calls.count == 1)
        #expect(parsed.liveWork.calls[0].isAnswered == false)
    }

    @Test func derivesNotStartedErrorInterruptedAndRunningStatuses() {
        #expect(AntigravityTranscriptParser.parse(jsonl: "").derivedStatus == .notStarted)

        let errorJSONL = #"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"ERROR","created_at":"2026-12-19T09:29:25Z","content":"Boom"}
        """#
        #expect(AntigravityTranscriptParser.parse(jsonl: errorJSONL).derivedStatus == .error)

        let failedGenericJSONL = #"""
        {"step_index":0,"source":"MODEL","type":"GENERIC","status":"FAILED","exit_code":1,"created_at":"2026-12-19T09:29:25Z","content":"exit 1"}
        """#
        #expect(AntigravityTranscriptParser.parse(jsonl: failedGenericJSONL).derivedStatus == .working)

        let midTurnFailedToolJSONL = #"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:29:25Z","tool_calls":[{"name":"run_command","args":{"CommandLine":"a"}},{"name":"run_command","args":{"CommandLine":"b"}}]}
        {"step_index":1,"source":"MODEL","type":"GENERIC","status":"FAILED","exit_code":1,"created_at":"2026-12-19T09:29:26Z","content":"exit 1"}
        """#
        #expect(AntigravityTranscriptParser.parse(jsonl: midTurnFailedToolJSONL).derivedStatus == .working)

        let failedPlannerJSONL = #"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"FAILED","created_at":"2026-12-19T09:29:25Z","content":"Fatal error"}
        """#
        #expect(AntigravityTranscriptParser.parse(jsonl: failedPlannerJSONL).derivedStatus == .error)

        let cancelledJSONL = #"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"CANCELLED","created_at":"2026-12-19T09:29:25Z"}
        """#
        #expect(AntigravityTranscriptParser.parse(jsonl: cancelledJSONL).derivedStatus == .interrupted)

        let runningJSONL = #"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"RUNNING","created_at":"2026-12-19T09:29:25Z","content":"Working..."}
        """#
        #expect(AntigravityTranscriptParser.parse(jsonl: runningJSONL).derivedStatus == .working)

        let trailingToolResultJSONL = #"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:29:25Z","tool_calls":[{"name":"run_command","args":{"CommandLine":"ls"}}]}
        {"step_index":1,"source":"MODEL","type":"GENERIC","status":"DONE","exit_code":0,"created_at":"2026-12-19T09:29:26Z","content":"file.txt"}
        """#
        #expect(AntigravityTranscriptParser.parse(jsonl: trailingToolResultJSONL).derivedStatus == .working)
    }

    @Test func marksNonZeroExitCodeToolResultAsFailed() {
        let jsonl = #"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","tool_calls":[{"name":"run_command","args":{"CommandLine":"false"}}]}
        {"step_index":1,"source":"MODEL","type":"GENERIC","status":"DONE","exit_code":2,"content":"command failed"}
        """#

        let parsed = AntigravityTranscriptParser.parse(jsonl: jsonl)
        guard case .toolCall(let call)? = parsed.transcript.messages.first?.blocks.first else {
            Issue.record("Expected tool call block")
            return
        }
        #expect(call.didFail == true)
        #expect(call.result == "command failed")
    }

    @Test func extractsNestedInvokeSubagentSpawnsAndFileURIs() throws {
        let jsonl = #"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:29:25Z","tool_calls":[{"id":"call-nested-1","name":"invoke_subagent","args":{"Role":"\"Leaf Checker\"","TypeName":"\"research\"","Prompt":"\"Check leaf files\"","Model":"\"flash\""}}]}
        {"step_index":1,"source":"MODEL","type":"GENERIC","status":"DONE","exit_code":0,"created_at":"2026-12-19T09:29:26Z","content":"Created the following subagent:\n{\n  \"conversationId\": \"child-conv-42\",\n  \"logAbsoluteUri\": \"file:///tmp/antigravity/child-conv-42/.system_generated/logs/transcript.jsonl\"\n}"}
        """#

        let parsed = AntigravityTranscriptParser.parse(jsonl: jsonl)
        #expect(parsed.nestedSpawns.count == 1)
        let spawn = try #require(parsed.nestedSpawns.first)
        #expect(spawn.toolUseID == "call-nested-1")
        #expect(spawn.conversationID == "child-conv-42")
        #expect(spawn.logPath == "/tmp/antigravity/child-conv-42/.system_generated/logs/transcript.jsonl")
        #expect(spawn.role == "Leaf Checker")
        #expect(spawn.typeName == "research")
        #expect(spawn.prompt == "Check leaf files")
        #expect(spawn.model == "flash")
    }

    @Test func parseSubagentLaunchResultAcceptsPlainPathsAndPercentEncodedFileURIs() {
        let plain = AntigravityTranscriptParser.parseSubagentLaunchResult(
            #"{"conversationId":"abc","logAbsoluteUri":"/tmp/my dir/transcript.jsonl"}"#
        )
        #expect(plain?.conversationID == "abc")
        #expect(plain?.logPath == "/tmp/my dir/transcript.jsonl")

        let encoded = AntigravityTranscriptParser.parseSubagentLaunchResult(
            #"Launched: {"conversationId":"xyz","logAbsoluteUri":"file:///tmp/my%20dir/transcript.jsonl"}"#
        )
        #expect(encoded?.conversationID == "xyz")
        #expect(encoded?.logPath == "/tmp/my dir/transcript.jsonl")
    }

    @Test func earlierRunningLineFollowedByFinalPlannerDoneDerivesDone() {
        let jsonl = #"""
        {"step_index":0,"source":"MODEL","type":"PLANNER_RESPONSE","status":"RUNNING","created_at":"2026-12-19T09:29:25Z","content":"Working..."}
        {"step_index":1,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-12-19T09:29:28Z","content":"All done."}
        """#

        #expect(AntigravityTranscriptParser.parse(jsonl: jsonl).derivedStatus == .done)
    }

    @Test func truncatedTrailingJSONLLineDerivesWorking() {
        let afterDone = "{\"step_index\":0,\"source\":\"MODEL\",\"type\":\"PLANNER_RESPONSE\",\"status\":\"DONE\",\"content\":\"Done.\"}\n{\"step_index\":1,\"type\":\"PLANNER_RES"
        #expect(AntigravityTranscriptParser.parse(jsonl: afterDone).derivedStatus == .working)

        let onlyTruncated = "{\"step_index\":0,\"type\":\"SYSTEM_"
        #expect(AntigravityTranscriptParser.parse(jsonl: onlyTruncated).derivedStatus == .working)
    }

    @Test func stripSystemMessageWrapperScansForwardAndPreservesEmbeddedTags() {
        let wrapped = """
        The following is a <SYSTEM_MESSAGE> not actually sent by the user.

        <SYSTEM_MESSAGE>
        [Message] timestamp=2026-12-19T09:29:24Z sender=parent content=Fix how <SYSTEM_MESSAGE> is stripped.
        </SYSTEM_MESSAGE>
        """
        #expect(AntigravityTranscriptParser.stripSystemMessageWrapper(wrapped) == "Fix how <SYSTEM_MESSAGE> is stripped.")
    }
}
