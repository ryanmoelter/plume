import Foundation
import Observation
import Synchronization

nonisolated enum RemoteReservationStatus: Equatable, Sendable {
    case active
    case ended
    /// The service couldn't be asked, so the reservation may still be running.
    case unknown(String)
}

nonisolated enum RemoteReleaseOutcome: Equatable, Sendable {
    case released
    /// The reservation may still be billed.
    case failed(String)
}

/// One Device Streaming reservation, from `create` to `remove`. Reservations are billed, so
/// `release()` always runs `disconnect` and `remove`, and nothing outlives the tab or the app.
@MainActor
@Observable
final class RemoteReservation {
    nonisolated static let createTimeout: Duration = .seconds(600)
    nonisolated static let commandTimeout: Duration = .seconds(30)
    /// How long a quit waits for releases. A `remove` still running after that finishes on its
    /// own, and the ledger sweep catches one that didn't.
    nonisolated static let terminationWait: TimeInterval = 10

    let projectID: String
    /// `codename/api`.
    let model: String?
    private(set) var reservationID: String?
    private(set) var expiresAt: Date?
    private(set) var serial: String?
    /// True from the start of a release, and false again if it fails.
    private(set) var isReleased = false
    /// Why the latest release failed, until the next one starts.
    private(set) var releaseFailure: String?

    /// Whether device leases already know it is over, so a retried release doesn't tell them again.
    @ObservationIgnored var hasReportedEnd = false

    @ObservationIgnored private let cli: AndroidCLIRunning
    @ObservationIgnored private let ledger: RemoteReservationLedger
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let listADB: @Sendable () async -> ADBListing
    /// Written from the create command's output as it arrives, so a release can find an id and
    /// an end time the main actor hasn't seen yet.
    @ObservationIgnored private let created = Mutex<(id: String, endsAt: Date?)?>(nil)
    @ObservationIgnored private var createRun: Task<AndroidCLIResult, Error>?
    @ObservationIgnored private var releaseTask: Task<Void, Never>?

    private nonisolated static let terminations = DispatchGroup()

    init(
        projectID: String,
        model: String?,
        reservationID: String? = nil,
        expiresAt: Date? = nil,
        cli: AndroidCLIRunning = AndroidCLI.shared,
        ledger: RemoteReservationLedger = .shared,
        now: @escaping () -> Date = Date.init,
        listADB: @escaping @Sendable () async -> ADBListing = ADBListing.live
    ) {
        self.projectID = projectID
        self.model = model
        self.reservationID = reservationID
        self.expiresAt = expiresAt
        self.cli = cli
        self.ledger = ledger
        self.now = now
        self.listADB = listADB
        created.withLock { $0 = reservationID.map { ($0, expiresAt) } }
    }

    private var projectArgument: String { "--project=\(projectID)" }

    /// Reserves `model` and waits until the reservation is active. The ledger records the id as
    /// soon as the tool prints it, before activation.
    func create() async throws {
        guard let model else { throw AndroidCLIError(message: "No device model was chosen.") }
        guard !isReleased else { throw CancellationError() }
        let cli = cli
        let arguments = ["device", "remote", "create", model, projectArgument]
        let lines = Mutex(LineSplitter())
        let startedAt = now()
        let run = Task.detached { [self] in
            do {
                return try await cli.run(arguments, timeout: Self.createTimeout) { text in
                    self.recordCreated(fromOutput: lines.withLock { $0.completeLines(appending: text) }, now: startedAt)
                }
            } catch {
                // A cancel kills the tool, so an unterminated last line is all it will ever print.
                recordCreated(fromOutput: [lines.withLock { $0.remainder }], isCutOff: true, now: startedAt)
                throw error
            }
        }
        createRun = run
        let result = try await withTaskCancellationHandler {
            try await run.value
        } onCancel: {
            run.cancel()
        }
        recordCreated(fromOutput: [result.output], now: startedAt)
        reservationID = knownReservationID
        if let endsAt = created.withLock({ $0?.endsAt }) { expiresAt = endsAt }
        guard result.succeeded, reservationID != nil else { throw AndroidCLIError(message: result.failureMessage) }
    }

