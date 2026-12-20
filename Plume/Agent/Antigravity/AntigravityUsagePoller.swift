import Foundation
import Observation
import OSLog

/// Polls `agy usage --json` on a schedule and records the result in `AntigravityQuotaStore`.
@MainActor
@Observable
final class AntigravityUsagePoller {
    static let shared = AntigravityUsagePoller()
    nonisolated static let defaultTimeout: Duration = .seconds(15)

    private static let logger = Logger(subsystem: "com.ryanmoelter.plume", category: "AntigravityUsagePoller")

    private let store: AntigravityQuotaStore
    private let isCLIInstalled: @MainActor () -> Bool
    private let loadsSharedAvailability: Bool
    private let fetcher: @Sendable () async throws -> Data
    private let now: @Sendable () -> Date
    private let checkInterval: Duration
    private let canPoll: Bool

    private var loop: Task<Void, Never>?
    private var generation = 0
    private var isFetching = false
    private(set) var lastAttempt: Date?
    private(set) var lastOutcome: ClaudeUsagePollOutcome = .success
    private(set) var consecutiveFailures = 0

#if DEBUG
    /// Set once a driver injects a reading, so a poll cannot overwrite it.
    var isSuspended = false
#endif

    init(
        store: AntigravityQuotaStore = .shared,
        isCLIInstalled: (@MainActor () -> Bool)? = nil,
        fetcher: (@Sendable () async throws -> Data)? = nil,
        now: @escaping @Sendable () -> Date = { Date() },
        checkInterval: Duration = .seconds(60),
        canPoll: Bool = AntigravityUsagePoller.shouldPoll()
    ) {
        self.store = store
        self.loadsSharedAvailability = isCLIInstalled == nil
        self.isCLIInstalled = isCLIInstalled ?? {
            AgentCLIAvailability.shared.providers?.contains(.antigravity) ?? false
        }
        self.fetcher = fetcher ?? Self.defaultFetcher()
        self.now = now
        self.checkInterval = checkInterval
        self.canPoll = canPoll
    }

