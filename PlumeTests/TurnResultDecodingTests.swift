import Foundation
import Testing
@testable import Plume

/// `result` carries why the turn ended and every call the CLI refused without
/// asking. The lines are shaped like CLI 2.1.340's.
@MainActor
struct TurnResultDecodingTests {
    private func decode(_ line: String) throws -> TurnResult {
        guard case .result(let result) = try #require(StreamJSONDecoder.decode(line: line)) else {
            throw DecodingFailure()
        }
        return result
    }

    private struct DecodingFailure: Error {}

    @Test func aCompletedTurnDecodesItsReasons() throws {
        let result = try decode(#"""
        {"type":"result","subtype":"success","is_error":false,"result":"Done.","stop_reason":"end_turn","terminal_reason":"completed","permission_denials":[],"api_error_status":null,"num_turns":2,"total_cost_usd":0.01,"usage":{"input_tokens":3,"output_tokens":40}}
        """#)
        #expect(result.stopReason == "end_turn")
        #expect(result.terminalReason == "completed")
        #expect(result.apiErrorStatus == nil)
        #expect(result.permissionDenials.isEmpty)
    }

    @Test func aRateLimitedTurnDecodesItsStatus() throws {
        let result = try decode(#"""
        {"type":"result","subtype":"error_during_execution","is_error":true,"result":"API Error: 429","terminal_reason":"blocking_limit","api_error_status":429,"permission_denials":[]}
        """#)
        #expect(result.isError)
        #expect(result.terminalReason == "blocking_limit")
        #expect(result.apiErrorStatus == 429)
    }

    /// Lines from CLI 2.1.353 answered 429, trimmed of usage and stats: once
    /// with the account's rejected 5-hour headers, once with none.
    @Test func aRealLimitAndARealThrottleAreToldApart() throws {
        let store = QuotaStore()
        func record(_ line: String) throws {
            guard case .rateLimit(let info) = try #require(StreamJSONDecoder.decode(line: line)) else { throw DecodingFailure() }
            store.record(info, at: Date(timeIntervalSince1970: 1_797_812_619))
        }
        try record(#"""
        {"type":"rate_limit_event","rate_limit_info":{"status":"rejected","isUsingOverage":false}}
        """#)
        let throttled = try decode(#"""
        {"type":"result","subtype":"success","is_error":true,"stop_reason":"stop_sequence","terminal_reason":"api_error","api_error_status":429,"api_error_type":"rate_limit_error","permission_denials":[],"result":"API Error: Server is temporarily limiting requests (not your usage limit) · This request would exceed your account's rate limit. Please try again later."}
        """#)
        #expect(store.rejectedLimit == nil)
        #expect(TurnRecoveryReason.classify(throttled, wasInterrupted: false, rejectedLimit: store.rejectedLimit) == .stoppedEarly(.apiError(status: 429)))

        try record(#"""
        {"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1797817564,"rateLimitType":"five_hour","overageStatus":"rejected","overageDisabledReason":"out_of_credits","isUsingOverage":false,"unifiedWindows":{"five_hour":{"utilization":1,"resetsAt":1797817564,"status":"rejected"},"seven_day":{"utilization":0.4,"resetsAt":1798017564,"status":"allowed"}}}}
        """#)
        let limited = try decode(#"""
        {"type":"result","subtype":"success","is_error":true,"stop_reason":"stop_sequence","terminal_reason":"api_error","api_error_status":429,"api_error_type":"rate_limit_error","api_error":"usage_limit_reached","permission_denials":[],"result":"You've hit your 5-hour limit · resets 5:46pm (America/Los_Angeles)"}
        """#)
        #expect(limited.apiError == "usage_limit_reached")
        #expect(
            TurnRecoveryReason.classify(limited, wasInterrupted: false, rejectedLimit: store.rejectedLimit)
                == .usageLimit(rateLimitType: "five_hour", resetsAt: Date(timeIntervalSince1970: 1_797_817_564))
        )
    }

    @Test func eachDenialKeepsItsToolCallAndInput() throws {
        let result = try decode(#"""
        {"type":"result","subtype":"success","is_error":false,"result":"Blocked.","terminal_reason":"completed","permission_denials":[{"tool_name":"Bash","tool_use_id":"toolu_01","tool_input":{"command":"git push --force","description":"Force-push"}},{"tool_name":"Write","tool_use_id":"toolu_02","tool_input":{"file_path":"/etc/hosts"}}]}
        """#)
        #expect(result.permissionDenials == [
            PermissionDenial(
                toolName: "Bash", toolUseID: "toolu_01",
                input: ["command": .string("git push --force"), "description": .string("Force-push")]
            ),
            PermissionDenial(toolName: "Write", toolUseID: "toolu_02", input: ["file_path": .string("/etc/hosts")]),
        ])
    }

    @Test func injectTurnEndDecodesItsParams() throws {
        let request = try JSONDecoder().decode(
            ControlServerRequest.self,
            from: Data(#"""
            {"id":"1","command":"injectTurnEnd","label":"Chat","terminalReason":"blocking_limit","isError":true,"text":"limit","apiErrorStatus":429,"denials":[{"toolName":"Bash","toolUseID":"toolu_1","input":{"command":"ls"}}]}
            """#.utf8)
        )
        guard case .injectTurnEnd(let params) = request.command else {
            Issue.record("expected injectTurnEnd, got \(request.command)")
            return
        }
        #expect(params.label == "Chat")
        let result = params.turnResult
        #expect(result.isError)
        #expect(result.subtype == "error_during_execution")
        #expect(result.terminalReason == "blocking_limit")
        #expect(result.apiErrorStatus == 429)
        #expect(result.permissionDenials == [PermissionDenial(toolName: "Bash", toolUseID: "toolu_1", input: ["command": .string("ls")])])
    }

    @Test func injectTurnEndCarriesAStopReasonAndAnExit() throws {
        let request = try JSONDecoder().decode(
            ControlServerRequest.self,
            from: Data(#"{"id":"1","command":"injectTurnEnd","stopReason":"max_tokens","exitedMidTurn":true}"#.utf8)
        )
        guard case .injectTurnEnd(let params) = request.command else {
            Issue.record("expected injectTurnEnd, got \(request.command)")
            return
        }
        #expect(params.turnResult.stopReason == "max_tokens")
        #expect(params.exitedMidTurn == true)
    }

    @Test func markTurnCutOffDecodesItsParams() throws {
        let request = try JSONDecoder().decode(
            ControlServerRequest.self,
            from: Data(#"{"id":"1","command":"markTurnCutOff","label":"Chat","ageMinutes":45}"#.utf8)
        )
        guard case .markTurnCutOff(let params) = request.command else {
            Issue.record("expected markTurnCutOff, got \(request.command)")
            return
        }
        #expect(params == MarkTurnCutOffParams(label: "Chat", ageMinutes: 45))
    }

    @Test func injectTurnEndDefaultsToASuccessfulTurnOnTheSelectedTab() throws {
        let request = try JSONDecoder().decode(
            ControlServerRequest.self,
            from: Data(#"{"id":"1","command":"injectTurnEnd","terminalReason":"blocking_limit"}"#.utf8)
        )
        guard case .injectTurnEnd(let params) = request.command else {
            Issue.record("expected injectTurnEnd, got \(request.command)")
            return
        }
        #expect(params.tabID == nil && params.label == nil)
        #expect(params.turnResult.isError == false)
    }
}