    /// Attaches the device to adb and returns its serial. A connection left from an earlier
    /// `connect` makes the tool refuse. Its tunnel is reused while adb still sees the device;
    /// otherwise it is dropped and the connect tried once more.
    func connect() async throws -> String {
        guard let reservationID else { throw AndroidCLIError(message: "The reservation has no id.") }
        for attempt in 0..<2 {
            let result = try await cli.run(["device", "remote", "connect", reservationID, projectArgument], timeout: Self.commandTimeout)
            switch RemoteDeviceParsers.connectOutcome(result) {
            case .connected(let port):
                let serial = "localhost:\(port)"
                self.serial = serial
                return serial
            case .alreadyConnected(let port) where attempt == 0:
                let serial = "localhost:\(port)"
                if await listADB().devices.contains(where: { $0.serial == serial && $0.isReady }) {
                    self.serial = serial
                    return serial
                }
                _ = try await cli.run(["device", "remote", "disconnect", reservationID, projectArgument], timeout: Self.commandTimeout)
            case .alreadyConnected, .failed:
                throw AndroidCLIError(message: result.failureMessage)
            }
        }
        throw AndroidCLIError(message: "The device didn't connect.")
    }

    func status() async -> RemoteReservationStatus {
        guard let reservationID else { return .ended }
        let result: AndroidCLIResult
        do {
            result = try await cli.run(["device", "remote", "list", reservationID, projectArgument], timeout: Self.commandTimeout)
        } catch {
            return .unknown(error.localizedDescription)
        }
        guard result.succeeded else { return .unknown(result.failureMessage) }
        guard let row = RemoteDeviceParsers.reservations(result.stdout, now: now()).first(where: { $0.id == reservationID }) else {
            guard RemoteDeviceParsers.isReservationListing(result.stdout) else {
                EmulatorLog.error("listing \(reservationID) printed something unrecognized: \(result.output)")
                return .unknown("Device Streaming's reply wasn't recognized.")
            }
            return .ended
        }
        switch row.phase {
        case .ended:
            return .ended
        case .unknown:
            EmulatorLog.error("reservation \(reservationID) is in an unrecognized state: \(result.output)")
            return .unknown("Device Streaming reports the reservation as \(row.state).")
        case .active:
            if let expires = row.expiresAt { expiresAt = expires }
            return .active
        }
    }

    func extend(minutes: Int) async throws {
        guard let reservationID else { return }
        let result = try await cli.run(
            ["device", "remote", "extend", "--duration=\(minutes)", reservationID, projectArgument],
            timeout: Self.commandTimeout
        )
        guard result.succeeded else { throw AndroidCLIError(message: result.failureMessage) }
        expiresAt = RemoteDeviceParsers.extendedExpiry(result.output, now: now())
            ?? (expiresAt ?? now()).addingTimeInterval(TimeInterval(minutes * 60))
    }

    /// The id as soon as `create` printed it, which a release ends even before `create` returns.
    nonisolated var knownReservationID: String? { created.withLock { $0?.id } }

    /// Adds the id to the ledger the first time it is seen. A cut-off line's end time is dropped:
    /// without its "PM" it would read as already past.
    private nonisolated func recordCreated(fromOutput lines: [String], isCutOff: Bool = false, now: Date) {
        guard let parsed = lines.lazy.compactMap({ RemoteDeviceParsers.createdReservation($0, now: now) }).first else { return }
        let isNew = created.withLock { stored in
            guard stored == nil else { return false }
            stored = (parsed.id, isCutOff ? nil : parsed.endsAt)
            return true
        }
        if isNew { ledger.add(reservationID: parsed.id, projectID: projectID) }
    }

