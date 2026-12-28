import Foundation
import ServiceManagement
import Synchronization
import Testing
@testable import Plume

/// Drives the app's side of the lid-closed override against a fake helper over
/// a real in-process XPC connection. Nothing here reaches launchd.
@MainActor
@Suite(.hangGuard)
struct DaemonLidSleepOverrideTests {
    private let helper = ScriptedHelper()
    private let scheduler = ManualTimeoutScheduler()
    private let server: FakeHelperServer
    private let override: DaemonLidSleepOverride

    init() {
        server = FakeHelperServer(interface: NSXPCInterface(with: SleepHelperProtocol.self), exported: helper)
        override = DaemonLidSleepOverride(
            isInert: false,
            service: ApprovedService(),
            connect: server.connect,
            scheduler: scheduler
        )
    }

    @Test func engagingStartsTheHeartbeat() async {
        override.apply(true)
        await waitForStatus(.engaged)
        await expectHeartbeat()
    }

    @Test func aLostLeaseIsAskedForAgain() async {
        helper.script { $0.heartbeatAnswers = [false] }
        override.apply(true)
        await waitForStatus(.engaged)
        scheduler.advance(by: .seconds(sleepHelperHeartbeatInterval))
        await helper.waitFor(.engage, count: 2)
    }

    private func expectHeartbeat() async {
        scheduler.advance(by: .seconds(sleepHelperHeartbeatInterval))
        await helper.waitFor(.heartbeat, count: 1)
    }

    private func waitForStatus(_ expected: LidSleepOverrideStatus) async {
        await waitForObservedCondition { override.status == expected }
    }
}

private final class ApprovedService: SleepHelperService {
    let status = SMAppService.Status.enabled
    func register() throws { Issue.record("a test registered the helper") }
    func unregister() throws { Issue.record("a test unregistered the helper") }
    func unregisterAndWait() async throws { Issue.record("a test unregistered the helper") }
}

private nonisolated final class ScriptedHelper: NSObject, SleepHelperProtocol {
    enum Call: Equatable { case engage, release, heartbeat, state }

    struct Script {
        /// Used in order; an exhausted script answers the way a healthy helper does.
        var engageAnswers: [(Bool, String?)] = []
        var heartbeatAnswers: [Bool] = []
        var state = true
    }

    private struct State {
        var script = Script()
        var calls: [Call] = []
        var waiters: [(id: UUID, call: Call, count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    }

    private let state = Mutex(State())

    func script(_ change: (inout sending Script) -> Void) {
        state.withLock { change(&$0.script) }
    }

    func count(_ call: Call) -> Int {
        state.withLock { state in state.calls.count { $0 == call } }
    }

    /// Returns once the helper has had `count` of these calls, or the task is
    /// cancelled.
    func waitFor(_ call: Call, count: Int) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let isReady = state.withLock { state in
                    if Task.isCancelled || state.calls.count(where: { $0 == call }) >= count { return true }
                    state.waiters.append((id, call, count, continuation))
                    return false
                }
                if isReady { continuation.resume() }
            }
        } onCancel: {
            let waiter = state.withLock { state in
                state.waiters.firstIndex { $0.id == id }.map { state.waiters.remove(at: $0).continuation }
            }
            waiter?.resume()
        }
    }

    private func record(_ call: Call) {
        let ready = state.withLock { state in
            state.calls.append(call)
            let seen = state.calls.count { $0 == call }
            let ready = state.waiters.filter { $0.call == call && $0.count <= seen }.map(\.continuation)
            state.waiters.removeAll { $0.call == call && $0.count <= seen }
            return ready
        }
        ready.forEach { $0.resume() }
    }

    func setSleepDisabled(_ disabled: Bool, reply: @escaping @Sendable (Bool, String?) -> Void) {
        let (now, error) = state.withLock { state -> (Bool, String?) in
            guard disabled, !state.script.engageAnswers.isEmpty else { return (disabled, nil) }
            return state.script.engageAnswers.removeFirst()
        }
        reply(now, error)
        record(disabled ? .engage : .release)
    }

    func releaseOverride(sleepIfLidClosed: Bool, reply: @escaping @Sendable (Bool, String?) -> Void) {
        reply(false, nil)
        record(.release)
    }

    func currentState(reply: @escaping @Sendable (Bool) -> Void) {
        reply(state.withLock { $0.script.state })
        record(.state)
    }

    func heartbeat(reply: @escaping @Sendable (Bool) -> Void) {
        reply(state.withLock { $0.script.heartbeatAnswers.isEmpty ? true : $0.script.heartbeatAnswers.removeFirst() })
        record(.heartbeat)
    }

    func helperBuild(reply: @escaping @Sendable (String, String) -> Void) { reply("1", "") }
}
