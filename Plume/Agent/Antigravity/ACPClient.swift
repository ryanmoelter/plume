import Foundation
import os

/// Speaks JSON-RPC 2.0 ACP over one `agy acp` subprocess.
///
/// Owns transport framing, ordered delivery onto `@MainActor`, request/response
/// correlation, and fallback replies for unhandled server requests. Session
/// semantics live in `AntigravitySession`.
@MainActor
final class ACPClient {
    enum Failure: Error, Equatable, LocalizedError {
        case notRunning
        case exited(status: Int32, message: String?)
        case server(code: Int, message: String, data: JSONValue? = nil)

        var serverCode: Int? {
            guard case .server(let code, _, _) = self else { return nil }
            return code
        }

        var errorDescription: String? {
            switch self {
            case .notRunning:
                return "Antigravity is not running."
            case .exited(let status, let message):
                if let message, !message.isEmpty { return message }
                return "Antigravity exited with status \(status)."
            case .server(_, let message, _):
                return message
            }
        }
    }

    #if DEBUG
    /// Seam for Phase 4's fake ACP backend to replace the real transport in Debug builds.
    static var debugClientFactory: (@MainActor () -> ACPClient?)? = nil
    #endif

    static func makeDefaultClient() -> ACPClient {
        #if DEBUG
        if let client = debugClientFactory?() ?? FakeACPBackend.makeClient() {
            return client
        }
        #endif
        return ACPClient()
    }

    /// Nil in a test host that set no client of its own.
    static func makeProbeClient() -> ACPClient? {
        #if DEBUG
        if let client = debugClientFactory?() ?? FakeACPBackend.makeClient(ephemeral: true) {
            return client
        }
        #endif
        return TestHost.isRunning ? nil : ACPClient()
    }

    private var process: AgentProcess?
    let launchesProcess: Bool
    private(set) var writeLine: ((String) -> Bool)?
    private var lifecycleGeneration = 0
    private var nextRequestNumber = 0
    private var pending: [ACPRPC.RequestID: CheckedContinuation<JSONValue, Error>] = [:]

    /// `AgentProcess` delivers stdout lines in order on its serial queue.
    /// Draining them through one sequential consumer preserves exact wire order
    /// across the hop onto `@MainActor`.
    private lazy var incomingEvents = OrderedACPEvents { [weak self] event in
        switch event {
        case .line(let line, let generation):
            if self?.lifecycleGeneration == generation {
                self?.receive(line: line)
            }
        case .exit(let status, let message, let generation):
            if self?.lifecycleGeneration == generation {
                self?.handleExit(status: status, message: message)
            }
        }
    }

    var onNotification: ((_ method: String, _ params: JSONValue) -> Void)?
    /// Returns `true` if handled; returning `false` (or leaving unset) makes the
    /// client reply with JSON-RPC `-32601` Method not found so turns never stall.
    var onServerRequest: ((_ id: ACPRPC.RequestID, _ method: String, _ params: JSONValue) -> Bool)?
    var onExit: ((_ status: Int32, _ stderr: String?) -> Void)?

    var processIdentifier: Int32? { process?.processIdentifier }

    /// Pass `writeLine` to inject a fake/test transport without launching `AgentProcess`.
    init(writeLine: ((String) -> Bool)? = nil) {
        self.writeLine = writeLine
        self.launchesProcess = writeLine == nil
    }

    func start(
        workingDirectory: String,
        environment: [String: String] = [:],
        additionalDirectories: [String] = []
    ) throws {
        guard launchesProcess else { return }
        guard process == nil else { return }
        lifecycleGeneration += 1
        let generation = lifecycleGeneration
        let incomingEvents = incomingEvents
        let handler = AgentProcess(
            label: "antigravity",
            ledger: .forThisInstall,
            onLine: { line in
                incomingEvents.enqueue(.line(line, generation))
            },
            onExit: { status, errorLine in
                incomingEvents.enqueue(.exit(status, errorLine, generation))
            }
        )
        try handler.start(
            arguments: ACPCommand.arguments(
                autoCompactOverride: environment[ACPCommand.autoCompactOverrideEnvironmentKey],
                additionalDirectories: additionalDirectories
            ),
            workingDirectory: workingDirectory.isEmpty ? nil : workingDirectory,
            environment: environment
        )
        process = handler
        writeLine = { [weak handler] line in handler?.send(line: line) ?? false }
    }

