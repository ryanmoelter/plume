#if DEBUG
import Foundation

/// Shared debug-only session store so `FakeACPBackend.makeClient(environment:)`
/// preserves committed history and configuration across Refresh Conversation
/// and Reconnect in a running Debug app.
@MainActor
final class FakeACPDebugStore {
    static let shared = FakeACPDebugStore()

    private struct Bucket {
        var sessions: [String: FakeACPServer.SessionState] = [:]
        var sessionCounter: Int = 0
        var timestampCounter: Int = 0
    }

    private var buckets: [FakeACPKnobs: Bucket] = [:]

    func sessions(for knobs: FakeACPKnobs) -> [String: FakeACPServer.SessionState] {
        buckets[knobs]?.sessions ?? [:]
    }

    func sessionCounter(for knobs: FakeACPKnobs) -> Int {
        buckets[knobs]?.sessionCounter ?? 0
    }

    func timestampCounter(for knobs: FakeACPKnobs) -> Int {
        buckets[knobs]?.timestampCounter ?? 0
    }

    func save(
        sessions: [String: FakeACPServer.SessionState],
        sessionCounter: Int,
        timestampCounter: Int,
        for knobs: FakeACPKnobs
    ) {
        buckets[knobs] = Bucket(
            sessions: sessions,
            sessionCounter: sessionCounter,
            timestampCounter: timestampCounter
        )
    }

    func reset() {
        buckets.removeAll()
    }
}

/// Debug-only entry point wiring `FakeACPServer` behind `ACPClient` when
/// `PLUME_ACP_FAKE` is set in the environment.
nonisolated enum FakeACPBackend {
    static var isEnabled: Bool {
        isEnabled(environment: ProcessInfo.processInfo.environment)
    }

    static func isEnabled(environment: [String: String]) -> Bool {
        FakeACPKnobs.fromEnvironment(environment) != nil
    }

    /// Clears persisted Debug sessions from `FakeACPDebugStore.shared`.
    @MainActor
    static func resetSharedStore() {
        FakeACPDebugStore.shared.reset()
    }

    /// Returns an `ACPClient` backed by `FakeACPServer` and (unless `ephemeral` is true)
    /// `FakeACPDebugStore.shared` when `PLUME_ACP_FAKE` is set, or `nil` to fall through
    /// to the real `agy acp` subprocess.
    @MainActor
    static func makeClient(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        ephemeral: Bool = false
    ) -> ACPClient? {
        guard let knobs = FakeACPKnobs.fromEnvironment(environment) else { return nil }
        return makeClient(knobs: knobs, seededSessions: [], store: ephemeral ? nil : .shared)
    }

    /// Isolated constructor for unit tests supplying explicit knobs (no shared store by default).
    @MainActor
    static func makeClient(
        knobs: FakeACPKnobs,
        seededSessions: [FakeACPServer.SeededSession] = [],
        listPageSize: Int? = nil,
        store: FakeACPDebugStore? = nil
    ) -> ACPClient {
        let transport = FakeACPTransport(
            knobs: knobs,
            seededSessions: seededSessions,
            listPageSize: listPageSize,
            store: store
        )
        let client = ACPClient { line in
            transport.write(line: line)
        }
        transport.client = client
        return client
    }
}

/// Bridges `ACPClient.writeLine` onto `FakeACPServer` with asynchronous
/// `@MainActor` delivery so `ACPClient.request` always finishes registering
/// its continuation before any response arrives.
@MainActor
private final class FakeACPTransport {
    private let knobs: FakeACPKnobs
    private let store: FakeACPDebugStore?
    private var server: FakeACPServer
    private let delayMS: Int
    weak var client: ACPClient?

    private var inboundQueue: [String] = []
    private var isProcessingInbound = false
    private var pumpTask: Task<Void, Never>?
    private var pumpGeneration = 0

    init(
        knobs: FakeACPKnobs,
        seededSessions: [FakeACPServer.SeededSession],
        listPageSize: Int? = nil,
        store: FakeACPDebugStore?
    ) {
        self.knobs = knobs
        self.store = store
        self.delayMS = knobs.delayMS
        self.server = FakeACPServer(
            knobs: knobs,
            streamsStepByStep: knobs.delayMS > 0,
            seededSessions: seededSessions,
            listPageSize: listPageSize
        )
        syncFromStore()
    }

    func write(line: String) -> Bool {
        guard client != nil else { return false }
        inboundQueue.append(line)
        if !isProcessingInbound {
            isProcessingInbound = true
            let delay = Self.method(of: line) == "initialize" ? knobs.connectDelayMS : 0
            Task { @MainActor [weak self] in
                if delay > 0 { try? await Task.sleep(for: .milliseconds(delay)) }
                self?.drainInbound()
            }
        }
        return true
    }

    private static func method(of line: String) -> String? {
        let message = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
        return message?["method"]?.stringValue
    }

    private func cancelPump() {
        pumpGeneration += 1
        pumpTask?.cancel()
        pumpTask = nil
    }

    private func drainInbound() {
        defer { isProcessingInbound = false }
        while !inboundQueue.isEmpty {
            guard let client, client.writeLine != nil else {
                inboundQueue.removeAll()
                cancelPump()
                return
            }
            let line = inboundQueue.removeFirst()
            syncFromStore()
            let immediate = server.handle(line: line)
            syncToStore()
            if store != nil, Self.method(of: line) == "session/prompt", !knobs.failingMethods.contains("session/prompt") {
                FakeAntigravityUsage.shared.recordTurn()
            }
            if !server.hasQueuedStreamFrames {
                cancelPump()
            }
            for outbound in immediate {
                guard client.writeLine != nil else {
                    inboundQueue.removeAll()
                    cancelPump()
                    return
                }
                client.receive(line: outbound)
            }
            if server.hasQueuedStreamFrames && pumpTask == nil {
                pumpGeneration += 1
                let generation = pumpGeneration
                pumpTask = Task { @MainActor [weak self] in
                    await self?.pumpStream(generation: generation)
                }
            }
        }
    }

    private func pumpStream(generation: Int) async {
        defer {
            if pumpGeneration == generation {
                pumpTask = nil
            }
        }
        while !Task.isCancelled && pumpGeneration == generation {
            if delayMS > 0 {
                do {
                    try await Task.sleep(for: .milliseconds(delayMS))
                } catch {
                    return
                }
            }
            guard !Task.isCancelled,
                  pumpGeneration == generation,
                  let client,
                  client.writeLine != nil
            else { return }
            syncFromStore()
            let frame = server.nextStreamedLine()
            syncToStore()
            guard let frame else { return }
            guard !Task.isCancelled, pumpGeneration == generation else { return }
            client.receive(line: frame)
        }
    }

    private func syncFromStore() {
        guard let store else { return }
        server.restorePersistedSessions(
            store.sessions(for: knobs),
            sessionCounter: store.sessionCounter(for: knobs),
            timestampCounter: store.timestampCounter(for: knobs)
        )
    }

    private func syncToStore() {
        guard let store else { return }
        store.save(
            sessions: server.sessions,
            sessionCounter: server.sessionCounter,
            timestampCounter: server.timestampCounter,
            for: knobs
        )
    }
}
#endif
