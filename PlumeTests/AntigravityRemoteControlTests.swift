import Darwin
import Foundation
import Testing
@testable import Plume

@MainActor
struct AntigravityRemoteControlTests {
    // MARK: - Helpers

    private actor ScriptedBackend: AntigravityRemoteControlBackend {
        private var handler: @Sendable ([String]) async throws -> AntigravityRemoteControlCommandResult
        private(set) var calls: [[String]] = []

        init(handler: @escaping @Sendable ([String]) async throws -> AntigravityRemoteControlCommandResult) {
            self.handler = handler
        }

        func run(arguments: [String]) async throws -> AntigravityRemoteControlCommandResult {
            calls.append(arguments)
            return try await handler(arguments)
        }

        func recordedCalls() -> [[String]] { calls }
    }

    private actor DeferredBackend: AntigravityRemoteControlBackend {
        private(set) var calls: [[String]] = []
        private var waiters: [String: [CheckedContinuation<AntigravityRemoteControlCommandResult, Error>]] = [:]

        func run(arguments: [String]) async throws -> AntigravityRemoteControlCommandResult {
            calls.append(arguments)
            let key = arguments.first ?? ""
            return try await withCheckedThrowingContinuation { continuation in
                waiters[key, default: []].append(continuation)
            }
        }

        func hasWaiter(for subcommand: String) -> Bool {
            !(waiters[subcommand]?.isEmpty ?? true)
        }

        func resume(
            _ subcommand: String,
            with result: AntigravityRemoteControlCommandResult
        ) {
            guard var list = waiters[subcommand], !list.isEmpty else { return }
            let first = list.removeFirst()
            waiters[subcommand] = list
            first.resume(returning: result)
        }

        func resumeLast(
            _ subcommand: String,
            with result: AntigravityRemoteControlCommandResult
        ) {
            guard var list = waiters[subcommand], !list.isEmpty else { return }
            let last = list.removeLast()
            waiters[subcommand] = list
            last.resume(returning: result)
        }

        func recordedCalls() -> [[String]] { calls }
    }

    private func waitUntil(_ condition: @escaping () async -> Bool) async throws {
        for _ in 0..<10_000 {
            if await condition() { return }
            await Task.yield()
        }
        Issue.record("Timed out waiting for async condition")
        throw CancellationError()
    }

    private func statusOutput(
        running: Bool,
        instanceName: String? = "macbook-test",
        devices: [String] = []
    ) -> String {
        var lines = [
            "Daemon status: \(running ? "running" : "not running")",
            "Instance name: \(instanceName ?? "not assigned yet; the daemon generates one on its first start.")",
        ]
        if running {
            if devices.isEmpty {
                lines.append("Paired devices: none")
            } else {
                lines.append("Paired devices:")
                lines.append(contentsOf: devices)
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }

    // MARK: - Parser tests

    @Test func parsesStoppedStatusWithPlaceholderInstanceName() {
        let output = """
        Daemon status: not running
        Instance name: not assigned yet; the daemon generates one on its first start.
        """
        let parsed = AntigravityRemoteControlParser.parseStatus(output)
        #expect(parsed.status == .disabled)
        #expect(parsed.instanceName == nil)
        #expect(parsed.devices.isEmpty)
    }

    @Test func parsesRunningStatusWithMultipleNumberedDeviceFormatsAndIgnoresGoWarnings() {
        let output = """
        W1228 08:09:00.123456 54321 admin_settings.go:91] Falling back to cached settings
        I1228 08:09:00.124000 54321 daemon.go:12] Connected to control plane
        \u{001B}[32mDaemon status:\u{001B}[0m running
        Instance name: studio-mac
        Connected devices:
        1. Pixel 9 Pro (Connected)
        2) iPad Air - Idle
        [3] Work Laptop — Active
        4. Plain Phone
        """
        let parsed = AntigravityRemoteControlParser.parseStatus(output)
        #expect(parsed.status == .connected)
        #expect(parsed.instanceName == "studio-mac")
        #expect(parsed.devices == [
            AntigravityRemoteControl.Device(number: 1, displayName: "Pixel 9 Pro", detail: "Connected"),
            AntigravityRemoteControl.Device(number: 2, displayName: "iPad Air", detail: "Idle"),
            AntigravityRemoteControl.Device(number: 3, displayName: "Work Laptop", detail: "Active"),
            AntigravityRemoteControl.Device(number: 4, displayName: "Plain Phone", detail: nil),
        ])
    }

    @Test func parsesPairingOutputWithLinkCodeAndExpiry() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let output = """
        W1228 08:09:01.000001 54321 admin_settings.go:91] Notice
        Open this link to pair: https://antigravity.google/remote/pair?code=AGY-FAKE-0001.
        Pairing code: AGY-FAKE-0001
        Expires in 10 minutes
        """
        let parsed = AntigravityRemoteControlParser.parsePairing(output, now: base)
        #expect(parsed?.url?.absoluteString == "https://antigravity.google/remote/pair?code=AGY-FAKE-0001")
        #expect(parsed?.code == "AGY-FAKE-0001")
        #expect(parsed?.expiresText == "Expires in 10 minutes")
        #expect(parsed?.expiresAt == base.addingTimeInterval(600))
        #expect(parsed?.isExpired(at: base.addingTimeInterval(599)) == false)
        #expect(parsed?.isExpired(at: base.addingTimeInterval(600)) == true)

        // Relative and ISO8601 expiry formats, plus unparseable fallback.
        #expect(AntigravityRemoteControlParser.parseExpiryDate(from: "Expires in 10 minutes", now: base) == base.addingTimeInterval(600))
        #expect(AntigravityRemoteControlParser.parseExpiryDate(from: "Expires in 45 seconds", now: base) == base.addingTimeInterval(45))
        #expect(AntigravityRemoteControlParser.parseExpiryDate(from: "Expires in 1 hour", now: base) == base.addingTimeInterval(3_600))
        #expect(AntigravityRemoteControlParser.parseExpiryDate(from: "Valid for 5 min", now: base) == base.addingTimeInterval(300))
        #expect(AntigravityRemoteControlParser.parseExpiryDate(from: "Expires in 30s", now: base) == base.addingTimeInterval(30))
        #expect(AntigravityRemoteControlParser.parseExpiryDate(from: "Expires at 2026-12-28T09:46:18Z", now: base) != nil)
        #expect(AntigravityRemoteControlParser.parseExpiryDate(from: "Expires soon", now: base) == nil)
        #expect(AntigravityRemoteControlParser.parseExpiryDate(from: "Expires after 1 use", now: base) == nil)

