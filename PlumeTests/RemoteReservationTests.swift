import CoreGraphics
import Foundation
import ScrcpyControl
import Synchronization
import Testing

@testable import Plume

/// Answers `android` commands from a table keyed by verb (`create`, `connect`, `list`, …), and
/// records every call. A verb with a queue answers from it in order, then repeats its last answer.
nonisolated final class FakeAndroidCLI: AndroidCLIRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    private var _answers: [String: [AndroidCLIResult]] = [:]
    private var _finished: [String] = []
    private var held: Set<String> = []
    private var awaited: [String: String] = [:]

    var calls: [[String]] { lock.withLock { _calls } }
    /// Verbs in the order their calls returned.
    var finished: [String] { lock.withLock { _finished } }
    /// The verb of each `device remote` call, in order.
    var verbs: [String] { calls.compactMap { $0.count > 2 && $0[0] == "device" ? $0[2] : nil } }

    func answer(_ verb: String, _ results: AndroidCLIResult...) {
        lock.withLock { _answers[verb] = results }
    }

    /// `verb` prints its answer's stdout, then runs until cancelled or resumed, like a `create`
    /// still waiting.
    func hold(_ verb: String) {
        lock.withLock { _ = held.insert(verb) }
    }

    func resume(_ verb: String) {
        lock.withLock { _ = held.remove(verb) }
    }

    /// `verb` waits up to a second for `other` to return before it answers.
    func make(_ verb: String, await other: String) {
        lock.withLock { awaited[verb] = other }
    }

    func run(_ arguments: [String], timeout: Duration, onOutput: (@Sendable (String) -> Void)?) async throws -> AndroidCLIResult {
        let verb = arguments.count > 2 && arguments[0] == "device" ? arguments[2] : arguments.joined(separator: " ")
        let result = lock.withLock { () -> AndroidCLIResult in
            _calls.append(arguments)
            guard var queue = _answers[verb], let first = queue.first else {
                return AndroidCLIResult(status: 0, stdout: "", stderr: "")
            }
            if queue.count > 1 {
                queue.removeFirst()
                _answers[verb] = queue
            }
            return first
        }
        if !result.stdout.isEmpty { onOutput?(result.stdout) }
        while lock.withLock({ held.contains(verb) }) { try await Task.sleep(for: .milliseconds(5)) }
        if let other = lock.withLock({ awaited[verb] }) {
            for _ in 0..<200 where !finished.contains(other) { try? await Task.sleep(for: .milliseconds(5)) }
        }
        lock.withLock { _finished.append(verb) }
        return result
    }
}

private func ok(_ stdout: String) -> AndroidCLIResult {
    AndroidCLIResult(status: 0, stdout: stdout, stderr: "")
}

private func failure(_ stderr: String) -> AndroidCLIResult {
    AndroidCLIResult(status: 1, stdout: "", stderr: stderr)
}

private let now: Date = Calendar.current.date(from: DateComponents(year: 2026, month: 10, day: 28, hour: 22, minute: 36))!

private func at(_ hour: Int, _ minute: Int) -> Date {
    Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: now)!
}

private let created = ok("""
New reservation created with id r1. Reservation ends at 10:51\u{202F}PM
Waiting for reservation to activate...
Reservation is ACTIVE

""")
private let connected = ok("Starting connection in background...\nDevice connected on port 59095\nConnection process started in background.\n")
private let activeRow = ok("""
Reservation  State   Expires   Manufacturer  Model    Codename  API Level
r1           ACTIVE  10:52\u{202F}PM  Google        Pixel 6  oriole    31

""")
private let finishedRow = ok("""
Reservation  State     Expires   Manufacturer  Model    Codename  API Level
r1           FINISHED  10:39\u{202F}PM  Google        Pixel 6  oriole    31

""")

/// The old tunnel's device is offline, so a refused connect has to start over.
private let offlineADB: @Sendable () async -> ADBListing = {
    ADBListing(adbURL: nil, devices: [PhysicalDevice(serial: "localhost:59050", state: .offline, model: nil)])
}

private func makeLedger() -> RemoteReservationLedger {
    RemoteReservationLedger(fileURL: FileManager.default.temporaryDirectory
        .appendingPathComponent("remote-reservations-\(UUID().uuidString).json"))
}

@MainActor
private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
    for _ in 0..<10_000 {
        if condition() { return }
        await Task.yield()
    }
    Issue.record("Timed out waiting for a condition", sourceLocation: sourceLocation)
}

/// For work on detached tasks, which yielding the main actor doesn't advance.
@MainActor
private func waitUntilSoon(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
    for _ in 0..<2000 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("Timed out waiting for a condition", sourceLocation: sourceLocation)
}

/// Covers a reservation's lifecycle against a fake `android` tool: the ledger records an id as
/// soon as it's printed and forgets it only once `remove` succeeds. A tab's release disconnects
/// before it removes; a quit's runs both at once, and a launch releases every entry.
@MainActor
struct RemoteReservationTests {
    @Test func createRecordsTheReservationInTheLedger() async throws {
        let cli = FakeAndroidCLI()
        cli.answer("create", created)
        let ledger = makeLedger()
        let reservation = RemoteReservation(projectID: "p", model: "oriole/31", cli: cli, ledger: ledger, now: { now })

        try await reservation.create()

        #expect(reservation.reservationID == "r1")
        #expect(reservation.expiresAt == at(22, 51))
        #expect(ledger.entries == [.init(reservationID: "r1", projectID: "p")])
        #expect(cli.calls.first == ["device", "remote", "create", "oriole/31", "--project=p"])
    }

