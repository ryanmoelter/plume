import Foundation
import Network
import os
import Security

/// Loopback-only (`127.0.0.1`, ephemeral port `0`) Streamable HTTP MCP bridge
/// that exposes a `PlumeMCPServer` to `agy acp` (which advertises
/// `mcpCapabilities.http: true`).
///
/// Every instance generates a 256-bit random Bearer token required on every
/// request and verified with constant-time comparison.
@MainActor
final class PlumeMCPHTTPBridge {
    enum BridgeError: Error, LocalizedError {
        case invalidPort
        case failed(NWError)

        var errorDescription: String? {
            switch self {
            case .invalidPort:
                return "Could not determine the ephemeral port for the Plume MCP HTTP bridge."
            case .failed(let error):
                return "Plume MCP HTTP bridge failed: \(error.localizedDescription)"
            }
        }
    }

    nonisolated static let maxBodyBytes = 4 * 1024 * 1024
    nonisolated static let maxHeaderBytes = 64 * 1024
    nonisolated static let endpointPath = "/mcp"

    /// What any local process can hold open, token or not.
    struct Limits {
        /// Room for calls that wait on the user, as an offer does.
        var maxConnections = 64
        /// Connections that haven't sent the token yet. A new one past this
        /// closes the oldest, since refusing it would let a process that opens
        /// idle connections lock out the agent's calls.
        var maxUnauthorizedConnections = 16
        /// Returns once a connection has had long enough to send its request.
        /// The answer may take as long as the tool does.
        var readDeadline: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(10)) }
    }

    let mcpServer: PlumeMCPServer
    private let token: String
    private let limits: Limits
    private let queue = DispatchQueue(label: "com.ryanmoelter.plume.mcp-http-bridge")

    private var listener: NWListener?
    private var boundURL: URL?
    private var startContinuation: CheckedContinuation<URL, Error>?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    /// Those that haven't sent the token yet, oldest first.
    private var unauthorizedConnections: [ObjectIdentifier] = []

    var url: URL? { boundURL }

    init(mcpServer: PlumeMCPServer, limits: Limits = Limits()) {
        self.mcpServer = mcpServer
        self.limits = limits
        self.token = Self.generateBearerToken()
    }

    /// Starts listening on `127.0.0.1` with an ephemeral port and returns
    /// `http://127.0.0.1:<port>/mcp`.
    func start() async throws -> URL {
        if let boundURL { return boundURL }
        if let listener {
            listener.cancel()
            self.listener = nil
        }

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: .any
        )
        let listener = try NWListener(using: parameters)
        self.listener = listener

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.startContinuation = continuation
                listener.newConnectionHandler = { [weak self] connection in
                    Task { @MainActor [weak self] in
                        self?.accept(connection)
                    }
                }
                listener.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor [weak self] in
                        self?.handleListenerState(state, listener: listener)
                    }
                }
                listener.start(queue: self.queue)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.boundURL == nil {
                    self.stop()
                } else {
                    self.cancelPendingStart()
                }
            }
        }
    }

    /// Cancels the listener and all active connections idempotently.
    func stop() {
        cancelPendingStart()
        if let listener {
            listener.stateUpdateHandler = nil
            listener.newConnectionHandler = nil
            listener.cancel()
            self.listener = nil
        }
        boundURL = nil
        let connections = activeConnections.values
        activeConnections.removeAll()
        unauthorizedConnections.removeAll()
        for connection in connections {
            connection.cancel()
        }
    }

    /// ACP `mcpServers` entry for `session/new`, `session/load`, or `session/resume`.
    func acpServerConfig() -> JSONValue? {
        guard let url = boundURL else { return nil }
        return .object([
            "type": .string("http"),
            "name": .string(mcpServer.name),
            "url": .string(url.absoluteString),
            "headers": .array([
                .object([
                    "name": .string("Authorization"),
                    "value": .string("Bearer \(token)")
                ])
            ])
        ])
    }

    // MARK: - Listener & Connection Lifecycle

    private func handleListenerState(_ state: NWListener.State, listener: NWListener) {
        guard self.listener === listener else { return }
        switch state {
        case .ready:
            guard let port = listener.port?.rawValue, port > 0,
                  let url = URL(string: "http://127.0.0.1:\(port)\(Self.endpointPath)")
            else {
                self.listener = nil
                listener.cancel()
                startContinuation?.resume(throwing: BridgeError.invalidPort)
                startContinuation = nil
                return
            }
            boundURL = url
            startContinuation?.resume(returning: url)
            startContinuation = nil
        case .failed(let error):
            self.listener = nil
            boundURL = nil
            listener.cancel()
            if let continuation = startContinuation {
                startContinuation = nil
                continuation.resume(throwing: BridgeError.failed(error))
            } else {
                Log.agent.error("PlumeMCPHTTPBridge listener failed: \(error.localizedDescription, privacy: .public)")
            }
        case .cancelled:
            if self.listener === listener {
                self.listener = nil
                boundURL = nil
            }
            if let continuation = startContinuation {
                startContinuation = nil
                continuation.resume(throwing: CancellationError())
            }
        default:
            break
        }
    }

    private func cancelPendingStart() {
        if let continuation = startContinuation {
            startContinuation = nil
            continuation.resume(throwing: CancellationError())
        }
    }

    private func accept(_ connection: NWConnection) {
        if unauthorizedConnections.count >= limits.maxUnauthorizedConnections {
            activeConnections.removeValue(forKey: unauthorizedConnections.removeFirst())?.cancel()
        }
        let key = ObjectIdentifier(connection)
        activeConnections[key] = connection
        unauthorizedConnections.append(key)
        connection.start(queue: queue)
        Task { @MainActor [weak self] in
            guard let self else {
                connection.cancel()
                return
            }
            await self.handleConnection(connection, key: key)
        }
    }

    /// Counts a connection as the agent's once its token arrives. False when
    /// the agent already has as many as it may, or the bridge closed this one.
    private func authorize(_ key: ObjectIdentifier) -> Bool {
        guard activeConnections[key] != nil else { return false }
        guard let index = unauthorizedConnections.firstIndex(of: key) else { return true }
        guard activeConnections.count - unauthorizedConnections.count < limits.maxConnections else { return false }
        unauthorizedConnections.remove(at: index)
        return true
    }

    private func handleConnection(_ connection: NWConnection, key: ObjectIdentifier) async {
        defer {
            activeConnections.removeValue(forKey: key)
            unauthorizedConnections.removeAll { $0 == key }
            connection.cancel()
        }

        let deadline = Task { [limits] in
            try? await limits.readDeadline()
            if !Task.isCancelled { connection.cancel() }
        }
        defer { deadline.cancel() }

        var buffer = Data()
        var parsedRequest: HTTPRequest?
        while parsedRequest == nil {
            let (chunk, isComplete, error) = await Self.receiveChunk(from: connection)
            if let chunk, !chunk.isEmpty {
                buffer.append(chunk)
            }
            var hasToken = false
            let parsed = Self.parseRequest(from: buffer) { [token] headers in
                hasToken = Self.isAuthorized(headers: headers, expectedToken: token)
                return hasToken
            }
            if hasToken, !authorize(key) {
                Log.agent.error("PlumeMCPHTTPBridge refused a connection past its limit")
                return
            }
            switch parsed {
            case .complete(let request):
                parsedRequest = request
            case .unauthorized:
                await Self.refuse(
                    Self.errorResponse(status: 401, reason: "Unauthorized", message: "Missing or invalid bearer token."),
                    on: connection
                )
                return
            case .payloadTooLarge:
                await Self.refuse(
                    Self.errorResponse(status: 413, reason: "Payload Too Large", message: "Request body exceeds limit."),
                    on: connection
                )
                return
            case .badRequest(let message):
                await Self.refuse(
                    Self.errorResponse(status: 400, reason: "Bad Request", message: message),
                    on: connection
                )
                return
            case .incomplete:
                if error != nil || isComplete {
                    if !buffer.isEmpty {
                        await Self.sendResponse(
                            Self.errorResponse(status: 400, reason: "Bad Request", message: "Incomplete HTTP request."),
                            on: connection
                        )
                    }
                    return
                }
            }
        }

        deadline.cancel()
        guard let request = parsedRequest else { return }
        let answer = Task { await route(request) }
        let disconnect = Task {
            await Self.waitForDisconnect(of: connection)
            answer.cancel()
        }
        let response = await answer.value
        disconnect.cancel()
        await Self.sendResponse(response, on: connection)
    }

    private func route(_ request: HTTPRequest) async -> Data {
        let path = Self.normalizedPath(of: request.target)
        guard path == Self.endpointPath else {
            return Self.errorResponse(status: 404, reason: "Not Found", message: "Not found.")
        }

        switch request.method {
        case "POST":
            guard let json = try? JSONDecoder().decode(JSONValue.self, from: request.body) else {
                return Self.errorResponse(status: 400, reason: "Bad Request", message: "Invalid JSON body.")
            }
            if let reply = await mcpServer.handle(json),
               let data = try? JSONEncoder().encode(reply) {
                return Self.httpResponse(
                    status: 200,
                    reason: "OK",
                    headers: ["Content-Type": "application/json"],
                    body: data
                )
            }
            return Self.httpResponse(status: 202, reason: "Accepted", headers: [:], body: Data())

        case "DELETE":
            return Self.httpResponse(status: 200, reason: "OK", headers: [:], body: Data())

        case "GET":
            return Self.httpResponse(
                status: 405,
                reason: "Method Not Allowed",
                headers: ["Allow": "POST, DELETE"],
                body: Data()
            )

        default:
            return Self.httpResponse(
                status: 405,
                reason: "Method Not Allowed",
                headers: ["Allow": "POST, DELETE"],
                body: Data()
            )
        }
    }

    // MARK: - Network Continuation Helpers

    private nonisolated static func receiveChunk(from connection: NWConnection) async -> (Data?, Bool, NWError?) {
        await withCheckedContinuation { continuation in
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { content, _, isComplete, error in
                continuation.resume(returning: (content, isComplete, error))
            }
        }
    }

    /// Returns once the client closes its side, discarding anything it sends
    /// before that. Cancelling the connection ends the wait too.
    private nonisolated static func waitForDisconnect(of connection: NWConnection) async {
        while true {
            let (_, isComplete, error) = await receiveChunk(from: connection)
            if isComplete || error != nil { return }
        }
    }

    private nonisolated static func sendResponse(_ data: Data, on connection: NWConnection) async {
        await withCheckedContinuation { continuation in
            connection.send(content: data, completion: .contentProcessed { _ in
                continuation.resume()
            })
        }
    }

    /// Answers a request that hasn't fully arrived, then discards the rest of
    /// it: closing with bytes unread resets the connection, and the client can
    /// lose the answer.
    private nonisolated static func refuse(_ response: Data, on connection: NWConnection) async {
        await withCheckedContinuation { continuation in
            connection.send(
                content: response, contentContext: .finalMessage, isComplete: true,
                completion: .contentProcessed { _ in continuation.resume() }
            )
        }
        await waitForDisconnect(of: connection)
    }

    // MARK: - Auth & Security

    nonisolated static func generateBearerToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            // Fallback should never happen on macOS, but guarantees non-empty entropy.
            return UUID().uuidString.replacingOccurrences(of: "-", with: "")
                + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for index in a.indices {
            diff |= a[index] ^ b[index]
        }
        return diff == 0
    }

    nonisolated static func isAuthorized(headers: [String: String], expectedToken: String) -> Bool {
        guard let header = headers["authorization"] else { return false }
        let prefix = "Bearer "
        guard header.hasPrefix(prefix) else { return false }
        let provided = String(header.dropFirst(prefix.count))
        return constantTimeEquals(provided, expectedToken)
    }

    // MARK: - HTTP/1.1 Parser & Response Builder

    nonisolated struct HTTPRequest: Equatable {
        let method: String
        let target: String
        /// Lowercased header names.
        let headers: [String: String]
        let body: Data
    }

    nonisolated enum ParseResult: Equatable {
        case incomplete
        case complete(HTTPRequest)
        case unauthorized
        case payloadTooLarge
        case badRequest(String)
    }

    nonisolated static func normalizedPath(of target: String) -> String {
        guard let queryIndex = target.firstIndex(of: "?") else { return target }
        return String(target[..<queryIndex])
    }

    /// `isAuthorized` reads the headers before anything looks at the body.
    nonisolated static func parseRequest(
        from buffer: Data, isAuthorized: ([String: String]) -> Bool = { _ in true }
    ) -> ParseResult {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerEnd = buffer.range(of: separator) else {
            if buffer.count > maxHeaderBytes {
                return .badRequest("Request headers exceed limit.")
            }
            return .incomplete
        }
        if headerEnd.lowerBound > maxHeaderBytes {
            return .badRequest("Request headers exceed limit.")
        }

        let headData = buffer[..<headerEnd.lowerBound]
        guard let headText = String(data: headData, encoding: .utf8) else {
            return .badRequest("Invalid header encoding.")
        }
        let lines = headText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .badRequest("Missing request line.")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            return .badRequest("Malformed request line.")
        }
        let method = String(parts[0])
        let target = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                return .badRequest("Malformed header line.")
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if let existing = headers[name], name == "transfer-encoding" {
                headers[name] = "\(existing), \(value)"
            } else {
                headers[name] = value
            }
        }

        guard isAuthorized(headers) else { return .unauthorized }

        let bodyStart = headerEnd.upperBound
        let remaining = buffer[bodyStart...]

        if let transferEncoding = headers["transfer-encoding"]?.lowercased(),
           transferEncoding.contains("chunked") {
            switch decodeChunkedBody(remaining) {
            case .complete(let body):
                return .complete(HTTPRequest(method: method, target: target, headers: headers, body: body))
            case .incomplete:
                return .incomplete
            case .payloadTooLarge:
                return .payloadTooLarge
            case .badRequest(let message):
                return .badRequest(message)
            }
        }

        if let rawLength = headers["content-length"] {
            guard let contentLength = Int(rawLength), contentLength >= 0 else {
                return .badRequest("Invalid Content-Length header.")
            }
            guard contentLength <= maxBodyBytes else {
                return .payloadTooLarge
            }
            guard remaining.count >= contentLength else {
                return .incomplete
            }
            let bodyEnd = remaining.index(remaining.startIndex, offsetBy: contentLength)
            return .complete(HTTPRequest(
                method: method,
                target: target,
                headers: headers,
                body: Data(remaining[..<bodyEnd])
            ))
        }

        return .complete(HTTPRequest(method: method, target: target, headers: headers, body: Data()))
    }

    private nonisolated enum ChunkedResult {
        case incomplete
        case complete(Data)
        case payloadTooLarge
        case badRequest(String)
    }

    private nonisolated static func decodeChunkedBody(_ data: Data.SubSequence) -> ChunkedResult {
        let crlf = Data("\r\n".utf8)
        var cursor = data.startIndex
        var decoded = Data()

        while true {
            guard let lineEnd = data[cursor...].range(of: crlf) else {
                return .incomplete
            }
            let sizeSlice = data[cursor..<lineEnd.lowerBound]
            guard let sizeLine = String(data: sizeSlice, encoding: .utf8) else {
                return .badRequest("Invalid chunk size line.")
            }
            let sizeToken = sizeLine.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespaces)
            guard let chunkSize = Int(sizeToken, radix: 16), chunkSize >= 0 else {
                return .badRequest("Invalid chunk size.")
            }

            cursor = lineEnd.upperBound
            if chunkSize == 0 {
                // Consume empty trailer line ("\r\n") or trailers terminated by "\r\n\r\n".
                let tail = data[cursor...]
                if tail.starts(with: crlf) {
                    return .complete(decoded)
                }
                if tail.range(of: Data("\r\n\r\n".utf8)) != nil {
                    return .complete(decoded)
                }
                return .incomplete
            }

            guard chunkSize <= maxBodyBytes - decoded.count else {
                return .payloadTooLarge
            }

            let available = data.distance(from: cursor, to: data.endIndex)
            guard available >= chunkSize + 2 else {
                return .incomplete
            }
            let chunkEnd = data.index(cursor, offsetBy: chunkSize)
            decoded.append(contentsOf: data[cursor..<chunkEnd])
            let trailerEnd = data.index(chunkEnd, offsetBy: 2)
            guard data[chunkEnd..<trailerEnd] == crlf else {
                return .badRequest("Missing CRLF after chunk payload.")
            }
            cursor = trailerEnd
        }
    }

    nonisolated static func httpResponse(
        status: Int,
        reason: String,
        headers: [String: String],
        body: Data
    ) -> Data {
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        var allHeaders = headers
        allHeaders["Content-Length"] = "\(body.count)"
        allHeaders["Connection"] = "close"
        for key in allHeaders.keys.sorted() {
            head += "\(key): \(allHeaders[key] ?? "")\r\n"
        }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(body)
        return data
    }

    nonisolated static func errorResponse(status: Int, reason: String, message: String) -> Data {
        let payload = (try? JSONEncoder().encode(JSONValue.object(["error": .string(message)]))) ?? Data()
        return httpResponse(
            status: status,
            reason: reason,
            headers: ["Content-Type": "application/json"],
            body: payload
        )
    }
}
