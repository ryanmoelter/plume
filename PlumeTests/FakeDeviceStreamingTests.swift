import Foundation
import Testing

@testable import Plume

/// The debug fake of Device Streaming: its replies read back through the real parsers, its state
/// follows each command, and it refuses what the service refuses.
struct FakeDeviceStreamingTests {
    private let start = Date(timeIntervalSince1970: 1_790_000_040)

    private func run(_ server: inout FakeDeviceStreamingServer, _ verb: String, _ rest: String..., after: TimeInterval = 0) -> AndroidCLIResult {
        server.run(["device", "remote", verb] + rest + ["--project=plume-fake"], now: start.addingTimeInterval(after))
    }

    @Test func theCatalogParses() {
        var server = FakeDeviceStreamingServer()
        #expect(RemoteDeviceParsers.signedInAccount(server.run(["auth", "status"], now: start).output) != nil)
        #expect(RemoteDeviceParsers.projects(run(&server, "projects").stdout) == ["plume-fake"])
        #expect(RemoteDeviceParsers.models(run(&server, "models").stdout).map(\.id) == ["oriole/31", "comet/35"])
    }

    @Test func aReservationLastsUntilItIsRemoved() {
        var server = FakeDeviceStreamingServer()
        let created = RemoteDeviceParsers.createdReservation(run(&server, "create", "oriole/31").output, now: start)
        #expect(created?.id == "fake-1")
        #expect(created?.endsAt == start.addingTimeInterval(15 * 60))
        #expect(RemoteDeviceParsers.connectOutcome(run(&server, "connect", "fake-1")) == .connected(port: 1))
        #expect(RemoteDeviceParsers.connectOutcome(run(&server, "connect", "fake-1")) == .alreadyConnected(port: 1))
        #expect(RemoteDeviceParsers.reservations(run(&server, "list", "fake-1").stdout, now: start).map(\.phase) == [.active])

        #expect(run(&server, "disconnect", "fake-1").succeeded)
        #expect(RemoteDeviceParsers.saysNotConnected(run(&server, "disconnect", "fake-1").output))
        #expect(run(&server, "remove", "fake-1").succeeded)
        #expect(RemoteDeviceParsers.saysAlreadyEnded(run(&server, "remove", "fake-1").output))
        #expect(RemoteDeviceParsers.reservations(run(&server, "list", "fake-1").stdout, now: start).map(\.phase) == [.ended])
    }

    @Test func aReservationExpiresUnlessExtended() {
        var server = FakeDeviceStreamingServer()
        _ = run(&server, "create", "oriole/31")
        _ = run(&server, "create", "comet/35")
        #expect(run(&server, "extend", "--duration=15", "fake-2").succeeded)

        let phases = ["fake-1", "fake-2"].map { id in
            RemoteDeviceParsers.reservations(run(&server, "list", id, after: 20 * 60).stdout, now: start).map(\.phase)
        }
        #expect(phases == [[.ended], [.active]])
    }

    /// An unknown id must not read as ended, or a sweep would drop a real entry from the ledger.
    @Test func anUnknownReservationIsRefused() {
        var server = FakeDeviceStreamingServer()
        let removed = run(&server, "remove", "real-1")
        #expect(!removed.succeeded)
        #expect(!RemoteDeviceParsers.saysAlreadyEnded(removed.output))
        #expect(!run(&server, "create", "nope/1").succeeded)
        #expect(server.reservations.isEmpty)
    }

    @Test func aCountedFailureRunsOutAndAnUncountedOneNeverDoes() {
        var server = FakeDeviceStreamingServer(failures: FakeDeviceStreaming.failures("remove:1,extend"))
        _ = run(&server, "create", "oriole/31")
        #expect(!run(&server, "remove", "fake-1").succeeded)
        #expect(run(&server, "remove", "fake-1").succeeded)
        #expect(!run(&server, "extend", "fake-1").succeeded)
        #expect(!run(&server, "extend", "fake-1").succeeded)
    }

    private let folder = FileManager.default.temporaryDirectory.appending(path: "fake-streaming-\(UUID().uuidString)")

    private func fake(_ variables: [String: String]) -> FakeDeviceStreaming? {
        FakeDeviceStreaming(
            environment: Dictionary(uniqueKeysWithValues: variables.map { ("PLUME_FAKE_DEVICE_STREAMING" + $0, $1) }), folder: folder
        )
    }

    @Test(arguments: [["": "1"], ["": "yes"], ["_FAIL": "remove"], ["_DELAY_MS": "0"], ["": "0", "_FAIL": "remove"]])
    func anyOfItsVariablesTurnsItOn(_ variables: [String: String]) {
        #expect(fake(variables) != nil)
    }

    @Test(arguments: [[:], ["": ""], ["": "0"], ["_FAIL": "", "_DELAY_MS": ""]])
    func itStaysOffWithoutOne(_ variables: [String: String]) {
        #expect(fake(variables) == nil)
    }

    @Test func aRelaunchReleasesWhatTheLastRunCouldNot() async throws {
        let ledger = RemoteReservationLedger(fileURL: folder.appending(path: FakeDeviceStreaming.ledgerFileName))
        let first = try #require(fake(["_FAIL": "remove", "_DELAY_MS": "0"]))
        _ = try await first.run(["device", "remote", "create", "oriole/31", "--project=plume-fake"])
        ledger.add(reservationID: "fake-1", projectID: "plume-fake")
        await ledger.sweep(cli: first)
        #expect(ledger.entries.map(\.reservationID) == ["fake-1"])

        let second = try #require(fake(["_DELAY_MS": "0"]))
        await RemoteReservationLedger(fileURL: ledger.fileURL).sweep(cli: second)
        #expect(RemoteReservationLedger(fileURL: ledger.fileURL).entries.isEmpty)
        try FileManager.default.removeItem(at: folder)
    }

    @Test func itsLedgerIsNotTheRealOne() {
        #expect(FakeDeviceStreaming.active == nil)
        #expect(RemoteReservationLedger.shared.fileURL.lastPathComponent == "remote-reservations.json")
        #expect(FakeDeviceStreaming.ledgerFileName != "remote-reservations.json")
    }
}