    @Test func aCreateThatFailsAfterPrintingAnIDStillLeavesItInTheLedger() async {
        let cli = FakeAndroidCLI()
        cli.answer("create", AndroidCLIResult(status: 1, stdout: "New reservation created with id r1. Reservation ends at 10:51 PM\n", stderr: "Error: timed out"))
        let ledger = makeLedger()
        let reservation = RemoteReservation(projectID: "p", model: "oriole/31", cli: cli, ledger: ledger, now: { now })

        await #expect(throws: AndroidCLIError.self) { try await reservation.create() }
        #expect(ledger.entries.map(\.reservationID) == ["r1"])
    }

    @Test func releasingDuringCreateRemovesAnIDPrintedWithoutANewline() async {
        let cli = FakeAndroidCLI()
        cli.answer("create", ok("New reservation created with id r1. Reservation ends at 10:51\u{202F}PM"))
        cli.hold("create")
        let ledger = makeLedger()
        let reservation = RemoteReservation(projectID: "p", model: "oriole/31", cli: cli, ledger: ledger, now: { now })
        let creating = Task { try await reservation.create() }
        await waitUntilSoon { !cli.calls.isEmpty }

        await reservation.release().value
        _ = await creating.result

        #expect(cli.calls.last == ["device", "remote", "remove", "r1", "--project=p"])
        #expect(ledger.entries.isEmpty)
    }

    @Test func releaseDisconnectsThenRemovesAndForgetsTheLedgerEntry() async throws {
        let cli = FakeAndroidCLI()
        cli.answer("create", created)
        let ledger = makeLedger()
        let reservation = RemoteReservation(projectID: "p", model: "oriole/31", cli: cli, ledger: ledger, now: { now })
        try await reservation.create()

        await reservation.release().value

        #expect(cli.verbs == ["create", "disconnect", "remove"])
        #expect(cli.calls.last == ["device", "remote", "remove", "r1", "--project=p"])
        #expect(ledger.entries.isEmpty)
        #expect(reservation.isReleased)
    }

    @Test func releaseRunsOnceHoweverOftenItIsCalled() async {
        let cli = FakeAndroidCLI()
        let reservation = RemoteReservation(projectID: "p", model: nil, reservationID: "r1", cli: cli, ledger: makeLedger())

        let first = reservation.release()
        let second = reservation.release()
        await first.value
        await second.value

        #expect(cli.verbs == ["disconnect", "remove"])
    }

    @Test func aFailedReleaseRunsAgainWhenCalledAgain() async {
        let cli = FakeAndroidCLI()
        cli.answer("remove", failure("Error: timed out\n"), ok(""))
        let ledger = makeLedger()
        ledger.add(reservationID: "r1", projectID: "p")
        let reservation = RemoteReservation(projectID: "p", model: nil, reservationID: "r1", cli: cli, ledger: ledger)

        await reservation.release().value
        #expect(!reservation.isReleased)
        #expect(ledger.entries.map(\.reservationID) == ["r1"])

        await reservation.release().value
        #expect(cli.verbs == ["disconnect", "remove", "disconnect", "remove"])
        #expect(reservation.isReleased)
        #expect(ledger.entries.isEmpty)
    }

    @Test func releaseToleratesAReservationThatAlreadyEnded() async {
        let cli = FakeAndroidCLI()
        cli.answer("disconnect", failure("No active connection found for reservation r1 in project p\n"))
        cli.answer("remove", failure("Reservation r1 has already ended.\n"))
        let ledger = makeLedger()
        ledger.add(reservationID: "r1", projectID: "p")

        let released = await RemoteReservation.release(reservationID: "r1", projectID: "p", cli: cli, ledger: ledger)

        #expect(released == .released)
        #expect(ledger.entries.isEmpty)
    }

    @Test func aFailedRemoveKeepsTheLedgerEntry() async {
        let cli = FakeAndroidCLI()
        cli.answer("remove", failure("Error: Failed to obtain auth token: HTTP connect timed out\n"))
        let ledger = makeLedger()
        ledger.add(reservationID: "r1", projectID: "p")

        let released = await RemoteReservation.release(reservationID: "r1", projectID: "p", cli: cli, ledger: ledger)

        #expect(released == .failed("Error: Failed to obtain auth token: HTTP connect timed out"))
        #expect(ledger.entries.map(\.reservationID) == ["r1"])
    }

    @Test func connectReturnsTheLocalhostSerial() async throws {
        let cli = FakeAndroidCLI()
        cli.answer("connect", connected)
        let reservation = RemoteReservation(projectID: "p", model: nil, reservationID: "r1", cli: cli, ledger: makeLedger())

        #expect(try await reservation.connect() == "localhost:59095")
        #expect(reservation.serial == "localhost:59095")
    }

    @Test func aConnectionAdbStillSeesIsReused() async throws {
        let cli = FakeAndroidCLI()
        cli.answer("connect", failure("Reservation r1 is already connected on port 59050.\n"))
        let listing = ADBListing(adbURL: nil, devices: [PhysicalDevice(serial: "localhost:59050", state: .ready, model: "Pixel_6")])
        let reservation = RemoteReservation(
            projectID: "p", model: nil, reservationID: "r1", cli: cli, ledger: makeLedger(), listADB: { listing }
        )

        #expect(try await reservation.connect() == "localhost:59050")
        #expect(reservation.serial == "localhost:59050")
        #expect(cli.verbs == ["connect"])
    }

    @Test func aStaleConnectionIsDroppedAndTheConnectRetriedOnce() async throws {
        let cli = FakeAndroidCLI()
        cli.answer("connect", failure("Reservation r1 is already connected on port 59050.\n"), connected)
        let reservation = RemoteReservation(
            projectID: "p", model: nil, reservationID: "r1", cli: cli, ledger: makeLedger(), listADB: offlineADB
        )

        #expect(try await reservation.connect() == "localhost:59095")
        #expect(cli.verbs == ["connect", "disconnect", "connect"])
    }

