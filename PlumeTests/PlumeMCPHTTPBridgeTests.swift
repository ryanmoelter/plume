import Darwin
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

        // 4. tools/call -> invokes handler, with no toolUseID when _meta carries none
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
        #expect(recorded.calls.first?.toolUseID == nil)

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

    // MARK: - Limits

    /// A blocking TCP client that can stop partway through a request, which
    /// `URLSession` can't.
    private nonisolated final class RawClient: Sendable {
        private let fd: Int32

        init(port: Int) throws {
            fd = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(port).bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            // Only a failing test waits this out.
            var timeout = timeval(tv_sec: 20, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var noSigpipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigpipe, socklen_t(MemoryLayout<Int32>.size))
        }

        deinit { close(fd) }

        func send(_ text: String) {
            let bytes = Array(text.utf8)
            _ = write(fd, bytes, bytes.count)
        }

        /// Everything until the server closes the connection, or nil when it
        /// leaves it open.
        func readToEnd() async -> String? {
            await Task.detached { [self] in
                var received = Data()
                var chunk = [UInt8](repeating: 0, count: 4096)
                while true {
                    let count = read(fd, &chunk, chunk.count)
                    if count < 0 { return errno == ECONNRESET ? String(decoding: received, as: UTF8.self) : nil }
                    if count == 0 { return String(decoding: received, as: UTF8.self) }
                    received.append(chunk, count: count)
                }
            }.value
        }
    }

    private func limitedBridge(
        maxConnections: Int = 64,
        readDeadline: @escaping @Sendable () async throws -> Void,
        callTool: @escaping (PlumeMCPServer.ToolCall) async -> PlumeMCPServer.ToolResult = { _ in .success("ok") }
    ) async throws -> (bridge: PlumeMCPHTTPBridge, port: Int, authorization: String) {
        let server = PlumeMCPServer(role: { .parent }, parentProvider: .antigravity, callTool: callTool)
        let bridge = PlumeMCPHTTPBridge(
            mcpServer: server, limits: .init(maxConnections: maxConnections, readDeadline: readDeadline)
        )
        let port = try #require(try await bridge.start().port)
        let header = bridge.acpServerConfig()?["headers"]?.arrayValue?.first?["value"]?.stringValue
        return (bridge, port, try #require(header))
    }

    private nonisolated static let never: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(86_400)) }

    @Test(.hangGuard, arguments: ["", "Authorization: Bearer wrong\r\n"])
    func anUnauthorizedRequestIsRefusedBeforeItsBodyArrives(header: String) async throws {
        let (bridge, port, _) = try await limitedBridge(readDeadline: Self.never)
        defer { bridge.stop() }
        let client = try RawClient(port: port)

        client.send("POST /mcp HTTP/1.1\r\n\(header)Content-Length: 1000\r\n\r\n")

        #expect(try #require(await client.readToEnd()).hasPrefix("HTTP/1.1 401 "))
    }

    @Test(.hangGuard) func aRequestThatStopsArrivingIsCutOff() async throws {
        let (bridge, port, authorization) = try await limitedBridge(readDeadline: {})
        defer { bridge.stop() }
        let client = try RawClient(port: port)

        client.send("POST /mcp HTTP/1.1\r\nAuthorization: \(authorization)\r\nContent-Length: 1000\r\n\r\n")

        #expect(await client.readToEnd() == "")
    }

    @Test(.hangGuard) func aToolThatWaitsOutlivesTheDeadline() async throws {
        let deadline = AsyncStream<Void>.makeStream()
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let (bridge, port, authorization) = try await limitedBridge(
            readDeadline: { for await _ in deadline.stream { return } },
            callTool: { _ in
                started.continuation.yield()
                for await _ in release.stream { break }
                return .success("answered")
            }
        )
        defer { bridge.stop() }
        let client = try RawClient(port: port)
        let body = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"send_message","arguments":{"to":"a","message":"b"}}}"#
        client.send("POST /mcp HTTP/1.1\r\nAuthorization: \(authorization)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)")
        for await _ in started.stream { break }

        deadline.continuation.yield()
        for _ in 0..<50 { await Task.yield() }
        release.continuation.yield()

        let reply = try #require(await client.readToEnd())
        #expect(reply.hasPrefix("HTTP/1.1 200 "))
        #expect(reply.contains("answered"))
    }

    private static let sendMessageBody =
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"send_message","arguments":{"to":"a","message":"b"}}}"#

    private static func post(_ body: String, authorization: String) -> String {
        "POST /mcp HTTP/1.1\r\nAuthorization: \(authorization)\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
    }

    private static func delete(authorization: String) -> String {
        "DELETE /mcp HTTP/1.1\r\nAuthorization: \(authorization)\r\n\r\n"
    }

    @Test(.hangGuard) func callsPastTheCapAreClosedUntilOneEnds() async throws {
        let started = AsyncStream<Void>.makeStream()
        let (bridge, port, authorization) = try await limitedBridge(
            maxConnections: 1, readDeadline: Self.never,
            callTool: { _ in
                started.continuation.yield()
                try? await Self.never()
                return .success("ok")
            }
        )
        defer { bridge.stop() }
        var waiting: RawClient? = try RawClient(port: port)
        waiting?.send(Self.post(Self.sendMessageBody, authorization: authorization))
        for await _ in started.stream { break }

        let refused = try RawClient(port: port)
        refused.send(Self.delete(authorization: authorization))
        #expect(await refused.readToEnd() == "")

        waiting = nil
        var reply = ""
        while reply.isEmpty {
            let next = try RawClient(port: port)
            next.send(Self.delete(authorization: authorization))
            reply = try #require(await next.readToEnd())
        }
        #expect(reply.hasPrefix("HTTP/1.1 200 "))
    }

    @Test(.hangGuard) func connectionsWithoutTheTokenCannotLockOutACall() async throws {
        let accepted = AsyncStream<Void>.makeStream()
        let (bridge, port, authorization) = try await limitedBridge(readDeadline: {
            accepted.continuation.yield()
            try await Self.never()
        })
        defer { bridge.stop() }
        let strangers = try (0..<64).map { _ in try RawClient(port: port) }
        var count = 0
        for await _ in accepted.stream {
            count += 1
            if count == strangers.count { break }
        }

        let client = try RawClient(port: port)
        client.send(Self.delete(authorization: authorization))

        #expect(try #require(await client.readToEnd()).hasPrefix("HTTP/1.1 200 "))
        withExtendedLifetime(strangers) {}
    }

    /// An agent that gives up on a call would otherwise leave its approval up,
    /// and a retry would add a second one.
    @Test func aClientThatDisconnectsCancelsItsCall() async throws {
        let started = AsyncStream<Void>.makeStream()
        let ended = AsyncStream<Bool>.makeStream()
        let giveUp = Task { try await Task.sleep(for: .seconds(20)); ended.continuation.yield(false) }
        defer { giveUp.cancel() }
        let (bridge, port, authorization) = try await limitedBridge(
            readDeadline: Self.never,
            callTool: { _ in
                started.continuation.yield()
                try? await Self.never()
                ended.continuation.yield(true)
                return .success("too late")
            }
        )
        defer { bridge.stop() }
        var client: RawClient? = try RawClient(port: port)
        client?.send(Self.post(Self.sendMessageBody, authorization: authorization))
        for await _ in started.stream { break }

        client = nil

        for await wasCancelled in ended.stream {
            #expect(wasCancelled)
            break
        }
    }
}
