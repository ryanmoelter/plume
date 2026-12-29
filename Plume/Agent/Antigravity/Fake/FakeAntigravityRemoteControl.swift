#if DEBUG
import Foundation

/// Named starting scenarios for the stateful `#if DEBUG` Antigravity Remote
/// Control fake, selected via `PLUME_AGY_RC_FAKE=<scenario>`.
nonisolated enum FakeAntigravityRemoteControlScenario: String, CaseIterable, Identifiable, Sendable {
    case `default` = "default"
    case connected = "connected"
    case empty = "empty"
    case personal = "personal"
    case error = "error"

    var id: String { rawValue }

    static func named(_ raw: String) -> FakeAntigravityRemoteControlScenario? {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "1" || normalized == "default" {
            return .default
        }
        return FakeAntigravityRemoteControlScenario(rawValue: normalized)
    }

    static var validNamesList: String {
        allCases.map(\.rawValue).joined(separator: ", ")
    }
}

/// Environment-driven knobs for `FakeAntigravityRemoteControlServer` and
/// `FakeAntigravityRemoteControlBackend`.
nonisolated struct FakeAntigravityRemoteControlKnobs: Equatable, Sendable {
    static let scenarioKey = "PLUME_AGY_RC_FAKE"
    static let failKey = "PLUME_AGY_RC_FAKE_FAIL"
    static let delayKey = "PLUME_AGY_RC_FAKE_DELAY_MS"

    var scenario: FakeAntigravityRemoteControlScenario
    /// Subcommands forced to fail (`start`, `stop`, `status`, `pair`, `unpair`).
    var failingSubcommands: Set<String>
    var delayMS: Int
    var unknownScenarioName: String?

    init(
        scenario: FakeAntigravityRemoteControlScenario = .default,
        failingSubcommands: Set<String> = [],
        delayMS: Int = 0,
        unknownScenarioName: String? = nil
    ) {
        self.scenario = scenario
        self.failingSubcommands = failingSubcommands
        self.delayMS = max(0, delayMS)
        self.unknownScenarioName = unknownScenarioName
    }

    /// Enabled whenever `PLUME_AGY_RC_FAKE` OR `PLUME_ACP_FAKE` is set, so
    /// driving Antigravity against the ACP fake never touches the real daemon.
    static func fromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> FakeAntigravityRemoteControlKnobs? {
        let rawRC = environment[scenarioKey]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let rawACP = environment[FakeACPKnobs.scenarioKey]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !rawRC.isEmpty || !rawACP.isEmpty else { return nil }

        let scenario: FakeAntigravityRemoteControlScenario
        let unknownName: String?
        if !rawRC.isEmpty {
            if let parsed = FakeAntigravityRemoteControlScenario.named(rawRC) {
                scenario = parsed
                unknownName = nil
            } else {
                scenario = .error
                unknownName = rawRC
            }
        } else {
            scenario = .default
            unknownName = nil
        }

        let failing: Set<String> = Set(
            (environment[failKey] ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )

        let delay = max(
            0,
            environment[delayKey]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .flatMap(Int.init) ?? 0
        )

        return FakeAntigravityRemoteControlKnobs(
            scenario: scenario,
            failingSubcommands: failing,
            delayMS: delay,
            unknownScenarioName: unknownName
        )
    }
}

/// Pure, deterministic, stateful fake of the `agy remote-control` daemon.
nonisolated struct FakeAntigravityRemoteControlServer: Equatable, Sendable {
    struct Device: Equatable, Sendable {
        let displayName: String
        let detail: String?
    }

    static let defaultInstanceName = "macbook-fake-1"
    static let businessOnlyErrorMessage = "Device pairing is only available for Business accounts."
    static let authErrorMessage = "Failed to register remote-control daemon: authentication required."

    var isRunning: Bool
    var instanceName: String?
    var devices: [Device]
    var initialDevicesOnStart: [Device]
    var hasStartedOnce: Bool
    var allowsBusinessPairing: Bool
    var failsStartWithAuthError: Bool
    var failingSubcommands: Set<String>
    var unknownScenarioName: String?
    private(set) var pairingCounter: Int = 0
    private(set) var startCount: Int = 0
    private(set) var lastPairingCode: String?
    private(set) var lastPairingURL: String?

    static func make(knobs: FakeAntigravityRemoteControlKnobs) -> Self {
        var server = make(
            scenario: knobs.scenario,
            failingSubcommands: knobs.failingSubcommands
        )
        server.unknownScenarioName = knobs.unknownScenarioName
        return server
    }

    static func make(
        scenario: FakeAntigravityRemoteControlScenario = .default,
        failingSubcommands: Set<String> = []
    ) -> Self {
        switch scenario {
        case .default:
            return Self(
                isRunning: false,
                instanceName: nil,
                devices: [],
                initialDevicesOnStart: [Device(displayName: "Pixel 9 Pro", detail: "Connected")],
                hasStartedOnce: false,
                allowsBusinessPairing: true,
                failsStartWithAuthError: false,
                failingSubcommands: failingSubcommands,
                unknownScenarioName: nil
            )
        case .connected:
            return Self(
                isRunning: true,
                instanceName: defaultInstanceName,
                devices: [
                    Device(displayName: "Pixel 9 Pro", detail: "Connected"),
                    Device(displayName: "iPad Air", detail: "Idle"),
                ],
                initialDevicesOnStart: [],
                hasStartedOnce: true,
                allowsBusinessPairing: true,
                failsStartWithAuthError: false,
                failingSubcommands: failingSubcommands,
                unknownScenarioName: nil
            )
        case .empty:
            return Self(
                isRunning: false,
                instanceName: nil,
                devices: [],
                initialDevicesOnStart: [],
                hasStartedOnce: false,
                allowsBusinessPairing: true,
                failsStartWithAuthError: false,
                failingSubcommands: failingSubcommands,
                unknownScenarioName: nil
            )
        case .personal:
            return Self(
                isRunning: false,
                instanceName: nil,
                devices: [],
                initialDevicesOnStart: [],
                hasStartedOnce: false,
                allowsBusinessPairing: false,
                failsStartWithAuthError: false,
                failingSubcommands: failingSubcommands,
                unknownScenarioName: nil
            )
        case .error:
            return Self(
                isRunning: false,
                instanceName: nil,
                devices: [],
                initialDevicesOnStart: [],
                hasStartedOnce: false,
                allowsBusinessPairing: true,
                failsStartWithAuthError: true,
                failingSubcommands: failingSubcommands,
                unknownScenarioName: nil
            )
        }
    }

    mutating func run(arguments: [String]) -> AntigravityRemoteControlCommandResult {
        if let unknown = unknownScenarioName {
            return AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: "Unknown PLUME_AGY_RC_FAKE scenario '\(unknown)'. Valid scenarios: \(FakeAntigravityRemoteControlScenario.validNamesList).\n",
                exitCode: 1
            )
        }
        guard let subcommand = arguments.first else {
            return AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: "Missing remote-control subcommand.\n",
                exitCode: 2
            )
        }
        if failingSubcommands.contains(subcommand) {
            return AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: "Simulated agy remote-control \(subcommand) failure.\n",
                exitCode: 1
            )
        }

        let rest = Array(arguments.dropFirst())
        switch subcommand {
        case "status":
            return handleStatus(arguments: rest)
        case "start":
            return handleStart(arguments: rest)
        case "stop":
            return handleStop(arguments: rest)
        case "pair":
            return handlePair(arguments: rest)
        case "unpair":
            return handleUnpair(arguments: rest)
        default:
            return AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: "Unknown remote-control subcommand: \(subcommand).\n",
                exitCode: 2
            )
        }
    }

    // MARK: - External state simulation

    mutating func simulateExternalStart(name: String? = nil) {
        isRunning = true
        if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            instanceName = name
        } else if instanceName == nil {
            instanceName = Self.defaultInstanceName
        }
        if !hasStartedOnce {
            hasStartedOnce = true
            devices = initialDevicesOnStart
        }
    }

    mutating func simulateExternalStop() {
        isRunning = false
    }

    mutating func simulateExternalDevicePaired(name: String, detail: String? = "Connected") {
        devices.append(Device(displayName: name, detail: detail))
    }

    // MARK: - Command handlers

    private func handleStatus(arguments: [String]) -> AntigravityRemoteControlCommandResult {
        guard arguments.isEmpty else {
            return AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: "Unexpected argument for status: \(arguments[0]).\n",
                exitCode: 2
            )
        }
        if !isRunning {
            let nameLine = instanceName ?? "not assigned yet; the daemon generates one on its first start."
            let text = """
            Daemon status: not running
            Instance name: \(nameLine)
            """
            return AntigravityRemoteControlCommandResult(stdout: text + "\n", stderr: "", exitCode: 0)
        }

        var lines = [
            "Daemon status: running",
            "Instance name: \(instanceName ?? Self.defaultInstanceName)",
        ]
        if devices.isEmpty {
            lines.append("Paired devices: none")
        } else {
            lines.append("Paired devices:")
            for (index, device) in devices.enumerated() {
                if let detail = device.detail, !detail.isEmpty {
                    lines.append("\(index + 1). \(device.displayName) (\(detail))")
                } else {
                    lines.append("\(index + 1). \(device.displayName)")
                }
            }
        }
        return AntigravityRemoteControlCommandResult(
            stdout: lines.joined(separator: "\n") + "\n",
            stderr: "",
            exitCode: 0
        )
    }

    private mutating func handleStart(arguments: [String]) -> AntigravityRemoteControlCommandResult {
        var requestedName: String?
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "--name" {
                guard index + 1 < arguments.count else {
                    return AntigravityRemoteControlCommandResult(
                        stdout: "",
                        stderr: "Flag --name requires a value.\n",
                        exitCode: 2
                    )
                }
                requestedName = arguments[index + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                index += 2
            } else if arg == "--session" {
                index += 1
            } else {
                return AntigravityRemoteControlCommandResult(
                    stdout: "",
                    stderr: "Unknown flag for start: \(arg).\n",
                    exitCode: 2
                )
            }
        }

        if failsStartWithAuthError {
            return AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: Self.authErrorMessage + "\n",
                exitCode: 1
            )
        }

        isRunning = true
        startCount += 1
        if let requestedName, !requestedName.isEmpty {
            instanceName = requestedName
        } else if instanceName == nil {
            instanceName = Self.defaultInstanceName
        }
        if !hasStartedOnce {
            hasStartedOnce = true
            devices = initialDevicesOnStart
        }

        return AntigravityRemoteControlCommandResult(
            stdout: "Remote control daemon started (\(instanceName ?? Self.defaultInstanceName)).\n",
            stderr: "",
            exitCode: 0
        )
    }

    private mutating func handleStop(arguments: [String]) -> AntigravityRemoteControlCommandResult {
        guard arguments.isEmpty else {
            return AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: "Unexpected argument for stop: \(arguments[0]).\n",
                exitCode: 2
            )
        }
        if !isRunning {
            return AntigravityRemoteControlCommandResult(
                stdout: "Remote control daemon is not running.\n",
                stderr: "",
                exitCode: 0
            )
        }
        isRunning = false
        return AntigravityRemoteControlCommandResult(
            stdout: "Remote control daemon stopped.\n",
            stderr: "",
            exitCode: 0
        )
    }

    private mutating func handlePair(arguments: [String]) -> AntigravityRemoteControlCommandResult {
        guard arguments.isEmpty || arguments == ["--no-qr"] else {
            return AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: "Unexpected arguments for pair: \(arguments.joined(separator: " ")).\n",
                exitCode: 2
            )
        }
        guard isRunning else {
            return AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: "Remote control daemon is not running. Start it before pairing a device.\n",
                exitCode: 1
            )
        }
        guard allowsBusinessPairing else {
            return AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: Self.businessOnlyErrorMessage + "\n",
                exitCode: 1
            )
        }

        pairingCounter += 1
        let code = String(format: "AGY-FAKE-%04d", pairingCounter)
        let url = "https://antigravity.google/remote/pair?code=\(code)"
        lastPairingCode = code
        lastPairingURL = url

        let stdout = """
        Pairing link: \(url)
        Pairing code: \(code)
        Expires in 10 minutes
        """
        return AntigravityRemoteControlCommandResult(stdout: stdout + "\n", stderr: "", exitCode: 0)
    }

    private mutating func handleUnpair(arguments: [String]) -> AntigravityRemoteControlCommandResult {
        guard isRunning else {
            return AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: "Remote control daemon is not running.\n",
                exitCode: 1
            )
        }
        guard allowsBusinessPairing else {
            return AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: Self.businessOnlyErrorMessage + "\n",
                exitCode: 1
            )
        }
        guard arguments.count == 1, let number = Int(arguments[0]) else {
            return AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: "Expected a single 1-based device number to unpair.\n",
                exitCode: 2
            )
        }
        guard number >= 1, number <= devices.count else {
            return AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: "No paired device at number \(number).\n",
                exitCode: 1
            )
        }
        let removed = devices.remove(at: number - 1)
        return AntigravityRemoteControlCommandResult(
            stdout: "Unpaired \(removed.displayName).\n",
            stderr: "",
            exitCode: 0
        )
    }
}