    /// Ends the reservation. Safe to call any number of times: a call joins a release that is
    /// running or done, and runs a failed one again. A create still running is stopped first, and
    /// its id released if it printed one.
    /// `concurrently` is for app termination; see `release(reservationID:…)`.
    @discardableResult
    func release(concurrently: Bool = false) -> Task<Void, Never> {
        if let releaseTask { return releaseTask }
        isReleased = true
        releaseFailure = nil
        serial = nil
        let createRun = createRun
        createRun?.cancel()
        let (cli, ledger, projectID) = (cli, ledger, projectID)
        let group = Self.terminations
        group.enter()
        let task = Task.detached { [self] in
            _ = await createRun?.result
            var outcome = RemoteReleaseOutcome.released
            if let id = knownReservationID {
                outcome = await Self.release(reservationID: id, projectID: projectID, cli: cli, ledger: ledger, concurrently: concurrently)
            }
            // Before the hop below, since a quit blocks the main actor until the group empties.
            group.leave()
            if case .failed(let message) = outcome { await releaseDidFail(message) }
        }
        releaseTask = task
        return task
    }

    private func releaseDidFail(_ message: String) {
        reservationID = knownReservationID
        releaseFailure = message
        // A cancelled create never set it.
        if expiresAt == nil { expiresAt = created.withLock { $0?.endsAt } }
        isReleased = false
        releaseTask = nil
    }

    /// Releases a reservation no session holds, counted in `awaitTerminations()`.
    nonisolated static func releaseForTermination(reservationID: String, projectID: String, cli: AndroidCLIRunning, ledger: RemoteReservationLedger) {
        terminations.enter()
        Task.detached {
            await release(reservationID: reservationID, projectID: projectID, cli: cli, ledger: ledger, concurrently: true)
            terminations.leave()
        }
    }

    /// Blocks until every release in flight finishes, or gives up. Only for app termination.
    nonisolated static func awaitTerminations() {
        _ = terminations.wait(timeout: .now() + terminationWait)
    }

    /// Disconnects, then removes. "Not connected" and "already ended" count as done. The ledger
    /// forgets the reservation only once it is released. `concurrently` runs both at once, so a
    /// quit's bounded wait always reaches `remove`, the call that stops billing.
    @discardableResult
    nonisolated static func release(
        reservationID: String,
        projectID: String,
        cli: AndroidCLIRunning,
        ledger: RemoteReservationLedger,
        concurrently: Bool = false
    ) async -> RemoteReleaseOutcome {
        let project = "--project=\(projectID)"
        let disconnectArguments = ["device", "remote", "disconnect", reservationID, project]
        let removeArguments = ["device", "remote", "remove", reservationID, project]
        do {
            let disconnect: AndroidCLIResult
            let remove: AndroidCLIResult
            if concurrently {
                async let disconnecting = cli.run(disconnectArguments, timeout: commandTimeout)
                async let removing = cli.run(removeArguments, timeout: commandTimeout)
                (disconnect, remove) = try await (disconnecting, removing)
            } else {
                disconnect = try await cli.run(disconnectArguments, timeout: commandTimeout)
                remove = try await cli.run(removeArguments, timeout: commandTimeout)
            }
            if !disconnect.succeeded, !RemoteDeviceParsers.saysNotConnected(disconnect.output) {
                EmulatorLog.error("disconnecting \(reservationID) failed: \(disconnect.failureMessage)")
            }
            guard remove.succeeded || RemoteDeviceParsers.saysAlreadyEnded(remove.output) else {
                EmulatorLog.error("removing \(reservationID) failed: \(remove.failureMessage)")
                return .failed(remove.failureMessage)
            }
            ledger.remove(reservationID: reservationID)
            EmulatorLog.info("released reservation \(reservationID)")
            return .released
        } catch {
            EmulatorLog.error("releasing \(reservationID) failed: \(error.localizedDescription)")
            return .failed(error.localizedDescription)
        }
    }
}

/// Collects streamed text and hands back only the lines it completed, so a scan never sees half an id.
nonisolated struct LineSplitter {
    /// The unterminated text after the last complete line.
    private(set) var remainder = ""

    mutating func completeLines(appending text: String) -> [String] {
        remainder += text
        guard let lastBreak = remainder.lastIndex(where: \.isNewline) else { return [] }
        let complete = remainder[..<lastBreak]
        remainder = String(remainder[remainder.index(after: lastBreak)...])
        return complete.split(whereSeparator: \.isNewline).map(String.init)
    }
}