    @Test func aConnectThatStaysStaleFails() async {
        let cli = FakeAndroidCLI()
        cli.answer("connect", failure("Reservation r1 is already connected on port 59050.\n"))
        let reservation = RemoteReservation(
            projectID: "p", model: nil, reservationID: "r1", cli: cli, ledger: makeLedger(), listADB: offlineADB
        )

        await #expect(throws: AndroidCLIError.self) { try await reservation.connect() }
        #expect(cli.verbs == ["connect", "disconnect", "connect"])
    }

    @Test func extendMovesTheExpiry() async throws {
        let cli = FakeAndroidCLI()
        cli.answer("extend", ok("Reservation extended. New expire time: 11:06\u{202F}PM\n"))
        let reservation = RemoteReservation(
            projectID: "p", model: nil, reservationID: "r1", expiresAt: at(22, 51), cli: cli, ledger: makeLedger(), now: { now }
        )

        try await reservation.extend(minutes: 15)

        #expect(reservation.expiresAt == at(23, 6))
        #expect(cli.calls.last == ["device", "remote", "extend", "--duration=15", "r1", "--project=p"])
    }

    @Test func statusReadsTheListRow() async {
        let cli = FakeAndroidCLI()
        cli.answer("list", activeRow, finishedRow)
        let reservation = RemoteReservation(projectID: "p", model: nil, reservationID: "r1", cli: cli, ledger: makeLedger(), now: { now })

        #expect(await reservation.status() == .active)
        #expect(reservation.expiresAt == at(22, 52))
        #expect(await reservation.status() == .ended)
    }

    @Test func statusCallsAMissingRowEndedOnlyInARecognizedListing() async {
        let cli = FakeAndroidCLI()
        cli.answer(
            "list",
            ok("Reservation  State  Expires  Manufacturer  Model  Codename  API Level\n"),
            ok("There are no active reservations.\n"),
            ok("Something new the tool prints\n")
        )
        let reservation = RemoteReservation(projectID: "p", model: nil, reservationID: "r1", cli: cli, ledger: makeLedger(), now: { now })

        #expect(await reservation.status() == .ended)
        #expect(await reservation.status() == .ended)
        #expect(await reservation.status() == .unknown("Device Streaming's reply wasn't recognized."))
    }

    @Test func statusKeepsTheTabForAnUnrecognizedState() async {
        let cli = FakeAndroidCLI()
        cli.answer("list", ok("Reservation  State   Expires  Manufacturer  Model    Codename  API Level\nr1           PAUSED  10:52\u{202F}PM  Google        Pixel 6  oriole    31\n"))
        let reservation = RemoteReservation(projectID: "p", model: nil, reservationID: "r1", cli: cli, ledger: makeLedger(), now: { now })

        #expect(await reservation.status() == .unknown("Device Streaming reports the reservation as PAUSED."))
    }

    @Test func statusIsUnknownWhenTheServiceCantBeReached() async {
        let cli = FakeAndroidCLI()
        cli.answer("list", failure("Error: Failed to obtain auth token: HTTP connect timed out\n"))
        let reservation = RemoteReservation(projectID: "p", model: nil, reservationID: "r1", cli: cli, ledger: makeLedger())

        #expect(await reservation.status() == .unknown("Error: Failed to obtain auth token: HTTP connect timed out"))
    }

    @Test func theLaunchSweepReleasesEveryEntry() async {
        let cli = FakeAndroidCLI()
        let ledger = makeLedger()
        ledger.add(reservationID: "a", projectID: "p")
        ledger.add(reservationID: "b", projectID: "q")

        await ledger.sweep(cli: cli)

        #expect(ledger.entries.isEmpty)
        #expect(cli.calls.map { $0.prefix(4) } == [
            ["device", "remote", "disconnect", "a"], ["device", "remote", "remove", "a"],
            ["device", "remote", "disconnect", "b"], ["device", "remote", "remove", "b"],
        ])
    }

    @Test func aTerminationReleaseRemovesWithoutWaitingForTheDisconnect() async {
        let cli = FakeAndroidCLI()
        cli.make("disconnect", await: "remove")
        let ledger = makeLedger()
        ledger.add(reservationID: "r1", projectID: "p")

        let released = await RemoteReservation.release(reservationID: "r1", projectID: "p", cli: cli, ledger: ledger, concurrently: true)

        #expect(released == .released)
        #expect(cli.finished == ["remove", "disconnect"])
        #expect(ledger.entries.isEmpty)
    }

    /// Holds the main actor from the release until the wait returns, as a quit does. A busy thread
    /// pool or another test's release can outlast a short hold and prove nothing, so it tries again.
    @Test func quittingTriesAFailingReleaseOnceWithoutTheMainActor() async {
        var finishedWithoutMainActor = false
        for _ in 0..<50 where !finishedWithoutMainActor {
            let cli = FakeAndroidCLI()
            cli.answer("remove", failure("Error: timed out\n"))
            let ledger = makeLedger()
            ledger.add(reservationID: "r1", projectID: "p")
            let reservation = RemoteReservation(projectID: "p", model: nil, reservationID: "r1", cli: cli, ledger: ledger)

            let release = reservation.release(concurrently: true)
            finishedWithoutMainActor = terminationsFinishWhileBlocking(for: .milliseconds(100))
            await release.value

            #expect(reservation.releaseFailure == "Error: timed out")
            #expect(cli.verbs.sorted() == ["disconnect", "remove"])
            #expect(ledger.entries.map(\.reservationID) == ["r1"])
            if !finishedWithoutMainActor { try? await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(finishedWithoutMainActor)
    }

    /// Waits on a thread of its own, so that `awaitTerminations` can outlast the hold.
    private func terminationsFinishWhileBlocking(for hold: DispatchTimeInterval) -> Bool {
        let finished = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            RemoteReservation.awaitTerminations()
            finished.signal()
        }
        return finished.wait(timeout: .now() + hold) == .success
    }

    @Test func quittingReleasesReservationsNoSessionHolds() async {
        let cli = FakeAndroidCLI()
        let ledger = makeLedger()
        ledger.add(reservationID: "unmounted", projectID: "p")

        DeviceSessionManager().terminateAll(ledger: ledger, cli: cli)
        await waitUntilSoon { ledger.entries.isEmpty }

        #expect(ledger.entries.isEmpty)
        #expect(Set(cli.verbs) == ["disconnect", "remove"])
    }
}

