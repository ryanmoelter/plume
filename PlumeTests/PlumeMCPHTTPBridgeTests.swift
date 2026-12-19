import Foundation
import Testing
@testable import Plume

@MainActor
struct PlumeMCPHTTPBridgeTests {
    private final class RecordedCalls {
        var calls: [PlumeMCPServer.ToolCall] = []
    }

    private func makeBridge(
        role: PlumeMCPServer.Role = .parent,
        result: PlumeMCPServer.ToolResult = .success("ok")
    ) async throws -> (PlumeMCPHTTPBridge, URL, String, RecordedCalls) {
        let recorded = RecordedCalls()
        let server = PlumeMCPServer(
            role: { role },
            parentProvider: .antigravity,
            eagerForAntigravity: true
        ) { call in
            recorded.calls.append(call)
            return result
        }
        let bridge = PlumeMCPHTTPBridge(mcpServer: server)
        let url = try await bridge.start()
        let config = try #require(bridge.acpServerConfig())
        #expect(config["type"] == .string("http"))
        #expect(config["name"] == .string("plume"))
        #expect(config["url"] == .string(url.absoluteString))
        let authHeader = try #require(
            config["headers"]?.arrayValue?.first(where: { $0["name"] == .string("Authorization") })?["value"]?.stringValue
        )
        #expect(authHeader.hasPrefix("Bearer "))
        return (bridge, url, authHeader, recorded)
    }

    private func send(
        url: URL,
        method: String = "POST",
        authorization: String? = nil,
        body: Data? = nil
    ) async throws -> (HTTPURLResponse, Data) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let authorization {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        return (http, data)
    }

    @Test func initializeListCallNotificationAndDelete() async throws {
        let (bridge, url, auth, recorded) = try await makeBridge(result: .success("started"))
        defer { bridge.stop() }

        // 1. initialize -> 200 OK
        let initBody = try JSONEncoder().encode(JSONValue.object([
            "jsonrpc": .string("2.0"),
            "id": .number(1),
            "method": .string("initialize"),
            "params": .object([
                "protocolVersion": .string("2025-06-18"),
                "capabilities": .object([:]),
                "clientInfo": .object(["name": .string("agy")])
            ])
        ]))
        let (initResp, initData) = try await send(url: url, authorization: auth, body: initBody)
        #expect(initResp.statusCode == 200)
        let initJSON = try JSONDecoder().decode(JSONValue.self, from: initData)
        #expect(initJSON["result"]?["serverInfo"]?["name"] == .string("plume"))
        let instructions = try #require(initJSON["result"]?["instructions"]?.stringValue)
        #expect(instructions.contains("start_session"))
        #expect(!instructions.contains("ToolSearch"))

        // 2. notifications/initialized -> 202 Accepted
        let notifBody = try JSONEncoder().encode(JSONValue.object([
            "jsonrpc": .string("2.0"),
            "method": .string("notifications/initialized")
        ]))
        let (notifResp, notifData) = try await send(url: url, authorization: auth, body: notifBody)
        #expect(notifResp.statusCode == 202)
        #expect(notifData.isEmpty)

        // 3. tools/list -> 200 OK with antigravity/alwaysLoad and antigravity provider
        let listBody = try JSONEncoder().encode(JSONValue.object([
            "jsonrpc": .string("2.0"),
            "id": .number(2),
            "method": .string("tools/list")
        ]))
        let (listResp, listData) = try await send(url: url, authorization: auth, body: listBody)
        #expect(listResp.statusCode == 200)
        let listJSON = try JSONDecoder().decode(JSONValue.self, from: listData)
        let tools = try #require(listJSON["result"]?["tools"]?.arrayValue)
        #expect(tools.map { $0["name"]?.stringValue } == ["start_session", "send_message", "dismiss_task", "close_session"])
        for tool in tools {
            #expect(tool["_meta"]?["antigravity/alwaysLoad"] == .bool(true))
        }
        let startTool = try #require(tools.first { $0["name"] == .string("start_session") })
        let providers = startTool["inputSchema"]?["properties"]?["provider"]?["enum"]?.arrayValue?.compactMap(\.stringValue)
        #expect(providers == ["claude-code", "codex", "antigravity"])

        // 4. tools/call -> invokes handler and synthesizes toolUseID when absent
        let callBody = try JSONEncoder().encode(JSONValue.object([
            "jsonrpc": .string("2.0"),
            "id": .number(3),
            "method": .string("tools/call"),
            "params": .object([
                "name": .string("send_message"),
                "arguments": .object(["to": .string("child-1"), "message": .string("hi")])
            ])
        ]))
        let (callResp, callData) = try await send(url: url, authorization: auth, body: callBody)
        #expect(callResp.statusCode == 200)
        let callJSON = try JSONDecoder().decode(JSONValue.self, from: callData)
        #expect(callJSON["result"]?["content"]?.arrayValue?.first?["text"] == .string("started"))
        #expect(recorded.calls.count == 1)
        #expect(recorded.calls.first?.tool == .sendMessage)
        #expect(recorded.calls.first?.toolUseID?.hasPrefix("antigravity-mcp-") == true)

        // 5. DELETE /mcp -> 200 OK
        let (deleteResp, _) = try await send(url: url, method: "DELETE", authorization: auth)
        #expect(deleteResp.statusCode == 200)

        // 6. Stop is idempotent
        bridge.stop()
        bridge.stop()
        #expect(bridge.acpServerConfig() == nil)
    }

    @Test func rejectsAuthPathMethodAndInvalidJSON() async throws {
        let (bridge, url, auth, _) = try await makeBridge()
        defer { bridge.stop() }

        let pingBody = try JSONEncoder().encode(JSONValue.object([
            "jsonrpc": .string("2.0"),
            "id": .number(1),
            "method": .string("ping")
        ]))

        // Missing auth -> 401
        let (missingAuth, _) = try await send(url: url, body: pingBody)
        #expect(missingAuth.statusCode == 401)

        // Wrong token -> 401
        let (wrongAuth, _) = try await send(url: url, authorization: "Bearer wrong", body: pingBody)
        #expect(wrongAuth.statusCode == 401)

        // Wrong scheme -> 401
        let (wrongScheme, _) = try await send(url: url, authorization: auth.replacingOccurrences(of: "Bearer ", with: "Basic "), body: pingBody)
        #expect(wrongScheme.statusCode == 401)

        // Wrong path -> 404
        let otherURL = try #require(URL(string: url.absoluteString.replacingOccurrences(of: "/mcp", with: "/other")))
        let (notFound, _) = try await send(url: otherURL, authorization: auth, body: pingBody)
        #expect(notFound.statusCode == 404)

        // GET /mcp -> 405 with Allow: POST, DELETE
        let (methodNotAllowed, _) = try await send(url: url, method: "GET", authorization: auth)
        #expect(methodNotAllowed.statusCode == 405)
        #expect(methodNotAllowed.value(forHTTPHeaderField: "Allow") == "POST, DELETE")

        // Invalid JSON -> 400
        let (badJSON, _) = try await send(url: url, authorization: auth, body: Data("{not json".utf8))
        #expect(badJSON.statusCode == 400)
    }

    @Test func parsesChunkedBodyAndEnforcesSizeLimit() {
        let body = "{\"ok\":true}"
        let raw = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\n{\"ok\"\r\n6\r\n:true}\r\n0\r\n\r\n"
        guard case .complete(let request) = PlumeMCPHTTPBridge.parseRequest(from: Data(raw.utf8)) else {
            Issue.record("expected chunked request to parse")
            return
        }
        #expect(String(data: request.body, encoding: .utf8) == body)

        let oversized = "POST /mcp HTTP/1.1\r\nContent-Length: \(PlumeMCPHTTPBridge.maxBodyBytes + 1)\r\n\r\n"
        #expect(PlumeMCPHTTPBridge.parseRequest(from: Data(oversized.utf8)) == .payloadTooLarge)
    }

    @Test func rejectsAChunkSizeThatWouldOverflowTheRunningTotal() {
        let raw = "POST /mcp HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\n{\"ok\"\r\n7fffffffffffffff\r\n"
        #expect(PlumeMCPHTTPBridge.parseRequest(from: Data(raw.utf8)) == .payloadTooLarge)
    }

    @Test func constantTimeEqualsMatchesStrictly() {
        let token = PlumeMCPHTTPBridge.generateBearerToken()
        #expect(token.count == 64)
        #expect(PlumeMCPHTTPBridge.constantTimeEquals(token, token))
        #expect(!PlumeMCPHTTPBridge.constantTimeEquals(token, String(token.dropLast()) + "x"))
        #expect(!PlumeMCPHTTPBridge.constantTimeEquals(token, token + "0"))
    }
}