/// Actor-isolated `AntigravityRemoteControlBackend` over `FakeAntigravityRemoteControlServer`.
actor FakeAntigravityRemoteControlBackend: AntigravityRemoteControlBackend {
    private var server: FakeAntigravityRemoteControlServer
    let delayMS: Int

    init(server: FakeAntigravityRemoteControlServer, delayMS: Int = 0) {
        self.server = server
        self.delayMS = max(0, delayMS)
    }

    init(knobs: FakeAntigravityRemoteControlKnobs) {
        self.server = FakeAntigravityRemoteControlServer.make(knobs: knobs)
        self.delayMS = knobs.delayMS
    }

    static func makeIfEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> FakeAntigravityRemoteControlBackend? {
        guard let knobs = FakeAntigravityRemoteControlKnobs.fromEnvironment(environment) else {
            return nil
        }
        return FakeAntigravityRemoteControlBackend(knobs: knobs)
    }

    func run(arguments: [String]) async throws -> AntigravityRemoteControlCommandResult {
        if delayMS > 0 {
            try await Task.sleep(for: .milliseconds(delayMS))
        }
        return server.run(arguments: arguments)
    }

    func simulateExternalStart(name: String? = nil) {
        server.simulateExternalStart(name: name)
    }

    func simulateExternalStop() {
        server.simulateExternalStop()
    }

    func simulateExternalDevicePaired(name: String, detail: String? = "Connected") {
        server.simulateExternalDevicePaired(name: name, detail: detail)
    }

    func snapshot() -> FakeAntigravityRemoteControlServer {
        server
    }
}
#endif