/// Reservations are billed, so a ledger that can't be decoded is kept for a person to read, never overwritten.
struct RemoteReservationLedgerTests {
    private let folder = FileManager.default.temporaryDirectory.appending(path: "ledger-\(UUID().uuidString)")
    private let ledger: RemoteReservationLedger

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        ledger = RemoteReservationLedger(fileURL: folder.appending(path: "remote-reservations.json"))
    }

    private func corrupt(_ text: String) throws {
        try Data(text.utf8).write(to: ledger.fileURL)
    }

    private func backups() throws -> [String] {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "bak" }
            .map { try String(contentsOf: $0, encoding: .utf8) }
            .sorted()
    }

    @Test func aMissingFileIsAnEmptyLedger() throws {
        #expect(ledger.entries.isEmpty)
        ledger.add(reservationID: "new", projectID: "p")

        #expect(ledger.entries.map(\.reservationID) == ["new"])
        #expect(try backups().isEmpty)
    }

    @Test func addingToACorruptLedgerKeepsItsBytesAndRecordsTheNewEntry() throws {
        try corrupt("{garbage")

        ledger.add(reservationID: "new", projectID: "p")

        #expect(try backups() == ["{garbage"])
        #expect(ledger.entries == [.init(reservationID: "new", projectID: "p")])
    }

    @Test func aSecondCorruptionKeepsTheFirstBackup() throws {
        try corrupt("{first")
        ledger.add(reservationID: "a", projectID: "p")
        try corrupt("{second")
        ledger.add(reservationID: "b", projectID: "p")

        #expect(try backups() == ["{first", "{second"])
        #expect(ledger.entries.map(\.reservationID) == ["a", "b"])
    }

    @Test func sweepingACorruptLedgerSetsItAside() async throws {
        try corrupt("{garbage")
        let cli = FakeAndroidCLI()

        await ledger.sweep(cli: cli)

        #expect(cli.calls.isEmpty)
        #expect(try backups() == ["{garbage"])
    }

    @Test func aLedgerThatCantBeReadIsLeftInPlace() throws {
        let original = #"[{"reservationID":"old","projectID":"p"}]"#
        try corrupt(original)
        try setPermissions(0)

        ledger.add(reservationID: "new", projectID: "p")
        #expect(ledger.entries.map(\.reservationID) == ["new"])

        try setPermissions(0o600)
        #expect(try String(contentsOf: ledger.fileURL, encoding: .utf8) == original)
        #expect(try backups().isEmpty)
        #expect(ledger.entries.map(\.reservationID) == ["old", "new"])
    }

    @Test func aCorruptionKeepsWhatThisRunReserved() throws {
        ledger.add(reservationID: "r1", projectID: "p")
        try corrupt("{garbage")
        ledger.add(reservationID: "r2", projectID: "p")

        #expect(ledger.entries.map(\.reservationID) == ["r1", "r2"])
        #expect(RemoteReservationLedger(fileURL: ledger.fileURL).entries.map(\.reservationID) == ["r1", "r2"])
    }

    /// Reading is enough to save them, so a crash straight after still leaves them for the next launch.
    @Test func readingACorruptLedgerSavesWhatThisRunReserved() throws {
        ledger.add(reservationID: "r1", projectID: "p")
        try corrupt("{garbage")

        #expect(ledger.entries.map(\.reservationID) == ["r1"])
        #expect(RemoteReservationLedger(fileURL: ledger.fileURL).entries.map(\.reservationID) == ["r1"])
    }

    @Test func aReleasedEntryNeverComesBackFromMemory() async throws {
        ledger.add(reservationID: "r1", projectID: "p")
        ledger.add(reservationID: "r2", projectID: "p")
        await ledger.sweep(cli: FakeAndroidCLI())
        try corrupt("{garbage")
        ledger.add(reservationID: "r3", projectID: "p")
        #expect(ledger.entries.map(\.reservationID) == ["r3"])

        try setPermissions(0)
        ledger.remove(reservationID: "r3")
        #expect(ledger.entries.isEmpty)
        try setPermissions(0o600)
    }

    private func setPermissions(_ mode: Int) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: ledger.fileURL.path)
    }
}

/// A remote device tab: its reservation's lifecycle drives the session, closing or quitting
/// releases it, and a tab from an earlier run never reconnects.
@MainActor
struct RemoteDeviceSessionTests {
    private let cli = FakeAndroidCLI()
    private let fake = FakeConnection()
    private let ledger = makeLedger()
    private let idleSleeper = ManualSleeper()
    private let reservationSleeper = ManualSleeper()
    private let recorded = SessionRecorder()
    private let clock = ManualClock()

    private func makeSession(target: DeviceTarget? = nil, details: RemoteDeviceDetails? = nil) -> DeviceSession {
        let adb = ListingBox(ADBListing(adbURL: URL(fileURLWithPath: "/sdk/platform-tools/adb"), devices: []))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("remote-session-\(UUID().uuidString)")
        let (fake, idleSleeper, reservationSleeper, recorded, clock) = (fake, idleSleeper, reservationSleeper, recorded, clock)
        return DeviceSession(
            tabID: UUID(), target: target, displayName: "Pixel 6", remoteDetails: details,
            discovery: EmulatorDiscovery(directories: [directory]),
            physicalDiscovery: PhysicalDeviceDiscovery { adb.list() },
            makeConnection: { device in
                if case .physical(let serial, _, let limits) = device {
                    recorded.resolved.withLock { $0.append("\(serial) \(limits == .remoteDevice)") }
                }
                return fake
            },
            idleSleep: { await idleSleeper.sleep($0) },
            remoteCLI: cli,
            ledger: ledger,
            reservationSleep: { duration in
                recorded.reservationSleeps.withLock { $0.append(duration) }
                await reservationSleeper.sleep(duration)
            },
            now: { clock.now },
            recordReservation: { model in recorded.recents.withLock { $0.append(model) } }
        )
    }