    func start() {
        guard loop == nil, canPoll else { return }
        let interval = checkInterval
        loop = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    guard let self else { return }
                    await self.pollIfDue()
                }
                try? await Task.sleep(for: interval)
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        generation += 1
    }

    /// An Antigravity turn ended; refreshes quota subject to the turn-end throttle
    /// (and failure backoff when failing).
    func turnEnded() {
        guard loop != nil else { return }
        Task { await pollAtTurnEnd() }
    }

    func pollAtTurnEnd() async {
        let currentTime = now()
        let isDue = ClaudeUsagePollSchedule.isDueAtTurnEnd(
            now: currentTime,
            isOverLimit: true,
            lastAttempt: lastAttempt,
            consecutiveFailures: consecutiveFailures,
            lastOutcome: lastOutcome
        )
        guard isDue else { return }
        _ = await poll(at: currentTime)
    }

    func pollIfDue() async {
        let currentTime = now()
        let isDue = ClaudeUsagePollSchedule.isDue(
            now: currentTime,
            lastAttempt: lastAttempt,
            outcome: lastOutcome,
            consecutiveFailures: consecutiveFailures
        )
        guard isDue else { return }
        _ = await poll(at: currentTime)
    }

    @discardableResult
    func pollNow() async -> Bool {
        await poll(at: now())
    }

    private func poll(at sentAt: Date) async -> Bool {
        guard mayApply(generation: generation), !isFetching else { return false }
        let sentGeneration = generation
        isFetching = true
        defer { isFetching = false }

        if loadsSharedAvailability {
            _ = await AgentCLIAvailability.shared.load()
            guard mayApply(generation: sentGeneration) else { return false }
        }

        guard isCLIInstalled() else {
            lastAttempt = sentAt
            lastOutcome = .skipped
            return false
        }

        lastAttempt = sentAt
        do {
            let data = try await fetcher()
            guard mayApply(generation: sentGeneration) else { return false }
            if store.record(jsonData: data, at: sentAt) {
                consecutiveFailures = 0
                lastOutcome = .success
                return true
            }
            consecutiveFailures += 1
            lastOutcome = .failed
            Self.logger.debug("Failed to parse `agy usage --json` output (\(data.count) bytes)")
            return false
        } catch {
            guard mayApply(generation: sentGeneration) else { return false }
            consecutiveFailures += 1
            lastOutcome = .failed
            Self.logger.debug("`agy usage --json` failed: \(error.localizedDescription)")
            return false
        }
    }

    private func mayApply(generation sentGeneration: Int) -> Bool {
#if DEBUG
        if isSuspended { return false }
#endif
        return sentGeneration == generation
    }

    private static func defaultFetcher() -> @Sendable () async throws -> Data {
#if DEBUG
        if FakeACPBackend.isEnabled {
            return { try await FakeAntigravityUsage.shared.fetch() }
        }
#endif
        return { try await Self.fetchUsageJSON() }
    }

    /// Never under a test run, which would otherwise spawn live `agy`.
    private static func shouldPoll() -> Bool {
        QuotaPersistence.sharedDefaults() != nil
    }

    nonisolated enum FetchError: LocalizedError {
        case nonZeroExit(Int32, String)
        case timedOut

        var errorDescription: String? {
            switch self {
            case .nonZeroExit(let status, let stderr):
                let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return detail.isEmpty
                    ? "`agy usage --json` exited with status \(status)"
                    : "`agy usage --json` exited with status \(status): \(detail)"
            case .timedOut:
                return "`agy usage --json` timed out"
            }
        }
    }

    /// Runs `agy usage --json` in the interactive login shell `AgentCLIInstallation`
    /// found `agy` through, since a PATH set only in `.zshrc` is otherwise missed.
    nonisolated static func fetchUsageJSON(timeout: Duration = AntigravityUsagePoller.defaultTimeout) async throws -> Data {
        let command = "\(shellQuoted(AgentProviderKind.antigravity.cliCommand)) usage --json"
        return try await runCapturingStdout(LoginShellCommand.wrap("exec " + command), timeout: timeout)
    }

    /// Runs `shellCommand` under `/bin/sh -mc`, resolving with its stdout once it
    /// exits and both pipes close, or failing at `timeout`.
    nonisolated static func runCapturingStdout(_ shellCommand: String, timeout: Duration) async throws -> Data {
        let environment = LoginShellCommand.childEnvironment(overrides: [:])

        let state = ProcessRunState()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                let stdoutPipe = Pipe.closeOnExec()
                let stderrPipe = Pipe.closeOnExec()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                // `-m` places the shell and `agy` in their own process group so
                // `kill(-pid, ...)` terminates the whole tree on timeout or cancel.
                process.arguments = ["-mc", shellCommand]
                process.environment = environment
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let stdoutBuffer = PipeBuffer()
                let stderrBuffer = PipeBuffer()
                let readGroup = DispatchGroup()
                readGroup.enter()
                readGroup.enter()

                let timeoutTask = DispatchWorkItem { state.timeout() }

                // The timeout stays armed until both pipes close: a background
                // process that inherited one can hold it open after the shell exits.
                process.terminationHandler = { terminated in
                    readGroup.notify(queue: BlockingWork.timers) {
                        state.cancelTimeout()
                        if terminated.terminationReason == .exit, terminated.terminationStatus == 0 {
                            state.finish(data: stdoutBuffer.snapshot())
                        } else {
                            let stderrText = String(data: stderrBuffer.snapshot(), encoding: .utf8) ?? ""
                            state.finish(error: FetchError.nonZeroExit(terminated.terminationStatus, stderrText))
                        }
                    }
                }

                do {
                    try process.run()
                } catch {
                    timeoutTask.cancel()
                    readGroup.leave()
                    readGroup.leave()
                    continuation.resume(throwing: error)
                    return
                }

                let (seconds, attoseconds) = timeout.components
                BlockingWork.timers.asyncAfter(
                    deadline: .now() + Double(seconds) + Double(attoseconds) / 1e18,
                    execute: timeoutTask
                )
                state.attach(
                    process: process,
                    pid: process.processIdentifier,
                    timeoutTask: timeoutTask,
                    continuation: continuation
                )
                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()

                let stdoutHandle = stdoutPipe.fileHandleForReading
                let stderrHandle = stderrPipe.fileHandleForReading
                BlockingWork.start {
                    let data = stdoutHandle.readDataToEndOfFile()
                    if !data.isEmpty { stdoutBuffer.append(data) }
                    readGroup.leave()
                }
                BlockingWork.start {
                    let data = stderrHandle.readDataToEndOfFile()
                    if !data.isEmpty { stderrBuffer.append(data) }
                    readGroup.leave()
                }
            }
        } onCancel: {
            state.cancel()
        }
    }

    private nonisolated final class PipeBuffer: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func append(_ chunk: Data) {
            lock.withLock { data.append(chunk) }
        }

        func snapshot() -> Data {
            lock.withLock { data }
        }
    }

    private nonisolated final class ProcessRunState: @unchecked Sendable {
        private let lock = NSLock()
        private weak var process: Process?
        private var pid: pid_t?
        private var timeoutTask: DispatchWorkItem?
        private var continuation: CheckedContinuation<Data, Error>?
        private var finished = false
        private var cancelled = false
        private var pendingOutcome: Result<Data, Error>?

        func attach(
            process: Process,
            pid: pid_t,
            timeoutTask: DispatchWorkItem,
            continuation: CheckedContinuation<Data, Error>
        ) {
            enum Action {
                case none
                case cancel(Process, pid_t, CheckedContinuation<Data, Error>, DispatchWorkItem)
                case resume(CheckedContinuation<Data, Error>, Result<Data, Error>)
            }
            let action: Action = lock.withLock {
                self.process = process
                self.pid = pid
                self.timeoutTask = timeoutTask
                if let pendingOutcome {
                    finished = true
                    self.pendingOutcome = nil
                    return .resume(continuation, pendingOutcome)
                }
                if cancelled {
                    finished = true
                    return .cancel(process, pid, continuation, timeoutTask)
                }
                self.continuation = continuation
                return .none
            }
            switch action {
            case .none:
                break
            case .cancel(let process, let pid, let cont, let timeout):
                timeout.cancel()
                Self.terminateProcessGroup(pid: pid, process: process)
                cont.resume(throwing: CancellationError())
            case .resume(let cont, let result):
                cont.resume(with: result)
            }
        }

        func cancelTimeout() {
            lock.withLock { timeoutTask }?.cancel()
        }

        func cancel() {
            let (targetProcess, targetPID, cont, timeout): (Process?, pid_t?, CheckedContinuation<Data, Error>?, DispatchWorkItem?) = lock.withLock {
                cancelled = true
                guard !finished, let cont = continuation else {
                    return (nil, nil, nil, timeoutTask)
                }
                finished = true
                continuation = nil
                return (process, pid, cont, timeoutTask)
            }
            timeout?.cancel()
            if let targetPID { Self.terminateProcessGroup(pid: targetPID, process: targetProcess) }
            cont?.resume(throwing: CancellationError())
        }

        func timeout() {
            let (targetProcess, targetPID, cont): (Process?, pid_t?, CheckedContinuation<Data, Error>?) = lock.withLock {
                guard !finished else { return (nil, nil, nil) }
                finished = true
                let active = continuation
                continuation = nil
                if active == nil { pendingOutcome = .failure(FetchError.timedOut) }
                return (process, pid, active)
            }
            if let targetPID { Self.terminateProcessGroup(pid: targetPID, process: targetProcess) }
            cont?.resume(throwing: FetchError.timedOut)
        }

        private static func terminateProcessGroup(pid: pid_t, process: Process?) {
            kill(-pid, SIGTERM)
            guard let process else { return }
            BlockingWork.timers.asyncAfter(deadline: .now() + 1.0) {
                if process.isRunning {
                    kill(-pid, SIGKILL)
                }
            }
        }

        func finish(data: Data) {
            let cont: CheckedContinuation<Data, Error>? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                let active = continuation
                continuation = nil
                if active == nil { pendingOutcome = .success(data) }
                return active
            }
            cont?.resume(returning: data)
        }

        func finish(error: Error) {
            let cont: CheckedContinuation<Data, Error>? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                let active = continuation
                continuation = nil
                if active == nil { pendingOutcome = .failure(error) }
                return active
            }
            cont?.resume(throwing: error)
        }
    }
}
