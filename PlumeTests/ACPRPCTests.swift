import Foundation
import Testing

@testable import Plume

@MainActor
struct ACPRPCTests {
    @Test func encodesRequestNotificationResponseAndErrorWithJSONRPC20() throws {
        let reqLine = try #require(ACPRPC.encodeRequest(
            id: .number(7),
            method: "session/new",
            params: .object(["cwd": .string("/tmp/work")])
        ))
        let reqJSON = try decodeJSON(reqLine)
        #expect(reqJSON["jsonrpc"] == .string("2.0"))
        #expect(reqJSON["id"] == .number(7))
        #expect(reqJSON["method"] == .string("session/new"))
        #expect(reqJSON["params"]?["cwd"] == .string("/tmp/work"))
        #expect(!reqLine.contains("\\/"))

        let notifLine = try #require(ACPRPC.encodeNotification(
            method: "session/cancel",
            params: ACPRPC.sessionCancelParams(sessionID: "sess_1")
        ))
        let notifJSON = try decodeJSON(notifLine)
        #expect(notifJSON["jsonrpc"] == .string("2.0"))
        #expect(notifJSON["id"] == nil)
        #expect(notifJSON["method"] == .string("session/cancel"))
        #expect(notifJSON["params"]?["sessionId"] == .string("sess_1"))

        let bareNotifLine = try #require(ACPRPC.encodeNotification(method: "ping", params: nil))
        let bareNotifJSON = try decodeJSON(bareNotifLine)
        #expect(bareNotifJSON["jsonrpc"] == .string("2.0"))
        #expect(bareNotifJSON["params"] == nil)

        let respLine = try #require(ACPRPC.encodeResponse(
            id: .string("req_1"),
            result: ACPRPC.permissionSelectedResponse(optionID: "allow_once")
        ))
        let respJSON = try decodeJSON(respLine)
        #expect(respJSON["jsonrpc"] == .string("2.0"))
        #expect(respJSON["id"] == .string("req_1"))
        #expect(respJSON["result"]?["outcome"]?["outcome"] == .string("selected"))
        #expect(respJSON["result"]?["outcome"]?["optionId"] == .string("allow_once"))

        let errLine = try #require(ACPRPC.encodeError(
            id: .number(9),
            code: -32601,
            message: "Method not found",
            data: .object(["detail": .string("unknown")])
        ))
        let errJSON = try decodeJSON(errLine)
        #expect(errJSON["jsonrpc"] == .string("2.0"))
        #expect(errJSON["id"] == .number(9))
        #expect(errJSON["error"]?["code"] == .number(-32601))
        #expect(errJSON["error"]?["message"] == .string("Method not found"))
        #expect(errJSON["error"]?["data"]?["detail"] == .string("unknown"))
    }

    @Test func decodesAllFourIncomingShapesWithIntAndStringIDsAndOptionalJSONRPC() {
        let intResponse = ACPRPC.decode(
            line: #"{"jsonrpc":"2.0","id":1,"result":{"sessionId":"sess_1"}}"#
        )
        #expect(intResponse == .response(id: .number(1), result: .object(["sessionId": .string("sess_1")])))

        let noEnvelopeResponse = ACPRPC.decode(
            line: #"{"id":"str-1","result":{"ok":true}}"#
        )
        #expect(noEnvelopeResponse == .response(id: .string("str-1"), result: .object(["ok": .bool(true)])))

        let failure = ACPRPC.decode(
            line: #"{"jsonrpc":"2.0","id":2,"error":{"code":-32002,"message":"Not initialized","data":{"hint":"init"}}}"#
        )
        #expect(failure == .failure(
            id: .number(2),
            error: ACPRPC.ErrorBody(code: -32002, message: "Not initialized", data: .object(["hint": .string("init")]))
        ))

        let serverReqString = ACPRPC.decode(
            line: #"{"jsonrpc":"2.0","id":"req_42","method":"session/request_permission","params":{"sessionId":"s1"}}"#
        )
        #expect(serverReqString == .serverRequest(
            id: .string("req_42"),
            method: "session/request_permission",
            params: .object(["sessionId": .string("s1")])
        ))

        let serverReqInt = ACPRPC.decode(
            line: #"{"id":42,"method":"session/request_permission","params":{}}"#
        )
        #expect(serverReqInt == .serverRequest(
            id: .number(42),
            method: "session/request_permission",
            params: .object([:])
        ))

        let notification = ACPRPC.decode(
            line: #"{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"plan"}}}"#
        )
        #expect(notification == .notification(
            method: "session/update",
            params: .object([
                "sessionId": .string("s1"),
                "update": .object(["sessionUpdate": .string("plan")])
            ])
        ))

        #expect(ACPRPC.decode(line: "") == nil)
        #expect(ACPRPC.decode(line: "not-json") == nil)
        #expect(ACPRPC.decode(line: #"{"jsonrpc":"2.0"}"#) == nil)
    }

    @Test func requestIDStableKeyDistinguishesNumbersFromStrings() {
        #expect(ACPRPC.RequestID.number(5).stableKey != ACPRPC.RequestID.string("5").stableKey)
        #expect(ACPRPC.RequestID.number(5).stableKey == "number:5")
        #expect(ACPRPC.RequestID.string("5").stableKey == "string:5")
    }

    @Test func rejectsNonExactNumbersInRequestIDAndDefaultsInErrorBodyWithoutTrapping() {
        let nonExactValues: [Double] = [
            .nan,
            .infinity,
            -.infinity,
            1.5,
            -2.25,
            1e30,
            -1e30
        ]

        for value in nonExactValues {
            #expect(ACPRPC.RequestID(json: .number(value)) == nil)

            let body = ACPRPC.ErrorBody(json: .object([
                "code": .number(value),
                "message": .string("bad code")
            ]))
            #expect(body?.code == 0)
            #expect(body?.message == "bad code")
        }

        // Decoding JSON lines with fractional or huge numeric IDs/codes does not trap.
        #expect(ACPRPC.decode(line: #"{"jsonrpc":"2.0","id":1.5,"result":{}}"#) == nil)
        #expect(ACPRPC.decode(line: #"{"jsonrpc":"2.0","id":1e30,"result":{}}"#) == nil)

        let hugeCodeFailure = ACPRPC.decode(
            line: #"{"jsonrpc":"2.0","id":7,"error":{"code":1e30,"message":"overflow"}}"#
        )
        #expect(hugeCodeFailure == .failure(
            id: .number(7),
            error: ACPRPC.ErrorBody(code: 0, message: "overflow")
        ))
    }

    @Test func decodesMalformedNonNullErrorAsFailureAndRejectsMissingResultAndError() {
        let missingMessage = ACPRPC.decode(line: #"{"id":3,"error":{"code":-32000}}"#)
        #expect(missingMessage == .failure(
            id: .number(3),
            error: ACPRPC.ErrorBody(code: -32000, message: "JSON-RPC error -32000")
        ))

        let stringError = ACPRPC.decode(line: #"{"id":3,"error":"boom"}"#)
        #expect(stringError == .failure(
            id: .number(3),
            error: ACPRPC.ErrorBody(code: 0, message: "boom")
        ))

        let overflowCodeMissingMessage = ACPRPC.decode(line: #"{"id":3,"error":{"code":1e30}}"#)
        #expect(overflowCodeMissingMessage == .failure(
            id: .number(3),
            error: ACPRPC.ErrorBody(code: 0, message: "JSON-RPC error 0")
        ))

        // Envelope with only "id" (neither "result" nor "error") must not decode as a response.
        #expect(ACPRPC.decode(line: #"{"id":3}"#) == nil)
        #expect(ACPRPC.decode(line: #"{"jsonrpc":"2.0","id":"req_1"}"#) == nil)
        #expect(ACPRPC.decode(line: #"{"id":3,"error":null}"#) == nil)

        // Explicit "result": null remains a valid response.
        #expect(ACPRPC.decode(line: #"{"id":3,"result":null}"#) == .response(id: .number(3), result: .null))
    }

    @Test func parsesConfigOptionsAndLegacyModesAndModels() throws {
        let modernPayload: JSONValue = .object([
            "configOptions": .array([
                .object([
                    "id": .string("llm_model"),
                    "name": .string("Model"),
                    "category": .string("model"),
                    "type": .string("select"),
                    "currentValue": .string("pro"),
                    "options": .array([
                        .object([
                            "name": .string("Gemini"),
                            "options": .array([
                                .object(["value": .string("pro"), "name": .string("Gemini Pro")]),
                                .object(["value": .string("flash"), "name": .string("Gemini Flash")])
                            ])
                        ])
                    ])
                ]),
                .object([
                    "id": .string("thought_level"),
                    "name": .string("Thought Level"),
                    "type": .string("select"),
                    "currentValue": .string("high"),
                    "options": .array([
                        .object(["value": .string("low"), "name": .string("Low")]),
                        .object(["value": .string("high"), "name": .string("High")])
                    ])
                ])
            ])
        ])

        let modern = ACPRPC.SessionConfiguration(json: modernPayload)
        let modelOpt = try #require(modern.configOption(category: "model", fallbackIDs: ["model"]))
        #expect(modelOpt.id == "llm_model")
        #expect(modelOpt.currentValue == "pro")
        #expect(modelOpt.options.count == 2)
        #expect(modelOpt.options.first?.group == "Gemini")

        let effortOpt = try #require(modern.configOption(category: "thought_level", fallbackIDs: ["thought_level"]))
        #expect(effortOpt.id == "thought_level")
        #expect(effortOpt.currentValue == "high")
        #expect(effortOpt.options.map(\.value) == ["low", "high"])

        let legacyPayload: JSONValue = .object([
            "modes": .object([
                "currentModeId": .string("plan"),
                "availableModes": .array([
                    .object(["id": .string("default"), "name": .string("Default")]),
                    .object(["id": .string("plan"), "name": .string("Plan"), "description": .string("Plan first")])
                ])
            ]),
            "models": .object([
                "currentModelId": .string("flash"),
                "availableModels": .array([
                    .object(["modelId": .string("pro"), "name": .string("Gemini Pro")]),
                    .object(["id": .string("flash"), "name": .string("Gemini Flash")])
                ])
            ])
        ])

        let legacy = ACPRPC.SessionConfiguration(json: legacyPayload)
        #expect(legacy.configOptions.isEmpty)
        #expect(legacy.modes?.currentModeID == "plan")
        #expect(legacy.modes?.availableModes.map(\.id) == ["default", "plan"])
        #expect(legacy.models?.currentModelID == "flash")
        #expect(legacy.models?.availableModels.map(\.modelID) == ["pro", "flash"])
    }

    @Test func encodesPermissionOutcomesAndClassifiesPermissionOptions() throws {
        let selected = ACPRPC.permissionSelectedResponse(optionID: "allow_always")
        #expect(selected == .object([
            "outcome": .object([
                "outcome": .string("selected"),
                "optionId": .string("allow_always")
            ])
        ]))

        let cancelled = ACPRPC.permissionCancelledResponse()
        #expect(cancelled == .object([
            "outcome": .object([
                "outcome": .string("cancelled")
            ])
        ]))

        let allowOnce = try #require(ACPRPC.PermissionOption(json: .object([
            "optionId": .string("allow_once"), "name": .string("Allow once"), "kind": .string("allow_once")
        ])))
        let rejectAlways = try #require(ACPRPC.PermissionOption(json: .object([
            "optionId": .string("reject_always"), "name": .string("Reject always"), "kind": .string("reject_always")
        ])))
        let fallbackDeny = try #require(ACPRPC.PermissionOption(json: .object([
            "optionId": .string("deny_tool"), "name": .string("Deny")
        ])))
        let fallbackAllow = try #require(ACPRPC.PermissionOption(json: .object([
            "optionId": .string("proceed"), "name": .string("Proceed")
        ])))

        #expect(allowOnce.allowsAction)
        #expect(!rejectAlways.allowsAction)
        #expect(!fallbackDeny.allowsAction)
        #expect(fallbackAllow.allowsAction)
    }

    @Test func parsesCapabilitiesPromptResponseAndOutgoingPayloads() {
        let caps = ACPRPC.AgentCapabilities(initializeResult: .object([
            "agentCapabilities": .object([
                "loadSession": .bool(true),
                "sessionCapabilities": .object(["resume": .object([:])]),
                "promptCapabilities": .object(["image": .bool(true), "audio": .bool(false), "embeddedContext": .bool(true)])
            ])
        ]))
        #expect(caps.loadSession)
        #expect(caps.supportsResume)
        #expect(caps.promptCapabilities.image)
        #expect(!caps.promptCapabilities.audio)
        #expect(caps.promptCapabilities.embeddedContext)

        let image = ChatImage(mediaType: "image/png", base64: "AAAA")
        let withImages = ACPRPC.promptBlocks(from: [.text("hi"), .image(image)], supportsImages: true)
        #expect(withImages.count == 2)
        #expect(withImages[1]["type"] == .string("image"))
        #expect(withImages[1]["mimeType"] == .string("image/png"))

        let withoutImages = ACPRPC.promptBlocks(from: [.text("hi"), .image(image)], supportsImages: false)
        #expect(withoutImages.count == 1)

        let newWithPrompt = ACPRPC.sessionNewParams(cwd: "/tmp/repo", systemPromptAppend: "Be concise.")
        #expect(newWithPrompt["_meta"]?["antigravity"]?["systemPrompt"]?["append"] == .string("Be concise."))

        let newWithoutPrompt = ACPRPC.sessionNewParams(cwd: "/tmp/repo", systemPromptAppend: "   ")
        #expect(newWithoutPrompt["_meta"] == nil)

        let promptResp = ACPRPC.PromptResponse(json: .object([
            "stopReason": .string("end_turn"),
            "usage": .object([
                "inputTokens": .number(100),
                "outputTokens": .number(50),
                "totalTokens": .number(150)
            ]),
            "cost": .object(["amount": .number(0.025), "currency": .string("USD")])
        ]))
        #expect(promptResp.stopReason == "end_turn")
        #expect(promptResp.inputTokens == 100)
        #expect(promptResp.outputTokens == 50)
        #expect(promptResp.totalTokens == 150)
        #expect(promptResp.costUSD == 0.025)
    }

    @Test func parsesSupportsAdditionalDirectoriesCapability() {
        let camelObject = ACPRPC.AgentCapabilities(initializeResult: .object([
            "agentCapabilities": .object([
                "sessionCapabilities": .object(["additionalDirectories": .object([:])])
            ])
        ]))
        #expect(camelObject.supportsAdditionalDirectories)

        let snakeParent = ACPRPC.AgentCapabilities(initializeResult: .object([
            "agentCapabilities": .object([
                "session_capabilities": .object(["additionalDirectories": .object([:])])
            ])
        ]))
        #expect(snakeParent.supportsAdditionalDirectories)

        let boolTrue = ACPRPC.AgentCapabilities(initializeResult: .object([
            "agentCapabilities": .object([
                "sessionCapabilities": .object(["additionalDirectories": .bool(true)])
            ])
        ]))
        #expect(boolTrue.supportsAdditionalDirectories)

        let boolFalse = ACPRPC.AgentCapabilities(initializeResult: .object([
            "agentCapabilities": .object([
                "sessionCapabilities": .object(["additionalDirectories": .bool(false)])
            ])
        ]))
        #expect(!boolFalse.supportsAdditionalDirectories)

        let nullValue = ACPRPC.AgentCapabilities(initializeResult: .object([
            "agentCapabilities": .object([
                "sessionCapabilities": .object(["additionalDirectories": .null])
            ])
        ]))
        #expect(!nullValue.supportsAdditionalDirectories)

        let absent = ACPRPC.AgentCapabilities(initializeResult: .object([
            "agentCapabilities": .object([
                "sessionCapabilities": .object(["resume": .object([:])])
            ])
        ]))
        #expect(!absent.supportsAdditionalDirectories)
    }

    @Test func sessionOpenParamsEmitAdditionalDirectoriesOnlyWhenNonEmpty() {
        let dirs = ["/repo/a", "/repo/with spaces"]

        let newWithDirs = ACPRPC.sessionNewParams(
            cwd: "/repo",
            additionalDirectories: dirs,
            systemPromptAppend: "Be concise."
        )
        #expect(newWithDirs["additionalDirectories"] == .array([.string("/repo/a"), .string("/repo/with spaces")]))
        #expect(newWithDirs["_meta"]?["antigravity"]?["systemPrompt"]?["append"] == .string("Be concise."))

        let newEmpty = ACPRPC.sessionNewParams(cwd: "/repo", additionalDirectories: ["", "   "])
        #expect(newEmpty["additionalDirectories"] == nil)

        let loadWithDirs = ACPRPC.sessionLoadParams(
            sessionID: "sess_1",
            cwd: "/repo",
            additionalDirectories: dirs
        )
        #expect(loadWithDirs["additionalDirectories"] == .array([.string("/repo/a"), .string("/repo/with spaces")]))
        #expect(ACPRPC.sessionLoadParams(sessionID: "sess_1", cwd: "/repo")["additionalDirectories"] == nil)

        let resumeWithDirs = ACPRPC.sessionResumeParams(
            sessionID: "sess_1",
            cwd: "/repo",
            additionalDirectories: dirs
        )
        #expect(resumeWithDirs["additionalDirectories"] == .array([.string("/repo/a"), .string("/repo/with spaces")]))
        #expect(ACPRPC.sessionResumeParams(sessionID: "sess_1", cwd: "/repo")["additionalDirectories"] == nil)
    }

    private func decodeJSON(_ line: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
    }
}