    private let pixel6 = RemoteDeviceModel(manufacturer: "Google", name: "Pixel 6", codename: "oriole", api: 31)

    private func reservedSession(created createdAnswer: AndroidCLIResult = created) async -> DeviceSession {
        cli.answer("create", createdAnswer)
        cli.answer("connect", connected)
        let session = makeSession()
        session.reserve(pixel6, projectID: "p")
        await waitUntil { session.state == .connected }
        return session
    }

    @Test func reservingConnectsWithRemoteVideoLimitsAndPersistsTheReservation() async {
        cli.answer("create", created)
        cli.answer("connect", connected)
        let session = makeSession()
        var targets: [DeviceTarget?] = []
        var details: [RemoteDeviceDetails?] = []
        session.onDeviceChange = { target, _ in targets.append(target) }
        session.onRemoteDetailsChange = { details.append($0) }

        session.reserve(pixel6, projectID: "p")
        #expect(session.state == .reserving)
        await waitUntil { session.state == .connected }

        #expect(session.state == .connected)
        #expect(session.isRemote)
        #expect(session.isPhysical)
        #expect(recorded.resolved.withLock { $0 } == ["localhost:59095 true"])
        #expect(targets == [.remote(reservationID: "r1")])
        #expect(details.last == RemoteDeviceDetails(projectID: "p", model: "oriole/31", expiresAt: at(22, 51)))
        #expect(session.remoteSerial == "localhost:59095")
        #expect(ledger.entries.map(\.reservationID) == ["r1"])
        #expect(recorded.recents.withLock { $0 } == ["oriole/31"])
    }

    @Test func aFailedReservationOffersToReserveAgain() async {
        cli.answer("create", failure("Error: Failed to obtain auth token: HTTP connect timed out\n"))
        let session = makeSession()

        session.reserve(pixel6, projectID: "p")
        await waitUntil { if case .reservationFailed = session.state { true } else { false } }

        #expect(session.state == .reservationFailed("Error: Failed to obtain auth token: HTTP connect timed out"))
        #expect(session.remoteDetails?.model == "oriole/31")
        #expect(!session.hasLiveReservation)
        #expect(recorded.recents.withLock { $0.isEmpty })
    }

    @Test func aTabFromAnEarlierRunOffersToReserveAgainWithoutAskingTheService() async {
        let session = makeSession(target: .remote(reservationID: "r1"), details: RemoteDeviceDetails(projectID: "p", model: "oriole/31"))
        #expect(session.state == .reservationEnded)

        session.start()
        await waitUntil { session.state == .reservationEnded }

        #expect(session.state == .reservationEnded)
        #expect(session.reservation == nil)
        #expect(session.remoteDetails?.model == "oriole/31")
        #expect(cli.calls.isEmpty)
        #expect(fake.connectCount == 0)
    }

    @Test func closingReleasesTheReservationOnce() async {
        let session = await reservedSession()

        session.close()
        session.close()
        await waitUntilSoon { ledger.entries.isEmpty }

        #expect(cli.verbs == ["create", "connect", "disconnect", "remove"])
    }

    @Test func terminatingReleasesTheReservationOnce() async {
        let session = await reservedSession()

        session.terminate()
        session.terminate()
        await waitUntilSoon { ledger.entries.isEmpty && cli.finished.contains("disconnect") }

        #expect(cli.verbs.prefix(2) == ["create", "connect"])
        #expect(cli.verbs.dropFirst(2).sorted() == ["disconnect", "remove"])
    }

    @Test func quittingRetriesAReleaseThatFailed() async {
        let session = await reservedSession()
        cli.answer("remove", failure("Error: timed out\n"), ok(""))
        session.endReservation()
        await session.releaseFollowUp?.value

        #expect(ledger.entries.map(\.reservationID) == ["r1"])
        let manager = DeviceSessionManager()
        manager.register(session)
        manager.terminateAll(ledger: ledger, cli: cli)
        await waitUntilSoon { ledger.entries.isEmpty }

        #expect(cli.verbs.filter { $0 == "remove" }.count == 2)
        #expect(ledger.entries.isEmpty)
    }

    @Test func theMonitorEndsTheTabWhenTheServiceSaysTheReservationEnded() async {
        cli.answer("list", finishedRow)
        let session = await reservedSession()
        await waitUntil { reservationSleeper.pending == 1 }

        reservationSleeper.fire()
        await waitUntil { session.state == .reservationEnded }

        #expect(session.state == .reservationEnded)
        #expect(session.reservation?.isReleased == true)
    }

    @Test func theMonitorReattachesWhenAnUnansweredStatusTurnsOutActive() async {
        let session = await reservedSession()
        cli.answer("list", failure("Error: HTTP connect timed out\n"), activeRow)
        session.locate()
        await waitUntil { if case .reservationFailed = session.state { true } else { false } }
        #expect(session.hasLiveReservation)
        await waitUntil { reservationSleeper.pending == 1 }

        reservationSleeper.fire()
        await waitUntil { session.state == .suspended }

        #expect(session.state == .suspended)
        #expect(cli.verbs.filter { $0 == "connect" }.count == 2)
    }

