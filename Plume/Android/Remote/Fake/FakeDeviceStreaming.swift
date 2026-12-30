#if DEBUG
import Foundation
import Synchronization

/// Stands in for the `android` tool and the Device Streaming service behind it, so a remote tab's
/// reservation can be driven with no account and no billing. `docs/android-remote-device.md`
/// lists its variables.
nonisolated final class FakeDeviceStreaming: AndroidCLIRunning {
    /// Nil unless the launch environment asks for it, when `AndroidCLI` sends every command here.
    static let active: FakeDeviceStreaming? = {
        let fake = FakeDeviceStreaming(environment: ProcessInfo.processInfo.environment, folder: AppPaths.applicationSupport)
        if fake != nil { EmulatorLog.info("the fake Device Streaming service is active; no command reaches the android tool") }
        return fake
    }()

    /// Apart from the real ledger, so a fake id never reaches the real tool, nor a real id the fake.
    static let ledgerFileName = "fake-remote-reservations.json"
    static let stateFileName = "fake-device-streaming.json"

    /// What `AndroidCLI` reports as the tool. Settings ▸ Sign In runs it in a terminal, so it has
    /// to be a command that does nothing.
    static let toolURL = URL(fileURLWithPath: "/usr/bin/true")

    /// How many delays `create` takes to activate a device, which is far slower than any other command.
    static let activationDelays = 4

    private let server: Mutex<FakeDeviceStreamingServer>
    private let delay: Duration
    /// Reservations outlive the app here, as they do at the real service.
    private let stateURL: URL

    /// Nil unless one of its variables is set. Setting only a failure or a delay counts, since
    /// going to the real tool instead would bill.
    init?(environment: [String: String], folder: URL) {
        let variables = ["", "_FAIL", "_DELAY_MS"].map { environment["PLUME_FAKE_DEVICE_STREAMING" + $0] ?? "" }
        let (flag, fail, delay) = (variables[0], variables[1], variables[2])
        guard !["", "0"].contains(flag) || !fail.isEmpty || !delay.isEmpty else { return nil }
        stateURL = folder.appending(path: Self.stateFileName)
        let saved = (try? Data(contentsOf: stateURL))
            .flatMap { try? JSONDecoder().decode([String: FakeDeviceStreamingServer.Reservation].self, from: $0) }
        server = Mutex(FakeDeviceStreamingServer(reservations: saved ?? [:], failures: Self.failures(fail)))
        self.delay = .milliseconds(Int(delay) ?? 500)
    }

    /// `remove:1,connect` fails the first `remove` and every `connect`.
    static func failures(_ text: String) -> [String: Int] {
        let pairs = text.split(separator: ",").map { entry in
            let parts = entry.split(separator: ":")
            return (String(parts[0]), parts.count > 1 ? Int(parts[1]) ?? .max : .max)
        }
        return Dictionary(pairs, uniquingKeysWith: { $1 })
    }

    func run(_ arguments: [String], timeout: Duration, onOutput: (@Sendable (String) -> Void)?) async throws -> AndroidCLIResult {
        try await Task.sleep(for: delay)
        let result = try server.withLock { server in
            let before = server.reservations
            let result = server.run(arguments, now: Date())
            if server.reservations != before { try save(server.reservations) }
            return result
        }
        if !result.stdout.isEmpty { onOutput?(result.stdout) }
        if result.succeeded, arguments.starts(with: ["device", "remote", "create"]) {
            try await Task.sleep(for: delay * Self.activationDelays)
        }
        return result
    }

    private func save(_ reservations: [String: FakeDeviceStreamingServer.Reservation]) throws {
        try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(reservations).write(to: stateURL, options: .atomic)
    }
}