    @discardableResult
    func request(
        _ method: String,
        params: JSONValue = .object([:]),
        onSent: (() -> Void)? = nil
    ) async throws -> JSONValue {
        nextRequestNumber += 1
        let id = ACPRPC.RequestID.number(nextRequestNumber)
        let line = ACPRPC.encodeRequest(id: id, method: method, params: params)
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            guard let line, writeLine?(line) == true else {
                pending.removeValue(forKey: id)?.resume(throwing: Failure.notRunning)
                return
            }
            onSent?()
        }
    }

    func notify(_ method: String, params: JSONValue = .object([:])) {
        guard let line = ACPRPC.encodeNotification(method: method, params: params) else { return }
        _ = writeLine?(line)
    }

    func respond(to id: ACPRPC.RequestID, result: JSONValue) {
        guard let line = ACPRPC.encodeResponse(id: id, result: result) else { return }
        _ = writeLine?(line)
    }

    func respondError(to id: ACPRPC.RequestID, code: Int, message: String) {
        guard let line = ACPRPC.encodeError(id: id, code: code, message: message) else { return }
        _ = writeLine?(line)
    }

    func receive(line: String) {
        guard let incoming = ACPRPC.decode(line: line) else {
            Log.agent.error("Undecodable antigravity ACP line")
            return
        }
        switch incoming {
        case .response(let id, let result):
            pending.removeValue(forKey: id)?.resume(returning: result)
        case .failure(let id, let error):
            pending.removeValue(forKey: id)?
                .resume(throwing: Failure.server(code: error.code, message: error.message, data: error.data))
        case .serverRequest(let id, let method, let params):
            let handled = onServerRequest?(id, method, params) ?? false
            if !handled {
                respondError(to: id, code: -32601, message: "Method not found: \(method)")
            }
        case .notification(let method, let params):
            onNotification?(method, params)
        }
    }

    /// Exercises the same ordered actor hop as subprocess stdout.
    func enqueueForTesting(_ line: String) {
        incomingEvents.enqueue(.line(line, lifecycleGeneration))
    }

    /// Simulates a subprocess exit for tests and fake backends.
    func simulateExit(status: Int32, stderr: String?) {
        handleExit(status: status, message: stderr)
    }

    @discardableResult
    func stop() -> AgentProcess? {
        lifecycleGeneration += 1
        let stopping = process
        stopping?.terminate()
        process = nil
        writeLine = nil
        drainPending(with: CancellationError())
        return stopping
    }

    private func handleExit(status: Int32, message: String?) {
        process = nil
        writeLine = nil
        drainPending(with: Failure.exited(status: status, message: message))
        onExit?(status, message)
    }

    private func drainPending(with error: Error) {
        let waiting = pending
        pending.removeAll()
        for continuation in waiting.values {
            continuation.resume(throwing: error)
        }
    }
}

private nonisolated enum ACPTransportEvent: Sendable {
    case line(String, Int)
    case exit(Int32, String?, Int)
}

/// Lock-protected FIFO producer with a single `@MainActor` drain task so lines
/// from `AgentProcess` never reorder across actor hops.
private nonisolated final class OrderedACPEvents: @unchecked Sendable {
    typealias Handler = @MainActor @Sendable (ACPTransportEvent) -> Void

    private let lock = NSLock()
    private let handler: Handler
    private var events: [ACPTransportEvent] = []
    private var isDraining = false

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func enqueue(_ event: ACPTransportEvent) {
        lock.lock()
        events.append(event)
        let shouldStart = !isDraining
        if shouldStart { isDraining = true }
        lock.unlock()

        if shouldStart {
            Task { await drain() }
        }
    }

    private func drain() async {
        while let event = next() {
            await handler(event)
        }
    }

    private func next() -> ACPTransportEvent? {
        lock.lock()
        defer { lock.unlock() }
        guard !events.isEmpty else {
            isDraining = false
            return nil
        }
        return events.removeFirst()
    }
}