    @Test func theMonitorShowsItIsReconnecting() async {
        let session = await reservedSession()
        cli.answer("list", failure("Error: HTTP connect timed out\n"), activeRow)
        session.locate()
        await waitUntil { if case .reservationFailed = session.state { true } else { false } }
        await waitUntil { reservationSleeper.pending == 1 }
        cli.hold("connect")

        reservationSleeper.fire()
        await waitUntil { session.state == .locating }

        #expect(session.state == .locating)
        session.close()
    }

    @Test func theMonitorPollsNoFasterThanItsFloorPastTheExpiry() async {
        // Expired six minutes before `now`, so the time until expiry is negative.
        let expired = ok("New reservation created with id r1. Reservation ends at 10:30\u{202F}PM\n")
        let session = await reservedSession(created: expired)
        await waitUntil { reservationSleeper.pending == 1 }

        #expect(session.reservation?.expiresAt == at(22, 30))
        #expect(recorded.reservationSleeps.withLock { $0 } == [.seconds(DeviceSession.reservationMinimumPoll)])
    }

    @Test func aRemoteTabLingersLikeAPhysicalOne() async {
        let session = await reservedSession()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        session.addSink(sink)
        await waitUntil { session.isStreaming }

        session.removeSink(sink)
        await waitUntil { idleSleeper.pending == 1 }
        #expect(session.state == .connected)

        idleSleeper.fire()
        await waitUntil { session.state == .suspended }
        #expect(session.state == .suspended)
        #expect(session.reservation?.isReleased == false)
    }

    @Test func pausingStreamingKeepsTheReservation() async {
        let session = await reservedSession()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        session.addSink(sink)
        await waitUntil { session.isStreaming }

        session.pauseStreaming()
        #expect(session.state == .streamingPaused)
        #expect(session.reservation?.isReleased == false)
        #expect(session.hasLiveReservation)
    }

    @Test func endingTheReservationReleasesItAndKeepsTheDevice() async {
        let session = await reservedSession()

        var reported: [DeviceTarget?] = []
        session.onDeviceChange = { target, _ in reported.append(target) }
        session.endReservation()
        #expect(session.state == .endingReservation)
        #expect(!session.canEndReservation)
        #expect(reported.isEmpty)
        await session.releaseFollowUp?.value

        #expect(session.state == .needsDevice)
        #expect(session.target == nil)
        #expect(session.reservation == nil)
        #expect(session.endedReservationName == nil)
        #expect(session.releaseAnnouncement == nil)
        #expect(reported.count == 1 && reported[0] == nil)
        #expect(cli.verbs == ["create", "connect", "disconnect", "remove"])
    }

    @Test func aFailedEndShowsWhyAndCanBeRetried() async {
        let session = await reservedSession()
        cli.answer("remove", failure("Error: timed out\n"), ok(""))
        var targets: [DeviceTarget?] = []
        session.onDeviceChange = { target, _ in targets.append(target) }

        session.endReservation()
        await session.releaseFollowUp?.value
        #expect(session.state == .releaseFailed("Error: timed out"))
        #expect(session.canEndReservation)
        #expect(session.target == .remote(reservationID: "r1"))
        #expect(session.releaseFailures.isEmpty)
        #expect(session.releaseAnnouncement?.text.hasPrefix("Couldn't end the reservation for Pixel 6.") == true)
        #expect(targets.isEmpty)

        session.endReservation()
        #expect(session.state == .endingReservation)
        await session.releaseFollowUp?.value
        #expect(ledger.entries.isEmpty)
        #expect(cli.verbs.filter { $0 == "remove" }.count == 2)
        #expect(session.state == .needsDevice)
        #expect(!session.canEndReservation)
        #expect(session.endedReservationName == "Pixel 6")
        #expect(session.releaseAnnouncement?.text == "Reservation for Pixel 6 ended.")

        session.reserve(pixel6, projectID: "p")
        #expect(session.endedReservationName == nil)
        session.close()
    }

