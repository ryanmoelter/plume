#if DEBUG
import Foundation
import os
import ServiceManagement
import Synchronization

/// Stands in for the sleep helper, launchd and the Mac's sleep setting, so the
/// Keep Awake controls can be driven without touching any of them. Picked by
/// `PLUME_FAKE_SLEEP_HELPER`:
///
/// - `1`: a helper that works.
/// - `held-by-another-app`: another copy of Plume holds the override, so
///   Uninstall is called off.
/// - `stuck`: macOS won't turn the setting off, so Uninstall is called off, and
///   Repair installs a helper that works.
/// - `register-refused`: like `stuck`, but macOS refuses to register the helper
///   again, so Repair leaves the Mac unable to sleep.
/// - `needs-approval`: like `stuck`, but the helper needs approval again after
///   Repair, which never comes.
/// - `repair-not-loaded`: like `stuck`, but launchd never loads the helper that
///   Repair registers.
/// - `repair-stays-stuck`: like `stuck`, and the helper from Repair can't turn
///   the setting off either.
/// - `taken-over`: like `stuck`, but another copy of Plume holds the override
///   as soon as Repair is done.
/// - `slow`: like `stuck`, but removing the helper takes 20 seconds, to look at
///   the controls while Repair runs.
final class FakeSleepHelper: SleepHelperService {
    enum Scenario: String, CaseIterable {
        case working = "1"
        case heldByAnotherApp = "held-by-another-app"
        case stuck
        case registerRefused = "register-refused"
        case needsApproval = "needs-approval"
        case repairNotLoaded = "repair-not-loaded"
        case repairStaysStuck = "repair-stays-stuck"
        case takenOver = "taken-over"
        case slow
    }

    private let scenario: Scenario
    private let helper = FakeHelperProcess()
    private(set) var status = SMAppService.Status.enabled

    init(scenario: Scenario) {
        self.scenario = scenario
        switch scenario {
        case .working: break
        case .heldByAnotherApp: helper.engageForAnotherApp()
        case .stuck, .registerRefused, .needsApproval, .repairNotLoaded, .repairStaysStuck, .takenOver, .slow:
            helper.stickSleepDisabled()
        }
    }