/// The service's state. Its replies are the tool's measured text, except where a comment says otherwise.
nonisolated struct FakeDeviceStreamingServer: Sendable {
    struct Reservation: Codable, Equatable, Sendable {
        var model: String
        var expiresAt: Date
        var isRemoved = false
        var port: Int?
    }

    static let project = "plume-fake"
    static let length: TimeInterval = 15 * 60

    private(set) var reservations: [String: Reservation]
    private var isSignedIn = true
    /// Failures left for each command, by its verb.
    private var failures: [String: Int]

    init(reservations: [String: Reservation] = [:], failures: [String: Int] = [:]) {
        self.reservations = reservations
        self.failures = failures
    }

    mutating func run(_ arguments: [String], now: Date) -> AndroidCLIResult {
        switch arguments {
        case ["auth", "status"]:
            return ok(isSignedIn ? "Logged in as Plume Tester <tester@example.com>\n" : "Not logged in\n")
        case ["auth", "logout"]:
            isSignedIn = false
            return ok("")
        default:
            break
        }
        guard arguments.starts(with: ["device", "remote"]), arguments.count > 2 else {
            return failure("Error: unknown command \(arguments.joined(separator: " "))")
        }
        let verb = arguments[2]
        if let left = failures[verb], left > 0 {
            failures[verb] = left - 1
            return failure("Error: Failed to obtain auth token: HTTP connect timed out")
        }
        guard isSignedIn else { return failure("Error: Not logged in") }
        if verb == "projects" { return ok("Projects ready for streaming:\n  \(Self.project)\n") }
        guard arguments.contains("--project=\(Self.project)") else { return failure("Error: Unknown project") }
        if verb == "models" { return ok(Self.models) }
        guard let subject = arguments.dropFirst(3).first(where: { !$0.hasPrefix("--") }) else {
            return failure("Error: Missing argument")
        }
        return verb == "create" ? create(subject, now: now) : act(verb, on: subject, arguments: arguments, now: now)
    }

    private mutating func create(_ model: String, now: Date) -> AndroidCLIResult {
        guard Self.models.contains(" \(model)\n") else { return failure("Error: Unknown model \(model)") }
        let id = "fake-\(reservations.count + 1)"
        let reservation = Reservation(model: model, expiresAt: now.addingTimeInterval(Self.length))
        reservations[id] = reservation
        return ok("""
        New reservation created with id \(id). Reservation ends at \(Self.clock(reservation.expiresAt))
        Waiting for reservation to activate...
        Reservation is ACTIVE

        """)
    }

    private mutating func act(_ verb: String, on id: String, arguments: [String], now: Date) -> AndroidCLIResult {
        // The text is a guess: Plume never asks about an id the service didn't issue.
        guard var reservation = reservations[id] else { return failure("Error: Reservation \(id) was not found") }
        let isActive = !reservation.isRemoved && reservation.expiresAt > now
        defer { reservations[id] = reservation }
        switch verb {
        case "list":
            let codename = reservation.model.prefix { $0 != "/" }
            let api = reservation.model.drop { $0 != "/" }.dropFirst()
            return ok("""
            Reservation  State  Expires  Manufacturer  Model  Codename  API Level
            \(id)  \(isActive ? "ACTIVE" : "FINISHED")  \(Self.clock(reservation.expiresAt))  Google  Pixel  \(codename)  \(api)

            """)
        case "disconnect":
            guard reservation.port != nil else {
                return failure("No active connection found for reservation \(id) in project \(Self.project)")
            }
            reservation.port = nil
            return ok("Disconnected.\n")
        case _ where !isActive:
            return failure("Reservation \(id) has already ended.")
        case "connect":
            if let port = reservation.port { return failure("Reservation \(id) is already connected on port \(port).") }
            // Nothing listens there, so adb never lists the device and the tab shows a lost connection.
            reservation.port = 1
            return ok("Device connected on port 1\n")
        case "extend":
            let minutes = arguments.lazy.compactMap { $0.hasPrefix("--duration=") ? Double($0.dropFirst(11)) : nil }.first ?? 15
            reservation.expiresAt += minutes * 60
            return ok("Reservation extended. New expire time: \(Self.clock(reservation.expiresAt))\n")
        case "remove":
            reservation.isRemoved = true
            return ok("Reservation cancelled successfully.\n")
        default:
            return failure("Error: unknown command \(verb)")
        }
    }

    private static let models = """
    ├─ Google [2]
    │  ├─ Pixel 6  oriole/31
    │  └─ Pixel 9 Pro Fold  comet/35

    """

    private static func clock(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "h:mm\u{202F}a"
        return formatter.string(from: date)
    }

    private func ok(_ stdout: String) -> AndroidCLIResult { AndroidCLIResult(status: 0, stdout: stdout, stderr: "") }
    private func failure(_ stderr: String) -> AndroidCLIResult { AndroidCLIResult(status: 1, stdout: "", stderr: stderr + "\n") }
}
#endif