        // Strips OSC 8 hyperlinks terminated by BEL (\u{0007}) or ST (ESC \).
        let oscOutput = """
        Pairing link: \u{001B}]8;;https://antigravity.google/remote/pair?code=AGY-OSC-1\u{0007}https://antigravity.google/remote/pair?code=AGY-OSC-1\u{001B}]8;;\u{0007}
        Pairing code: \u{001B}]8;;https://example.com\u{001B}\\AGY-OSC-1\u{001B}]8;;\u{001B}\\
        """
        let parsedOSC = AntigravityRemoteControlParser.parsePairing(oscOutput, now: base)
        #expect(parsedOSC?.url?.absoluteString == "https://antigravity.google/remote/pair?code=AGY-OSC-1")
        #expect(parsedOSC?.code == "AGY-OSC-1")
    }

    @Test func parsesStandalonePairingCodeAndRejectsEmptyOutput() {
        let standalone = """
        Enter this code on your other device:
        ABCD-1234
        Valid for 5 minutes
        """
        let parsed = AntigravityRemoteControlParser.parsePairing(standalone)
        #expect(parsed?.url == nil)
        #expect(parsed?.code == "ABCD-1234")
        #expect(parsed?.expiresText == "Valid for 5 minutes")

        let empty = """
        W1228 08:09:01.000001 54321 admin_settings.go:91] Warning only
        --------
        ---_---
        Something went wrong with no link or token.
        """
        #expect(AntigravityRemoteControlParser.parsePairing(empty) == nil)
    }

    @Test func parsesNegatedDaemonStatusesAsDisabledAndErrorConnectingAsErrored() {
        for raw in ["disconnected", "not connected", "not active", "not online", "offline", "Not Connected", "Offline"] {
            let parsed = AntigravityRemoteControlParser.parseStatus("Daemon status: \(raw)\n")
            #expect(parsed.status == .disabled)
        }
        for raw in ["error connecting", "failed connecting", "failed to connect"] {
            let parsed = AntigravityRemoteControlParser.parseStatus("Daemon status: \(raw)\n")
            #expect(parsed.status == .errored)
        }
    }

    @Test func detectsBusinessOnlyPairingErrorsAndExtractsCleanErrorText() {
        #expect(AntigravityRemoteControlParser.isBusinessOnlyError("Device pairing is only available for Business accounts."))
        #expect(AntigravityRemoteControlParser.isBusinessOnlyError("Pairing requires a Business plan."))
        #expect(AntigravityRemoteControlParser.isBusinessOnlyError("Personal accounts are not supported for manual pairing."))
        #expect(!AntigravityRemoteControlParser.isBusinessOnlyError("Network connection refused"))
        #expect(!AntigravityRemoteControlParser.isBusinessOnlyError("Authentication expired"))

        let extracted = AntigravityRemoteControlParser.extractErrorMessage(
            stdout: "",
            stderr: """
            W1228 08:09:00.123456 54321 admin_settings.go:91] Warning
            Error: authentication required
            """,
            exitCode: 1
        )
        #expect(extracted == "Error: authentication required")

        // Falls back to E/F glog lines when no non-log error lines exist, while ignoring W/I lines.
        let glogError = AntigravityRemoteControlParser.extractErrorMessage(
            stdout: "",
            stderr: """
            W1228 08:09:00.123456 54321 admin_settings.go:91] Non-fatal warning
            E1228 08:09:00.234567 54321 daemon.go:42] failed to bind remote socket
            """,
            exitCode: 1
        )
        #expect(glogError == "E1228 08:09:00.234567 54321 daemon.go:42] failed to bind remote socket")

        let glogFatal = AntigravityRemoteControlParser.extractErrorMessage(
            stdout: "F1228 08:09:00.345678 54321 main.go:18] unrecoverable daemon crash\n",
            stderr: "W1228 08:09:00.123456 54321 admin_settings.go:91] Warning only\n",
            exitCode: 2
        )
        #expect(glogFatal == "F1228 08:09:00.345678 54321 main.go:18] unrecoverable daemon crash")
    }

    // MARK: - Fake server tests

    @Test func fakeServerConstructsEveryScenarioAndEnforcesStrictRules() {
        for scenario in FakeAntigravityRemoteControlScenario.allCases {
            var server = FakeAntigravityRemoteControlServer.make(scenario: scenario)
            let status = server.run(arguments: ["status"])
            #expect(status.exitCode == 0)
            let parsed = AntigravityRemoteControlParser.parseStatus(status.stdout)
            if scenario == .connected {
                #expect(parsed.status == .connected)
                #expect(parsed.instanceName == FakeAntigravityRemoteControlServer.defaultInstanceName)
                #expect(parsed.devices.count == 2)
            } else {
                #expect(parsed.status == .disabled)
                #expect(parsed.devices.isEmpty)
            }
        }

        // Strict refusal when stopped
        var stopped = FakeAntigravityRemoteControlServer.make(scenario: .default)
        #expect(stopped.run(arguments: ["pair", "--no-qr"]).exitCode != 0)
        #expect(stopped.run(arguments: ["unpair", "1"]).exitCode != 0)

        // Strict refusal on personal account even when running
        var personal = FakeAntigravityRemoteControlServer.make(scenario: .personal)
        #expect(personal.run(arguments: ["start", "--session"]).exitCode == 0)
        let personalPair = personal.run(arguments: ["pair", "--no-qr"])
        #expect(personalPair.exitCode != 0)
        #expect(AntigravityRemoteControlParser.isBusinessOnlyError(personalPair.stderr))
        let personalUnpair = personal.run(arguments: ["unpair", "1"])
        #expect(personalUnpair.exitCode != 0)
        #expect(AntigravityRemoteControlParser.isBusinessOnlyError(personalUnpair.stderr))

        // Strict refusal on error scenario start
        var errored = FakeAntigravityRemoteControlServer.make(scenario: .error)
        let failedStart = errored.run(arguments: ["start", "--session"])
        #expect(failedStart.exitCode != 0)
        #expect(failedStart.stderr.contains("authentication required"))

        // Strict refusal on invalid arguments and unknown subcommands
        var empty = FakeAntigravityRemoteControlServer.make(scenario: .empty)
        #expect(empty.run(arguments: ["status", "--extra"]).exitCode == 2)
        #expect(empty.run(arguments: ["stop", "--extra"]).exitCode == 2)
        #expect(empty.run(arguments: ["start", "--session"]).exitCode == 0)
        #expect(empty.run(arguments: ["pair", "--bogus"]).exitCode == 2)
        #expect(empty.run(arguments: ["pair", "--no-qr", "--no-qr"]).exitCode == 2)
        #expect(empty.run(arguments: ["unpair", "1"]).exitCode != 0)
        #expect(empty.run(arguments: ["unpair", "1", "2"]).exitCode == 2)
        #expect(empty.run(arguments: ["unpair", "0"]).exitCode != 0)
        #expect(empty.run(arguments: ["unpair", "abc"]).exitCode != 0)
        #expect(empty.run(arguments: ["unpair"]).exitCode != 0)
        #expect(empty.run(arguments: ["start", "--name"]).exitCode != 0)
        #expect(empty.run(arguments: ["bogus"]).exitCode != 0)
    }

    @Test func fakeServerTransitionsStatefullyRenumbersAndIsDeterministic() {
        var first = FakeAntigravityRemoteControlServer.make(scenario: .connected)
        var second = FakeAntigravityRemoteControlServer.make(scenario: .connected)

        let p1a = first.run(arguments: ["pair", "--no-qr"])
        let p2a = second.run(arguments: ["pair", "--no-qr"])
        #expect(p1a == p2a)
        #expect(p1a.stdout.contains("AGY-FAKE-0001"))

        let p1b = first.run(arguments: ["pair", "--no-qr"])
        let p2b = second.run(arguments: ["pair", "--no-qr"])
        #expect(p1b == p2b)
        #expect(p1b.stdout.contains("AGY-FAKE-0002"))

        // Unpair device #1 ("Pixel 9 Pro") -> "iPad Air" renumbers to #1
        #expect(first.run(arguments: ["unpair", "1"]).exitCode == 0)
        let afterUnpair = AntigravityRemoteControlParser.parseStatus(first.run(arguments: ["status"]).stdout)
        #expect(afterUnpair.devices == [
            AntigravityRemoteControl.Device(number: 1, displayName: "iPad Air", detail: "Idle"),
        ])

        // Stop and restart preserves custom name and remaining devices
        #expect(first.run(arguments: ["stop"]).exitCode == 0)
        #expect(AntigravityRemoteControlParser.parseStatus(first.run(arguments: ["status"]).stdout).status == .disabled)
        #expect(first.run(arguments: ["start", "--session", "--name", "desk-mac"]).exitCode == 0)
        let restarted = AntigravityRemoteControlParser.parseStatus(first.run(arguments: ["status"]).stdout)
        #expect(restarted.status == .connected)
        #expect(restarted.instanceName == "desk-mac")
        #expect(restarted.devices == [
            AntigravityRemoteControl.Device(number: 1, displayName: "iPad Air", detail: "Idle"),
        ])
    }

    @Test func fakeKnobsEnableUnderACPOrRCEnvAndRespectFailureOverrides() throws {
        #expect(FakeAntigravityRemoteControlKnobs.fromEnvironment([:]) == nil)

        let fromACP = FakeAntigravityRemoteControlKnobs.fromEnvironment(["PLUME_ACP_FAKE": "default"])
        #expect(fromACP?.scenario == .default)
        #expect(fromACP?.unknownScenarioName == nil)

        let explicit = FakeAntigravityRemoteControlKnobs.fromEnvironment([
            "PLUME_ACP_FAKE": "default",
            "PLUME_AGY_RC_FAKE": "personal",
            "PLUME_AGY_RC_FAKE_FAIL": "start, pair",
            "PLUME_AGY_RC_FAKE_DELAY_MS": "25",
        ])
        #expect(explicit?.scenario == .personal)
        #expect(explicit?.failingSubcommands == ["start", "pair"])
        #expect(explicit?.delayMS == 25)

        let alias = FakeAntigravityRemoteControlKnobs.fromEnvironment(["PLUME_AGY_RC_FAKE": "1"])
        #expect(alias?.scenario == .default)

        let unknown = try #require(FakeAntigravityRemoteControlKnobs.fromEnvironment(["PLUME_AGY_RC_FAKE": "bogus"]))
        #expect(unknown.unknownScenarioName == "bogus")
        var unknownServer = FakeAntigravityRemoteControlServer.make(knobs: unknown)
        let unknownResult = unknownServer.run(arguments: ["status"])
        #expect(unknownResult.exitCode == 1)
        #expect(unknownResult.stderr.contains("Unknown PLUME_AGY_RC_FAKE scenario 'bogus'"))
        #expect(unknownResult.stderr.contains("connected"))

        var failingServer = FakeAntigravityRemoteControlServer.make(
            scenario: .connected,
            failingSubcommands: ["pair"]
        )
        #expect(failingServer.run(arguments: ["pair", "--no-qr"]).exitCode != 0)
    }

    @Test func externalServerChangesReachControllerOnlyOnNextRefresh() async {
        let backend = FakeAntigravityRemoteControlBackend(
            server: .make(scenario: .default)
        )
        let controller = AntigravityRemoteControl(backend: backend)
        await controller.refresh()
        #expect(controller.status == .disabled)

        await backend.simulateExternalStart(name: "cli-started-mac")
        await backend.simulateExternalDevicePaired(name: "Pixel Fold", detail: "Connected")
        // Client copy stays stale until next refresh
        #expect(controller.status == .disabled)

        await controller.refresh()
        #expect(controller.status == .connected)
        #expect(controller.instanceName == "cli-started-mac")
        #expect(controller.devices.map(\.displayName) == ["Pixel 9 Pro", "Pixel Fold"])

        await backend.simulateExternalStop()
        #expect(controller.status == .connected)
        await controller.refresh()
        #expect(controller.status == .disabled)
        #expect(controller.devices.isEmpty)
    }

    // MARK: - Controller tests

    @Test func enableUsesSessionFlagAndOptionalNameAndDisableClearsState() async {
        let fakeBackend = FakeAntigravityRemoteControlBackend(server: .make(scenario: .default))
        let spy = ScriptedBackend { args in
            try await fakeBackend.run(arguments: args)
        }
        let controller = AntigravityRemoteControl(backend: spy)

        await controller.setEnabled(true, name: "  studio  ")
        #expect(controller.status == .connected)
        #expect(controller.instanceName == "studio")
        #expect(controller.devices.count == 1)
        #expect(controller.isAvailableForRemoteAccess)

        await controller.startPairing()
        #expect(controller.pairing?.code == "AGY-FAKE-0001")

        await controller.setEnabled(false)
        #expect(controller.status == .disabled)
        #expect(!controller.isAvailableForRemoteAccess)
        #expect(controller.pairing == nil)
        #expect(controller.devices.isEmpty)
        #expect(!controller.pairingUnavailable)
        #expect(!controller.unpairUnavailable)

        let calls = await spy.recordedCalls()
        #expect(calls == [
            ["start", "--session", "--name", "studio"],
            ["status"],
            ["pair", "--no-qr"],
            ["stop"],
            ["status"],
        ])

        // Also verify disable clears Business-only unavailability flags.
        let personal = AntigravityRemoteControl(
            backend: FakeAntigravityRemoteControlBackend(server: .make(scenario: .personal))
        )
        await personal.setEnabled(true)
        await personal.startPairing()
        await personal.unpairDevice(number: 1)
        #expect(personal.pairingUnavailable)
        #expect(personal.unpairUnavailable)
        await personal.setEnabled(false)
        #expect(!personal.pairingUnavailable)
        #expect(!personal.unpairUnavailable)
    }

    @Test func stopFailureKeepsConnectedStateAndSurfacesError() async {
        let backend = FakeAntigravityRemoteControlBackend(
            server: .make(scenario: .connected, failingSubcommands: ["stop"])
        )
        let controller = AntigravityRemoteControl(backend: backend)
        await controller.refresh()
        #expect(controller.status == .connected)

        await controller.setEnabled(false)
        #expect(controller.status == .connected)
        #expect(controller.operation == nil)
        #expect(controller.operationError?.contains("stop failure") == true)
    }

    @Test func refreshIsSkippedWhileToggleOperationIsInFlight() async throws {
        let backend = DeferredBackend()
        let controller = AntigravityRemoteControl(backend: backend)

        let enableTask = Task { await controller.setEnabled(true) }
        try await waitUntil { await backend.hasWaiter(for: "start") }
        #expect(controller.operation == .enabling)

        await controller.refresh()
        #expect(await backend.recordedCalls() == [["start", "--session"]])

        await backend.resume(
            "start",
            with: AntigravityRemoteControlCommandResult(stdout: "started\n", stderr: "", exitCode: 0)
        )
        try await waitUntil { await backend.hasWaiter(for: "status") }
        await backend.resume(
            "status",
            with: AntigravityRemoteControlCommandResult(
                stdout: statusOutput(running: true, instanceName: "mac"),
                stderr: "",
                exitCode: 0
            )
        )
        await enableTask.value
        #expect(controller.status == .connected)
    }

    @Test func opposingToggleCancelsPriorInFlightTask() async throws {
        actor CancellationTrackingBackend: AntigravityRemoteControlBackend {
            private(set) var cancelledSubcommands: [String] = []
            private var startStarted = false
            private var startContinuation: CheckedContinuation<AntigravityRemoteControlCommandResult, Error>?

            func hasStartStarted() -> Bool { startStarted }
            func cancelled() -> [String] { cancelledSubcommands }

            private func recordCancel(_ subcommand: String) {
                cancelledSubcommands.append(subcommand)
                let cont = startContinuation
                startContinuation = nil
                cont?.resume(throwing: CancellationError())
            }

            func run(arguments: [String]) async throws -> AntigravityRemoteControlCommandResult {
                let subcommand = arguments.first ?? ""
                if subcommand == "start" {
                    startStarted = true
                    return try await withTaskCancellationHandler {
                        try await withCheckedThrowingContinuation { continuation in
                            startContinuation = continuation
                        }
                    } onCancel: {
                        Task { await self.recordCancel("start") }
                    }
                }
                if subcommand == "stop" {
                    return AntigravityRemoteControlCommandResult(stdout: "stopped\n", stderr: "", exitCode: 0)
                }
                return AntigravityRemoteControlCommandResult(
                    stdout: "Daemon status: not running\nInstance name: not assigned yet.\n",
                    stderr: "",
                    exitCode: 0
                )
            }
        }

        let backend = CancellationTrackingBackend()
        let controller = AntigravityRemoteControl(backend: backend)

        let enableTask = Task { await controller.setEnabled(true) }
        try await waitUntil { await backend.hasStartStarted() }

        await controller.setEnabled(false)
        await enableTask.value

        try await waitUntil { await backend.cancelled().contains("start") }
        #expect(controller.status == .disabled)
        #expect(controller.operation == nil)
    }

    @Test func unpairGuardsConcurrencyAndBlocksStaleRefreshFromOverwritingDevices() async throws {
        let backend = DeferredBackend()
        let controller = AntigravityRemoteControl(backend: backend)

        // Seed initial 2 devices.
        let initial = Task { await controller.refresh() }
        try await waitUntil { await backend.hasWaiter(for: "status") }
        await backend.resume(
            "status",
            with: AntigravityRemoteControlCommandResult(
                stdout: statusOutput(running: true, devices: ["1. Pixel 9 Pro (Connected)", "2. iPad Air (Idle)"]),
                stderr: "",
                exitCode: 0
            )
        )
        await initial.value
        #expect(controller.devices.count == 2)

        // Start a refresh that will hang (stale snapshot with 2 devices).
        let staleRefresh = Task { await controller.refresh() }
        try await waitUntil { await backend.hasWaiter(for: "status") }

        // Start unpairing device #1 while stale refresh is still in flight.
        let unpair1 = Task { await controller.unpairDevice(number: 1) }
        try await waitUntil { await backend.hasWaiter(for: "unpair") }
        #expect(controller.isUnpairing)
        #expect(controller.unpairingDeviceNumber == 1)

        // A concurrent unpairDevice(number: 2) must be ignored while #1 is in flight.
        await controller.unpairDevice(number: 2)
        let callsDuringUnpair = await backend.recordedCalls()
        #expect(callsDuringUnpair.filter { $0.first == "unpair" } == [["unpair", "1"]])

        // Resolve unpair #1 -> controller bumps statusRevision and starts post-unpair status refresh.
        await backend.resume(
            "unpair",
            with: AntigravityRemoteControlCommandResult(stdout: "Unpaired Pixel 9 Pro.\n", stderr: "", exitCode: 0)
        )
        try await waitUntil {
            await backend.recordedCalls().filter { $0.first == "status" }.count == 3
        }

        // Resolve newer post-unpair refresh FIRST (setting 1-device list).
        await backend.resumeLast(
            "status",
            with: AntigravityRemoteControlCommandResult(
                stdout: statusOutput(running: true, devices: ["1. iPad Air (Idle)"]),
                stderr: "",
                exitCode: 0
            )
        )
        await unpair1.value
        #expect(controller.devices == [
            AntigravityRemoteControl.Device(number: 1, displayName: "iPad Air", detail: "Idle"),
        ])

        // Now resolve the older stale refresh AFTER post-unpair finished — must NOT overwrite!
        await backend.resume(
            "status",
            with: AntigravityRemoteControlCommandResult(
                stdout: statusOutput(running: true, devices: ["1. Pixel 9 Pro (Connected)", "2. iPad Air (Idle)"]),
                stderr: "",
                exitCode: 0
            )
        )
        await staleRefresh.value

        #expect(!controller.isUnpairing)
        #expect(controller.unpairingDeviceNumber == nil)
        #expect(controller.devices == [
            AntigravityRemoteControl.Device(number: 1, displayName: "iPad Air", detail: "Idle"),
        ])
    }

    @Test func unpairInFlightIsIgnoredIfExternalStopArrivesBeforeItCompletes() async throws {
        let backend = DeferredBackend()
        let controller = AntigravityRemoteControl(backend: backend)

        // Seed connected state with 1 device.
        let initial = Task { await controller.refresh() }
        try await waitUntil { await backend.hasWaiter(for: "status") }
        await backend.resume(
            "status",
            with: AntigravityRemoteControlCommandResult(
                stdout: statusOutput(running: true, devices: ["1. Pixel 9 Pro (Connected)"]),
                stderr: "",
                exitCode: 0
            )
        )
        await initial.value
        #expect(controller.status == .connected)

        // Start unpairing device #1.
        let unpairTask = Task { await controller.unpairDevice(number: 1) }
        try await waitUntil { await backend.hasWaiter(for: "unpair") }
        #expect(controller.isUnpairing)

        // External stop observed via refresh() while unpair is still in flight.
        let stopRefresh = Task { await controller.refresh() }
        try await waitUntil { await backend.hasWaiter(for: "status") }
        await backend.resume(
            "status",
            with: AntigravityRemoteControlCommandResult(
                stdout: statusOutput(running: false, instanceName: nil),
                stderr: "",
                exitCode: 0
            )
        )
        await stopRefresh.value
        #expect(controller.status == .disabled)
        #expect(!controller.isUnpairing)

        // Late unpair error must be discarded and must not record an error or trigger another status refresh.
        let statusCallsBefore = await backend.recordedCalls().filter { $0.first == "status" }.count
        await backend.resume(
            "unpair",
            with: AntigravityRemoteControlCommandResult(
                stdout: "",
                stderr: "Remote control daemon is not running.",
                exitCode: 1
            )
        )
        await unpairTask.value

        #expect(controller.status == .disabled)
        #expect(controller.operationError == nil)
        #expect(!controller.isUnpairing)
        #expect(await backend.recordedCalls().filter { $0.first == "status" }.count == statusCallsBefore)
    }

    @Test func defaultControllerDisablesAutoRefreshUnderTestHost() {
        let controller = AntigravityRemoteControl(environment: [:])
        #expect(!controller.allowAutoRefresh)
        controller.refreshIfNeeded()
        #expect(!controller.isRefreshing)
        #expect(!controller.hasLoadedStatus)
    }

    @Test func stateTransitionsClearObsoleteErrorsAndPreserveEnableFailureAcrossPolling() async {
        // (a) setEnabled(true) fails -> external start + refresh -> connected & operationError == nil
        let failedStartBackend = FakeAntigravityRemoteControlBackend(server: .make(scenario: .error))
        let enableFailed = AntigravityRemoteControl(backend: failedStartBackend)
        await enableFailed.setEnabled(true)
        #expect(enableFailed.status == .errored)
        let enableError = enableFailed.operationError
        #expect(enableError != nil)

        // (c) Periodic refresh returning `not running` preserves .errored and operationError
        await enableFailed.refresh()
        #expect(enableFailed.status == .errored)
        #expect(enableFailed.operationError == enableError)

        // External start brings it online -> clears obsolete enable error
        await failedStartBackend.simulateExternalStart(name: "recovered-mac")
        await enableFailed.refresh()
        #expect(enableFailed.status == .connected)
        #expect(enableFailed.operationError == nil)

        // (b) startPairing() fails -> external stop + refresh -> disabled, operationError == nil, status == .off
        let pairFailBackend = FakeAntigravityRemoteControlBackend(
            server: .make(scenario: .connected, failingSubcommands: ["pair"])
        )
        let pairFailed = AntigravityRemoteControl(backend: pairFailBackend)
        await pairFailed.refresh()
        await pairFailed.startPairing()
        #expect(pairFailed.status == .connected)
        #expect(pairFailed.operationError != nil)

        await pairFailBackend.simulateExternalStop()
        await pairFailed.refresh()
        #expect(pairFailed.status == .disabled)
        #expect(pairFailed.operationError == nil)
        #expect(RemoteControlStatus(antigravity: pairFailed) == .off)

        // Same for unpairDevice() failure -> external stop + refresh
        let unpairFailBackend = FakeAntigravityRemoteControlBackend(
            server: .make(scenario: .connected, failingSubcommands: ["unpair"])
        )
        let unpairFailed = AntigravityRemoteControl(backend: unpairFailBackend)
        await unpairFailed.refresh()
        await unpairFailed.unpairDevice(number: 1)
        #expect(unpairFailed.status == .connected)
        #expect(unpairFailed.operationError != nil)

        await unpairFailBackend.simulateExternalStop()
        await unpairFailed.refresh()
        #expect(unpairFailed.status == .disabled)
        #expect(unpairFailed.operationError == nil)
        #expect(RemoteControlStatus(antigravity: unpairFailed) == .off)
    }

    @Test func supersededSlowRefreshDoesNotLeaveIsRefreshingStuckTrue() async throws {
        let backend = DeferredBackend()
        let controller = AntigravityRemoteControl(backend: backend)

        let slowRefresh = Task { await controller.refresh() }
        try await waitUntil { await backend.hasWaiter(for: "status") }
        #expect(controller.isRefreshing)

        // Superseded by setEnabled(true) before slow refresh completes.
        let enableTask = Task { await controller.setEnabled(true) }
        try await waitUntil { await backend.hasWaiter(for: "start") }
        #expect(!controller.isRefreshing)

        await backend.resume(
            "start",
            with: AntigravityRemoteControlCommandResult(stdout: "started\n", stderr: "", exitCode: 0)
        )
        try await waitUntil {
            await backend.recordedCalls().filter { $0.first == "status" }.count == 2
        }
        await backend.resumeLast(
            "status",
            with: AntigravityRemoteControlCommandResult(
                stdout: statusOutput(running: true, instanceName: "fresh-mac"),
                stderr: "",
                exitCode: 0
            )
        )
        await enableTask.value

        #expect(controller.status == .connected)
        #expect(!controller.isRefreshing)

        // Slow refresh finally resolves later: stays discarded and isRefreshing stays false.
        await backend.resume(
            "status",
            with: AntigravityRemoteControlCommandResult(
                stdout: statusOutput(running: false, instanceName: nil),
                stderr: "",
                exitCode: 0
            )
        )
        await slowRefresh.value
        #expect(controller.status == .connected)
        #expect(!controller.isRefreshing)
    }

    @Test func regeneratingPairingAndDisablingAvoidMidFlightCollapse() async throws {
        let backend = DeferredBackend()
        let controller = AntigravityRemoteControl(backend: backend)

        // Connect with 1 device.
        let initial = Task { await controller.refresh() }
        try await waitUntil { await backend.hasWaiter(for: "status") }
        await backend.resume(
            "status",
            with: AntigravityRemoteControlCommandResult(
                stdout: statusOutput(running: true, devices: ["1. Pixel 9 Pro (Connected)"]),
                stderr: "",
                exitCode: 0
            )
        )
        await initial.value

        // First pairing code arrives.
        let firstPair = Task { await controller.startPairing() }
        try await waitUntil { await backend.hasWaiter(for: "pair") }
        await backend.resume(
            "pair",
            with: AntigravityRemoteControlCommandResult(
                stdout: "Pairing code: AGY-FAKE-0001\nExpires in 10 minutes\n",
                stderr: "",
                exitCode: 0
            )
        )
        await firstPair.value
        #expect(controller.pairing?.code == "AGY-FAKE-0001")

        // Regenerate: keeps existing pairing visible while loading until replacement lands.
        let secondPair = Task { await controller.startPairing() }
        try await waitUntil { await backend.hasWaiter(for: "pair") }
        #expect(controller.isLoadingPairing)
        #expect(controller.pairing?.code == "AGY-FAKE-0001")
        await backend.resume(
            "pair",
            with: AntigravityRemoteControlCommandResult(
                stdout: "Pairing code: AGY-FAKE-0002\nExpires in 10 minutes\n",
                stderr: "",
                exitCode: 0
            )
        )
        await secondPair.value
        #expect(!controller.isLoadingPairing)
        #expect(controller.pairing?.code == "AGY-FAKE-0002")

        // Disabling keeps pairing visible while `stop` is in flight, then clears once stopped.
        let disableTask = Task { await controller.setEnabled(false) }
        try await waitUntil { await backend.hasWaiter(for: "stop") }
        #expect(controller.operation == .disabling)
        #expect(controller.pairing?.code == "AGY-FAKE-0002")

        await backend.resume(
            "stop",
            with: AntigravityRemoteControlCommandResult(stdout: "stopped\n", stderr: "", exitCode: 0)
        )
        try await waitUntil { await backend.hasWaiter(for: "status") }
        await backend.resume(
            "status",
            with: AntigravityRemoteControlCommandResult(
                stdout: statusOutput(running: false, instanceName: nil),
                stderr: "",
                exitCode: 0
            )
        )
        await disableTask.value
        #expect(controller.status == .disabled)
        #expect(controller.pairing == nil)
        #expect(controller.devices.isEmpty)
    }

    // MARK: - Live backend subprocess tests (never invokes `agy`)

    private func waitForProcessExit(_ pid: pid_t) async -> Bool {
        for _ in 0..<200 {
            if kill(pid, 0) == -1 && errno == ESRCH {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    private func readPID(from url: URL) -> pid_t? {
        guard let text = try? String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
            let raw = Int32(text), raw > 0 else {
            return nil
        }
        return raw
    }

    @Test func liveBackendCapturesStdoutStderrAndNonZeroExitCode() async throws {
        let ok = try await LiveAntigravityRemoteControlBackend.runCapturingOutput(
            "printf 'hello stdout\\n'; printf 'hello stderr\\n' >&2",
            timeout: .seconds(5)
        )
        #expect(ok.exitCode == 0)
        #expect(ok.stdout == "hello stdout\n")
        #expect(ok.stderr == "hello stderr\n")

        let failed = try await LiveAntigravityRemoteControlBackend.runCapturingOutput(
            "printf 'out\\n'; printf 'err\\n' >&2; exit 7",
            timeout: .seconds(5)
        )
        #expect(failed.exitCode == 7)
        #expect(failed.stdout == "out\n")
        #expect(failed.stderr == "err\n")
    }

    @Test func liveBackendTimeoutAndCancellationTerminateChildProcess() async throws {
        let tempDir = FileManager.default.temporaryDirectory
        let timeoutPIDFile = tempDir.appendingPathComponent("plume-ag-rc-timeout-\(UUID().uuidString).pid")
        let cancelPIDFile = tempDir.appendingPathComponent("plume-ag-rc-cancel-\(UUID().uuidString).pid")
        defer {
            try? FileManager.default.removeItem(at: timeoutPIDFile)
            try? FileManager.default.removeItem(at: cancelPIDFile)
        }

        // Timeout path: spawns a background child process (non-exec) so process-group
        // teardown is exercised end-to-end, and verifies that child PID exits.
        do {
            _ = try await LiveAntigravityRemoteControlBackend.runCapturingOutput(
                "sleep 30 & printf '%s\\n' \"$!\" > \(shellQuoted(timeoutPIDFile.path)); wait",
                timeout: .milliseconds(800)
            )
            Issue.record("Expected timeout error")
        } catch let error as LiveAntigravityRemoteControlBackend.BackendError {
            #expect(error == .timedOut)
        }
        let timeoutPID = try #require(readPID(from: timeoutPIDFile))
        #expect(await waitForProcessExit(timeoutPID))

        // Cancellation path: waits until background child PID is written, cancels,
        // and verifies the child process exits via process-group teardown.
        let cancelTask = Task {
            try await LiveAntigravityRemoteControlBackend.runCapturingOutput(
                "sleep 30 & printf '%s\\n' \"$!\" > \(shellQuoted(cancelPIDFile.path)); wait",
                timeout: .seconds(10)
            )
        }
        var cancelPID: pid_t?
        for _ in 0..<200 {
            if let pid = readPID(from: cancelPIDFile) {
                cancelPID = pid
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        let spawnedCancelPID = try #require(cancelPID)
        cancelTask.cancel()
        do {
            _ = try await cancelTask.value
            Issue.record("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        }
        #expect(await waitForProcessExit(spawnedCancelPID))
    }

    @Test func disableTransitionsToDisabledEvenIfConfirmationStatusFails() async {
        let backend = ScriptedBackend { args in
            switch args.first {
            case "start":
                return AntigravityRemoteControlCommandResult(stdout: "started\n", stderr: "", exitCode: 0)
            case "stop":
                return AntigravityRemoteControlCommandResult(stdout: "stopped\n", stderr: "", exitCode: 0)
            case "status":
                return AntigravityRemoteControlCommandResult(stdout: "", stderr: "daemon unreachable", exitCode: 1)
            default:
                return AntigravityRemoteControlCommandResult(stdout: "", stderr: "", exitCode: 1)
            }
        }
        let controller = AntigravityRemoteControl(backend: backend)
        await controller.setEnabled(true)
        #expect(controller.status == .connected)
        await controller.setEnabled(false)
        #expect(controller.status == .disabled)
        #expect(!controller.isAvailableForRemoteAccess)
        #expect(controller.operationError == nil)
    }

    @Test func staleRefreshCannotOverwriteNewerEnableAndDisableCancelsInFlightEnable() async throws {
        let backend = DeferredBackend()
        let controller = AntigravityRemoteControl(backend: backend)

        // Start a refresh, then start enabling before refresh returns.
        let staleRefresh = Task { await controller.refresh() }
        try await waitUntil { await backend.hasWaiter(for: "status") }

        let enableTask = Task { await controller.setEnabled(true) }
        try await waitUntil { await backend.hasWaiter(for: "start") }
        #expect(controller.operation == .enabling)
        #expect(controller.isAvailableForRemoteAccess)

        // Resolve stale refresh with disabled: must be ignored.
        await backend.resume(
            "status",
            with: AntigravityRemoteControlCommandResult(
                stdout: statusOutput(running: false, instanceName: nil),
                stderr: "",
                exitCode: 0
            )
        )
        await staleRefresh.value
        #expect(controller.operation == .enabling)

        // Now cancel enable by issuing disable while start is still in flight.
        let disableTask = Task { await controller.setEnabled(false) }
        try await waitUntil { await backend.hasWaiter(for: "stop") }

        await backend.resume(
            "stop",
            with: AntigravityRemoteControlCommandResult(stdout: "stopped\n", stderr: "", exitCode: 0)
        )
        try await waitUntil { await backend.hasWaiter(for: "status") }
        await backend.resume(
            "status",
            with: AntigravityRemoteControlCommandResult(
                stdout: statusOutput(running: false, instanceName: nil),
                stderr: "",
                exitCode: 0
            )
        )
        await disableTask.value

        // Late start reply must not undo disable.
        await backend.resume(
            "start",
            with: AntigravityRemoteControlCommandResult(stdout: "started\n", stderr: "", exitCode: 0)
        )
        await enableTask.value

        #expect(controller.status == .disabled)
        #expect(controller.operation == nil)
        #expect(!controller.isAvailableForRemoteAccess)
    }

    @Test func concurrentSameDirectionBulkTogglesCoalesceIntoOneCommand() async throws {
        let backend = DeferredBackend()
        let controller = AntigravityRemoteControl(backend: backend)

        let first = Task { await controller.setEnabled(true) }
        let second = Task { await controller.setEnabled(true) }
        try await waitUntil { await backend.hasWaiter(for: "start") }

        await backend.resume(
            "start",
            with: AntigravityRemoteControlCommandResult(stdout: "started\n", stderr: "", exitCode: 0)
        )
        try await waitUntil { await backend.hasWaiter(for: "status") }
        await backend.resume(
            "status",
            with: AntigravityRemoteControlCommandResult(
                stdout: statusOutput(running: true, instanceName: "bulk-mac"),
                stderr: "",
                exitCode: 0
            )
        )
        await first.value
        await second.value

        let calls = await backend.recordedCalls()
        #expect(calls == [["start", "--session"], ["status"]])
        #expect(controller.status == .connected)

        // Calling enable again when already connected is a no-op.
        await controller.setEnabled(true)
        #expect(await backend.recordedCalls() == [["start", "--session"], ["status"]])
    }

    @Test func pairingUnpairingAndBusinessOnlyGracefulDegradation() async {
        // Business flow: pair + unpair renumbers devices cleanly
        let businessBackend = FakeAntigravityRemoteControlBackend(server: .make(scenario: .connected))
        let business = AntigravityRemoteControl(backend: businessBackend)
        await business.refresh()
        #expect(business.devices.map(\.number) == [1, 2])

        await business.startPairing()
        #expect(business.pairing?.code == "AGY-FAKE-0001")
        #expect(business.pairing?.url?.absoluteString == "https://antigravity.google/remote/pair?code=AGY-FAKE-0001")
        #expect(business.operationError == nil)

        await business.unpairDevice(number: 1)
        #expect(business.devices == [
            AntigravityRemoteControl.Device(number: 1, displayName: "iPad Air", detail: "Idle"),
        ])

        // Personal flow: Business-only error degrades calmly with no alarming error
        let personalBackend = FakeAntigravityRemoteControlBackend(server: .make(scenario: .personal))
        let personal = AntigravityRemoteControl(backend: personalBackend)
        await personal.setEnabled(true)
        #expect(personal.status == .connected)

        await personal.startPairing()
        #expect(personal.pairingUnavailable)
        #expect(personal.pairing == nil)
        #expect(personal.operationError == nil)

        await personal.unpairDevice(number: 1)
        #expect(personal.unpairUnavailable)
        #expect(personal.operationError == nil)
    }

    @Test func errorRetentionClearsOnlyMatchingSourceAndBoundsLength() async {
        actor Mode {
            var failPair = true
            var failStatus = false
            func setFailPair(_ value: Bool) { failPair = value }
            func setFailStatus(_ value: Bool) { failStatus = value }
        }
        let mode = Mode()
        let backend = ScriptedBackend { args in
            switch args.first {
            case "status":
                if await mode.failStatus {
                    return AntigravityRemoteControlCommandResult(stdout: "", stderr: "status failed", exitCode: 1)
                }
                return AntigravityRemoteControlCommandResult(
                    stdout: """
                    Daemon status: running
                    Instance name: mac-1
                    Paired devices: none
                    """,
                    stderr: "",
                    exitCode: 0
                )
            case "pair":
                if await mode.failPair {
                    return AntigravityRemoteControlCommandResult(
                        stdout: "",
                        stderr: String(repeating: "x", count: 500),
                        exitCode: 1
                    )
                }
                return AntigravityRemoteControlCommandResult(
                    stdout: "Pairing code: AGY-FAKE-0001\n",
                    stderr: "",
                    exitCode: 0
                )
            default:
                return AntigravityRemoteControlCommandResult(stdout: "", stderr: "", exitCode: 0)
            }
        }
        let controller = AntigravityRemoteControl(backend: backend)
        await controller.refresh()
        await controller.startPairing()
        #expect(controller.operationError?.count == 401)
        #expect(controller.status == .connected)

        // Background status refresh must not wipe the pairing error
        await controller.refresh()
        #expect(controller.operationError?.count == 401)

        // Successful pairing clears the pairing error
        await mode.setFailPair(false)
        await controller.startPairing()
        #expect(controller.operationError == nil)
        #expect(controller.pairing?.code == "AGY-FAKE-0001")
    }

    @Test func refreshIfNeededThrottlesBackToBackStartupChecks() async throws {
        final class Clock: @unchecked Sendable {
            private let lock = NSLock()
            private var current = Date(timeIntervalSince1970: 1_000)
            func now() -> Date { lock.withLock { current } }
            func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
        }
        let clock = Clock()
        let backend = ScriptedBackend { _ in
            AntigravityRemoteControlCommandResult(
                stdout: "Daemon status: not running\nInstance name: not assigned yet.\n",
                stderr: "",
                exitCode: 0
            )
        }
        let controller = AntigravityRemoteControl(backend: backend, now: { clock.now() })

        controller.refreshIfNeeded()
        controller.refreshIfNeeded()
        try await waitUntil { await backend.recordedCalls().count == 1 }
        await Task.yield()
        #expect(await backend.recordedCalls().count == 1)

        clock.advance(6)
        controller.refreshIfNeeded()
        try await waitUntil { await backend.recordedCalls().count == 2 }
    }

    // MARK: - Integration tests

    @Test func remoteControlStatusMapsAntigravityStates() async {
        let erroredBackend = FakeAntigravityRemoteControlBackend(server: .make(scenario: .error))
        let erroredController = AntigravityRemoteControl(backend: erroredBackend)
        #expect(RemoteControlStatus(antigravity: erroredController) == .off)

        await erroredController.setEnabled(true)
        if case .failed(let message) = RemoteControlStatus(antigravity: erroredController) {
            #expect(message.contains("authentication required"))
        } else {
            Issue.record("Expected .failed status")
        }

        let liveBackend = FakeAntigravityRemoteControlBackend(
            server: .make(scenario: .connected, failingSubcommands: ["pair"])
        )
        let liveController = AntigravityRemoteControl(backend: liveBackend)
        await liveController.refresh()
        #expect(RemoteControlStatus(antigravity: liveController) == .on)

        // Pairing failure does not turn off a live host in the info pane status
        await liveController.startPairing()
        #expect(liveController.operationError != nil)
        #expect(RemoteControlStatus(antigravity: liveController) == .on)
    }

    @Test func sessionEndpointAndStayAwakeIntegrateWithAntigravitySession() async throws {
        let backend = FakeAntigravityRemoteControlBackend(server: .make(scenario: .default))
        let remote = AntigravityRemoteControl(backend: backend)
        let client1 = ACPClient(writeLine: { _ in true })
        let client2 = ACPClient(writeLine: { _ in true })
        let taskID = UUID()
        let tab1 = UUID()
        let tab2 = UUID()

        let session1 = AntigravitySession(tabID: tab1, taskID: taskID, client: client1, remoteControl: remote)
        let session2 = AntigravitySession(tabID: tab2, taskID: taskID, client: client2, remoteControl: remote)
        let manager = AgentSessionManager()
        manager.debugHold(session1)
        manager.debugHold(session2)
        defer { manager.closeAll() }

        #expect(RemoteControlStatus(session: session1) == .off)
        #expect(!session1.isRemotelyControlled)

        let endpoint1 = try #require(RemoteControlEndpoint(tab: nil, session: session1))
        let endpoint2 = try #require(RemoteControlEndpoint(tab: nil, session: session2))
        #expect(!endpoint1.isOn)

        await remote.setEnabled(true)
        #expect(RemoteControlStatus(session: session1) == .on)
        #expect(session1.isRemotelyControlled)
        #expect(session2.isRemotelyControlled)
        #expect(endpoint1.isOn)
        #expect(endpoint2.isOn)

        // Shared host produces one representative tab for Stay Awake and displays
        // a host-wide title rather than an arbitrary tab title.
        #expect(manager.remoteControlledTabs.count == 1)
        #expect(KeepAwakePanel.remoteControlHostTitle(for: session1) == "Antigravity Remote Control")
        #expect(KeepAwakePanel.remoteControlHostTitle(for: nil) == nil)

        // Exiting one session drops its own isRemotelyControlled while keeping the other live tab.
        session1.stop()
        #expect(!session1.isRemotelyControlled)
        #expect(RemoteControlEndpoint(tab: nil, session: session1) == nil)
        #expect(session2.isRemotelyControlled)
        #expect(manager.remoteControlledTabs.count == 1)
    }

    @Test func plumeSlashCommandsExposeAndParseRCForAntigravity() {
        let withLive = PlumeSlashCommand.commands(
            for: .antigravity,
            hasConversation: true,
            hasLiveSession: true,
            reportedNames: []
        )
        #expect(withLive.map(\.name) == ["rc", "add-dir"])
        #expect(withLive.first?.description == "Control Antigravity on this Mac from web or mobile")
        #expect(withLive.first?.argumentHint == "[name]")

        let withoutLive = PlumeSlashCommand.commands(
            for: .antigravity,
            hasConversation: false,
            hasLiveSession: false,
            reportedNames: []
        )
        #expect(withoutLive.map(\.name) == ["add-dir"])

        let shadowed = PlumeSlashCommand.commands(
            for: .antigravity,
            hasConversation: true,
            hasLiveSession: true,
            reportedNames: ["rc", "add-dir"]
        )
        #expect(shadowed.isEmpty)

        #expect(PlumeSlashCommand.parse("/rc", for: .antigravity) == .remoteControl(name: nil))
        #expect(PlumeSlashCommand.parse("/rc studio", for: .antigravity) == .remoteControl(name: "studio"))
        #expect(PlumeSlashCommand.parse("/add-dir /tmp", for: .antigravity) == .addDirectory(path: "/tmp"))
        #expect(PlumeSlashCommand.parse("/btw hi", for: .antigravity) == nil)
        #expect(PlumeSlashCommand.parse("/cd /tmp", for: .antigravity) == nil)
    }
}