    /// An override that reaches only this fake, or nil when the launch asked for none.
    static func overrideFromEnvironment(
        _ environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> DaemonLidSleepOverride? {
        environment["PLUME_FAKE_SLEEP_HELPER"].flatMap(Scenario.init).map { FakeSleepHelper(scenario: $0).makeOverride() }
    }

    func makeOverride(
        scheduler: any TimeoutScheduler = DispatchTimeoutScheduler(queue: .main)
    ) -> DaemonLidSleepOverride {
        DaemonLidSleepOverride(
            isInert: false,
            service: self,
            connect: { [helper] in helper.connect() },
            scheduler: scheduler,
            isSleepDisabled: { [helper] in helper.readSleepDisabled() ?? false }
        )
    }

    // MARK: - SleepHelperService

    func register() throws {
        switch scenario {
        case .registerRefused:
            throw CocoaError(.featureUnsupported)
        case .needsApproval:
            status = .requiresApproval
        case .repairNotLoaded:
            status = .enabled
        case .repairStaysStuck:
            helper.launch(canTurnSleepOn: false)
            status = .enabled
        case .takenOver:
            helper.launch()
            helper.engageForAnotherApp()
            status = .enabled
        case .working, .heldByAnotherApp, .stuck, .slow:
            helper.launch()
            status = .enabled
        }
    }

    func unregister() throws {
        helper.quit()
        status = .notRegistered
    }

    func unregisterAndWait() async throws {
        if scenario == .slow { try await Task.sleep(for: .seconds(20)) }
        try unregister()
    }

    func isLoaded() async -> Bool? { helper.isRunning }
}

/// The helper and the Mac it runs on. The lease is the real helper's.
private nonisolated final class FakeHelperProcess: NSObject, NSXPCListenerDelegate, SleepHelperSystem, @unchecked Sendable {
    private struct State {
        var isRunning = true
        var isSleepDisabled = false
        var refusesWrites = false
    }

    private let state = Mutex(State())
    private let listener = NSXPCListener.anonymous()
    /// Set once, in `init`, since it needs `self`.
    private var lease: SleepHelperLease!

    override init() {
        super.init()
        lease = SleepHelperLease(
            system: self,
            scheduler: NeverScheduler(),
            log: Logger(subsystem: "com.ryanmoelter.Plume", category: "fake-sleep-helper")
        )
        listener.delegate = self
        listener.resume()
    }

    var isRunning: Bool { state.withLock { $0.isRunning } }

    /// Returns once the lease is held, so the setting can't read off in between.
    func engageForAnotherApp() {
        let isHeld = DispatchSemaphore(value: 0)
        lease.engage(for: .init(connection: ObjectIdentifier(self), process: 1)) { _, _ in isHeld.signal() }
        isHeld.wait()
    }

    func stickSleepDisabled() {
        state.withLock {
            $0.isSleepDisabled = true
            $0.refusesWrites = true
        }
    }

    func launch(canTurnSleepOn: Bool = true) {
        state.withLock {
            $0.isRunning = true
            $0.refusesWrites = !canTurnSleepOn
        }
        lease.release(for: nil, reason: "launch sweep")
    }

    func quit() { state.withLock { $0.isRunning = false } }

    func connect() -> NSXPCConnection {
        let connection = NSXPCConnection(listenerEndpoint: listener.endpoint)
        connection.remoteObjectInterface = NSXPCInterface(with: SleepHelperProtocol.self)
        return connection
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard isRunning else { return false }
        connection.exportedInterface = NSXPCInterface(with: SleepHelperProtocol.self)
        connection.exportedObject = Session(helper: self, connection: connection)
        connection.resume()
        return true
    }

    // MARK: - SleepHelperSystem

    func readSleepDisabled() -> Bool? { state.withLock { $0.isSleepDisabled } }

    func writeSleepDisabled(_ disabled: Bool) -> kern_return_t {
        state.withLock {
            guard !$0.refusesWrites else { return KERN_FAILURE }
            $0.isSleepDisabled = disabled
            return KERN_SUCCESS
        }
    }

    var isLidClosed: Bool { false }
    var isOnBattery: Bool { false }
    func requestSleep() -> kern_return_t { KERN_SUCCESS }
    func wait(_ seconds: TimeInterval) {}

    private final class Session: NSObject, SleepHelperProtocol {
        private let helper: FakeHelperProcess
        private let id: SleepHelperLease.Client

        init(helper: FakeHelperProcess, connection: NSXPCConnection) {
            self.helper = helper
            id = .init(connection: ObjectIdentifier(connection), process: getpid())
        }

        func setSleepDisabled(_ disabled: Bool, reply: @escaping @Sendable (Bool, String?) -> Void) {
            if disabled {
                helper.lease.engage(for: id, reply: reply)
            } else {
                helper.lease.release(for: id, reason: "client asked", reply: reply)
            }
        }

        func releaseOverride(sleepIfLidClosed: Bool, reply: @escaping @Sendable (Bool, String?) -> Void) {
            helper.lease.release(for: id, reason: "client asked", sleepIfLidClosed: sleepIfLidClosed, reply: reply)
        }

        func currentState(reply: @escaping @Sendable (Bool) -> Void) { reply(helper.readSleepDisabled() ?? false) }
        func heartbeat(reply: @escaping @Sendable (Bool) -> Void) { helper.lease.heartbeat(from: id, reply: reply) }

        func helperBuild(reply: @escaping @Sendable (String, String) -> Void) {
            reply(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "", Bundle.main.bundlePath)
        }
    }
}

/// Nothing here crashes or lapses, so a scenario stays as it is however long
/// it takes to look at.
private nonisolated struct NeverScheduler: TimeoutScheduler {
    func schedule(after delay: Duration, _ action: @escaping @Sendable () -> Void) -> @Sendable () -> Void { {} }
}
#endif