    /// Coming back would cancel a pairing sheet or a VM claim the picker started.
    @Test func aFailedEndNeverTakesThePickerBack() async throws {
        let session = await reservedSession()
        cli.answer("remove", failure("Error: timed out\n"))
        session.endReservation()
        session.changeDevice()
        #expect(session.state == .needsDevice)
        await session.releaseFollowUp?.value

        #expect(session.state == .needsDevice)
        #expect(session.target == nil)
        let failure = try #require(session.releaseFailures.first)
        #expect(session.releaseFailures.count == 1)
        #expect(failure.name == "Pixel 6")
        #expect(failure.message == "Couldn't end the reservation for Pixel 6. You may still be charged until it ends by itself at "
            + at(22, 51).formatted(date: .omitted, time: .shortened) + ".")
        #expect(session.releaseAnnouncement?.text == failure.message)
        #expect(cli.verbs.filter { $0 == "remove" }.count == 1)
    }

    @Test func changingDeviceAfterAFailedEndTriesAgain() async {
        let session = await reservedSession()
        cli.answer("remove", failure("Error: timed out\n"), ok(""))
        session.endReservation()
        await session.releaseFollowUp?.value

        session.changeDevice()
        #expect(session.state == .needsDevice)
        await session.releaseFollowUp?.value

        #expect(ledger.entries.isEmpty)
        #expect(session.releaseFailures.isEmpty)
        #expect(session.endedReservationName == "Pixel 6")
    }

    @Test func aNoticeStaysOneEntryUntilARetrySucceeds() async throws {
        let session = await reservedSession()
        cli.answer("remove", failure("Error: timed out\n"), failure("Error: offline\n"), ok(""))
        session.endReservation()
        session.changeDevice()
        await session.releaseFollowUp?.value
        let notice = try #require(session.releaseFailures.first)
        session.releaseAnnouncement = nil

        session.retryRelease(notice)
        #expect(notice.isEnding)
        session.retryRelease(notice)
        await session.releaseFollowUp?.value
        #expect(!notice.isEnding)
        #expect(session.releaseFailures.map(\.id) == [notice.id])
        #expect(notice.reservation.releaseFailure == "Error: offline")
        #expect(session.releaseAnnouncement?.text == notice.message)
        #expect(cli.verbs.filter { $0 == "remove" }.count == 2)

        session.retryRelease(notice)
        await session.releaseFollowUp?.value
        #expect(session.releaseFailures.isEmpty)
        #expect(session.state == .needsDevice)
        #expect(session.endedReservationName == "Pixel 6")
        #expect(session.releaseAnnouncement?.text == "Reservation for Pixel 6 ended.")
    }

    @Test func aNoticeGoesWhenItsReservationExpires() async {
        let session = await reservedSession()
        await waitUntil { reservationSleeper.pending == 1 }
        cli.answer("remove", failure("Error: timed out\n"))
        session.endReservation()
        session.changeDevice()
        await session.releaseFollowUp?.value
        #expect(session.releaseFailures.count == 1)
        await waitUntil { recorded.reservationSleeps.withLock { $0.last } == .seconds(15 * 60) }

        clock.now = at(22, 51)
        reservationSleeper.fire()
        await waitUntil { session.releaseFailures.isEmpty }
        #expect(session.releaseAnnouncement == nil)
    }

    @Test func aNoticeOutlastsAnExtensionThatFinishedAfterIt() async {
        let session = await reservedSession()
        cli.answer("extend", ok("Reservation extended. New expire time: 11:06\u{202F}PM\n"))
        cli.answer("remove", failure("Error: timed out\n"))
        cli.hold("extend")
        let reservation = session.reservation
        session.extendReservation()
        await waitUntilSoon { cli.verbs.contains("extend") }
        session.endReservation()
        session.changeDevice()
        await session.releaseFollowUp?.value
        await waitUntil { recorded.reservationSleeps.withLock { $0.last } == .seconds(15 * 60) }
        cli.resume("extend")
        await waitUntilSoon { reservation?.expiresAt == at(23, 6) }

        clock.now = at(22, 51)
        let sleeps = recorded.reservationSleeps.withLock { $0.count }
        reservationSleeper.fire()
        await waitUntil { session.releaseFailures.isEmpty || recorded.reservationSleeps.withLock { $0.count } > sleeps }
        #expect(session.releaseFailures.count == 1)
        #expect(session.releaseAnnouncement != nil)

        clock.now = at(23, 6)
        reservationSleeper.fire()
        await waitUntil { session.releaseFailures.isEmpty }
    }

    @Test func aFailureForAnExpiredReservationIsNotANotice() async {
        let expired = ok("New reservation created with id r1. Reservation ends at 10:30\u{202F}PM\n")
        let session = await reservedSession(created: expired)
        cli.answer("remove", failure("Error: timed out\n"))
        session.endReservation()
        session.changeDevice()
        await session.releaseFollowUp?.value

        #expect(session.releaseFailures.isEmpty)
        #expect(ledger.entries.map(\.reservationID) == ["r1"])
    }

    @Test func closingTheTabRetriesItsNotices() async {
        let session = await reservedSession()
        cli.answer("remove", failure("Error: timed out\n"), ok(""))
        session.endReservation()
        session.changeDevice()
        await session.releaseFollowUp?.value

        session.close()
        await waitUntilSoon { ledger.entries.isEmpty }
        #expect(cli.verbs.filter { $0 == "remove" }.count == 2)
    }

    /// A second report would drop a claim the tab took up since.
    @Test func aRetriedReleaseReportsTheEndOnce() async {
        let session = await reservedSession()
        cli.answer("remove", failure("Error: timed out\n"), ok(""))
        var events: [DeviceSession.ReservationEvent] = []
        session.onReservationEvent = { events.append($0) }

        session.endReservation()
        await session.releaseFollowUp?.value
        session.endReservation()
        await session.releaseFollowUp?.value

        #expect(ledger.entries.isEmpty)
        #expect(events == [.ended(reservationID: "r1")])
    }

    @Test func aRetriedReleaseAfterAFailedCreateReportsOnlyTheFailure() async throws {
        cli.answer("create", AndroidCLIResult(status: 1, stdout: "New reservation created with id r1. Reservation ends at 10:51 PM\n", stderr: "Error: gave up"))
        cli.answer("remove", failure("Error: timed out\n"), ok(""))
        let session = makeSession()
        var events: [DeviceSession.ReservationEvent] = []
        session.onReservationEvent = { events.append($0) }

        session.reserve(pixel6, projectID: "p")
        await waitUntilSoon { !session.releaseFailures.isEmpty }
        #expect(session.state == .reservationFailed("Error: gave up"))
        #expect(!session.canEndReservation)
        session.retryRelease(try #require(session.releaseFailures.first))
        await session.releaseFollowUp?.value

        #expect(ledger.entries.isEmpty)
        #expect(session.state == .reservationFailed("Error: gave up"))
        #expect(session.endedReservationName == nil)
        #expect(events == [.failed("Error: gave up")])
    }

    @Test func aFailedEndLeavesATabThatMovedOnAlone() async throws {
        let session = await reservedSession()
        cli.answer("remove", failure("Error: timed out\n"))
        cli.answer("create", ok("New reservation created with id r2. Reservation ends at 10:51\u{202F}PM\n"))
        session.endReservation()
        session.changeDevice()
        session.reserve(pixel6, projectID: "p")
        await session.releaseFollowUp?.value
        await waitUntilSoon { session.state == .connected }

        #expect(session.target == .remote(reservationID: "r2"))
        #expect(ledger.entries.map(\.reservationID).sorted() == ["r1", "r2"])

        session.dismissReleaseFailure(try #require(session.releaseFailures.first))
        #expect(session.releaseFailures.isEmpty)
    }

    @Test func aFailedReleaseAfterTheServiceEndedItIsNotShown() async {
        cli.answer("list", finishedRow)
        cli.answer("remove", failure("Error: timed out\n"))
        let session = await reservedSession()
        await waitUntil { reservationSleeper.pending == 1 }
        reservationSleeper.fire()
        await waitUntil { session.releaseFollowUp != nil }
        await session.releaseFollowUp?.value

        #expect(session.reservation?.releaseFailure == "Error: timed out")
        #expect(session.state == .reservationEnded)
        #expect(!session.canEndReservation)
        #expect(session.releaseFailures.isEmpty)
    }

    @Test func aClosedTabIsNotBroughtBackByAFailedRelease() async {
        let session = await reservedSession()
        cli.answer("remove", failure("Error: timed out\n"))
        var targets: [DeviceTarget?] = []
        session.onDeviceChange = { target, _ in targets.append(target) }

        session.close()
        await session.releaseFollowUp?.value

        #expect(session.reservation?.releaseFailure == "Error: timed out")
        #expect(targets.isEmpty)
        #expect(session.state != .releaseFailed("Error: timed out"))
        #expect(session.releaseFailures.isEmpty)
        #expect(ledger.entries.map(\.reservationID) == ["r1"])
    }

    @Test func quittingAfterAFailedEndTriesOnceMore() async {
        let session = await reservedSession()
        cli.answer("remove", failure("Error: timed out\n"))
        session.endReservation()
        await waitUntilSoon { session.state == .releaseFailed("Error: timed out") }

        let manager = DeviceSessionManager()
        manager.register(session)
        manager.terminateAll(ledger: ledger, cli: cli)
        await waitUntilSoon { cli.finished.filter { $0 == "remove" }.count == 2 }
        #expect(ledger.entries.map(\.reservationID) == ["r1"])
    }

    @Test func endingWhileReservingStopsTheCreateAndReleasesWhatItPrinted() async {
        cli.answer("create", ok("New reservation created with id r1. Reservation ends at 10:51\u{202F}PM\n"))
        cli.hold("create")
        let session = makeSession()
        session.reserve(pixel6, projectID: "p")
        await waitUntilSoon { !ledger.entries.isEmpty }
        #expect(session.canEndReservation)

        session.endReservation()
        #expect(session.state == .endingReservation)
        await session.releaseFollowUp?.value

        #expect(session.state == .needsDevice)
        #expect(cli.verbs == ["create", "disconnect", "remove"])
        #expect(ledger.entries.isEmpty)
        #expect(recorded.recents.withLock { $0.isEmpty })
    }

    @Test func aFailedEndWhileReservingStillKnowsWhenChargesStop() async throws {
        cli.answer("create", ok("New reservation created with id r1. Reservation ends at 10:51\u{202F}PM\n"))
        cli.answer("remove", failure("Error: timed out\n"))
        cli.hold("create")
        let session = makeSession()
        session.reserve(pixel6, projectID: "p")
        await waitUntilSoon { !ledger.entries.isEmpty }

        session.endReservation()
        session.changeDevice()
        await session.releaseFollowUp?.value
        let notice = try #require(session.releaseFailures.first)
        #expect(notice.reservation.expiresAt == at(22, 51))

        await waitUntil { reservationSleeper.pending == 1 }
        clock.now = at(22, 51)
        reservationSleeper.fire()
        await waitUntil { session.releaseFailures.isEmpty }
    }

    /// Read without its "PM", the time would look past and hide the notice.
    @Test func anEndTimeCutOffMidLineIsNotTrusted() async throws {
        cli.answer("create", ok("New reservation created with id r1. Reservation ends at 10:51"))
        cli.answer("remove", failure("Error: timed out\n"))
        cli.hold("create")
        let session = makeSession()
        session.reserve(pixel6, projectID: "p")
        await waitUntilSoon { cli.verbs.contains("create") }

        session.endReservation()
        session.changeDevice()
        await session.releaseFollowUp?.value

        let notice = try #require(session.releaseFailures.first)
        #expect(notice.reservation.expiresAt == nil)
    }

    @Test func endingWhileReconnectingReturnsToThePicker() async {
        let session = await reservedSession()
        cli.hold("list")
        session.locate()
        await waitUntilSoon { cli.verbs.contains("list") }

        session.endReservation()
        await session.releaseFollowUp?.value

        #expect(session.state == .needsDevice)
        #expect(ledger.entries.isEmpty)
    }

    @Test func aFailedEndWhileReconnectingShowsWhy() async {
        let session = await reservedSession()
        cli.answer("remove", failure("Error: timed out\n"))
        cli.hold("list")
        session.locate()
        await waitUntilSoon { cli.verbs.contains("list") }

        session.endReservation()
        await session.releaseFollowUp?.value

        #expect(session.state == .releaseFailed("Error: timed out"))
        #expect(session.releaseFailures.isEmpty)
    }

    @Test func theChargeWarningNamesTheEndOnlyWhileItIsAhead() {
        #expect(ReleaseCopy.charges(minutesLeft: 14) == "You may still be charged until it ends by itself in 14 min.")
        #expect(ReleaseCopy.charges(minutesLeft: 0) == "You may still be charged until it expires.")
        #expect(ReleaseCopy.charges(minutesLeft: nil) == "You may still be charged until it expires.")
        #expect(ReleaseCopy.charges(untilTime: nil) == "You may still be charged until it expires.")
    }
}

@MainActor
private final class ManualClock {
    var now = at(22, 36)
}

/// What a session reported through its hooks.
private nonisolated final class SessionRecorder: Sendable {
    let reservationSleeps = Mutex<[Duration]>([])
    let resolved = Mutex<[String]>([])
    let recents = Mutex<[String]>([])
}
