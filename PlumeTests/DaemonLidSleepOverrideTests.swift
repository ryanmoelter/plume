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

    /// A helper through 0.23.0-beta.3 reads the setting back before powerd has
    /// applied it, and keeps serving after the app updates.
    @Test func anOlderHelpersStaleReplyStillEngages() async {
        helper.script { $0.engageAnswers = [(false, nil)] }
        override.apply(true)
        await waitForObservedCondition { override.status != .ready }
        #expect(override.status == .engaged)
        await expectHeartbeat()
        #expect(helper.count(.engage) == 1)
    }

    @Test func aStaleReplyThatNeverComesTrueIsAFailure() async {
        helper.script {
            $0.engageAnswers = [(false, nil)]
            $0.state = false
        }
        override.apply(true)
        await waitForStatus(.engaged)
        scheduler.advance(by: DaemonLidSleepOverride.staleReplyCheckDelay)
        await waitForStatus(.unavailable("The sleep helper could not set the override."))
        await helper.waitFor(.release, count: 1)
    }

    @Test func aHoldThatEndsMidEngageIsReleased() async {
        override.apply(true)
        override.apply(false)
        await helper.waitFor(.release, count: 1)
        #expect(override.status == .ready)
    }

    /// The first engage's connection can die after a second one was asked for.
    @Test func anEarlierEngagesErrorLeavesTheLaterOneToBeReleased() async throws {
        let connection = HeldConnection()
        let override = makeOverride(connect: { connection })
        override.apply(true)
        override.apply(false)
        override.apply(true)
        connection.engages[0].fail()
        await runMainQueue()
        override.apply(false)
        #expect(connection.releaseCount == 2)
        override.apply(true)
        try #require(connection.engages.count == 3)
        connection.engages[2].reply(true, nil)
        await waitForObservedCondition { override.status == .engaged }
    }

    @Test func anEarlierEngagesReplyDoesNotEndTheLaterHold() async {
        let connection = HeldConnection()
        let override = makeOverride(connect: { connection })
        override.apply(true)
        override.apply(false)
        override.apply(true)
        connection.engages[0].reply(true, nil)
        await runMainQueue()
        #expect(override.status == .ready)
        connection.engages[1].reply(true, nil)
        await waitForObservedCondition { override.status == .engaged }
        #expect(connection.releaseCount == 1)
    }

    @Test func anEngageThatSucceedsWithNoHoldIsReleasedAgain() async {
        let connection = HeldConnection()
        let override = makeOverride(connect: { connection })
        override.apply(true)
        override.apply(false)
        connection.engages[0].reply(true, nil)
        await runMainQueue()
        #expect(connection.releaseCount == 2)
        #expect(override.status == .ready)
    }

    @Test func aFailedEngageShowsItsReasonAndIsRetried() async {
        helper.script { $0.engageAnswers = [(false, "powerd said no"), (false, "powerd said no")] }
        override.apply(true)
        await waitForStatus(.unavailable("powerd said no"))
        scheduler.advance(by: .seconds(1))
        await scheduler.waitUntilScheduled()
        #expect(helper.count(.engage) == 2)
        #expect(override.status == .unavailable("powerd said no"))
        scheduler.advance(by: .seconds(2))
        await waitForStatus(.engaged)
        await expectHeartbeat()
    }

    /// An older helper replies with the registry's value even when it refused,
    /// which another client's hold can make true.
    @Test func anErrorIsAFailureEvenWithSleepDisabled() async {
        helper.script { $0.engageAnswers = [(true, "powerd said no")] }
        override.apply(true)
        await waitForStatus(.unavailable("powerd said no"))
    }

    @Test func aFailureClearsWhenTheHoldEnds() async {
        helper.script { $0.engageAnswers = [(false, "powerd said no")] }
        override.apply(true)
        await waitForStatus(.unavailable("powerd said no"))
        override.apply(false)
        #expect(override.status == .ready)
        #expect(scheduler.pendingCount == 0)
    }

    /// XPC calls the error handler off the main thread.
    @Test func aHelperThatCannotBeReachedIsRetried() async {
        let unreachable = FakeHelperServer(interface: nil, exported: nil)
        let override = DaemonLidSleepOverride(
            isInert: false,
            service: ApprovedService(),
            connect: unreachable.connect,
            scheduler: scheduler
        )
        override.apply(true)
        await scheduler.waitUntilScheduled()
        #expect(override.status == .ready)
        withExtendedLifetime(unreachable) {}
    }

    /// Every retry past the cap waits the same time, so the last two show it.
    @Test(arguments: [(sleepHelperHeldByAnotherApp, 10), ("powerd said no", 60)] as [(String, Int)])
    func aRefusalIsRetriedSoonerThanAFailure(reason: String, cap: Int) async {
        helper.script { $0.engageAnswers = Array(repeating: (false, reason), count: 9) }
        override.apply(true)
        for attempt in 1...8 {
            await scheduler.waitUntilScheduled()
            #expect(helper.count(.engage) == attempt)
            scheduler.advance(by: .seconds(min(1 << (attempt - 1), cap)) - .milliseconds(1))
            #expect(scheduler.pendingCount == 1)
            scheduler.advance(by: .milliseconds(1))
            #expect(scheduler.pendingCount == 0)
        }
    }

    @Test func aRealFailureAfterRefusalsStartsItsOwnBackOff() async throws {
        helper.script {
            $0.engageAnswers = Array(repeating: (false, sleepHelperHeldByAnotherApp), count: 4) + [(false, "powerd said no")]
        }
        override.apply(true)
        for delay in [1, 2, 4, 8] {
            await scheduler.waitUntilScheduled()
            scheduler.advance(by: .seconds(delay))
        }
        await waitForStatus(.unavailable("powerd said no"))
        await scheduler.waitUntilScheduled()
        scheduler.advance(by: .seconds(1))
        try #require(scheduler.pendingCount == 0)
        await waitForStatus(.engaged)
    }

    private func makeOverride(connect: @escaping @Sendable () -> NSXPCConnection) -> DaemonLidSleepOverride {
        DaemonLidSleepOverride(
            isInert: false, service: ApprovedService(), connect: connect, scheduler: scheduler
        )
    }

    /// Lets the main-actor work that replies have already queued run first.
    private func runMainQueue() async {
        for _ in 0..<5 { await Task { @MainActor in }.value }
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

/// A connection whose engages are answered, or failed, in the order a test picks.
private nonisolated final class HeldConnection: NSXPCConnection, @unchecked Sendable {
    struct Engage: Sendable {
        let reply: @Sendable (Bool, String?) -> Void
        let fail: @Sendable () -> Void
    }

    private let calls = Mutex<(engages: [Engage], releases: Int)>(([], 0))
    var engages: [Engage] { calls.withLock { $0.engages } }
    var releaseCount: Int { calls.withLock { $0.releases } }

    override func resume() {}
    override func invalidate() {}

    override func remoteObjectProxyWithErrorHandler(_ handler: @escaping (any Error) -> Void) -> Any {
        nonisolated(unsafe) let handler = handler
        return Proxy(connection: self) { handler(CocoaError(.xpcConnectionInterrupted)) }
    }

    private final class Proxy: NSObject, SleepHelperProtocol {
        private let connection: HeldConnection
        private let fail: @Sendable () -> Void

        init(connection: HeldConnection, fail: @escaping @Sendable () -> Void) {
            self.connection = connection
            self.fail = fail
        }

        func setSleepDisabled(_ disabled: Bool, reply: @escaping @Sendable (Bool, String?) -> Void) {
            connection.calls.withLock { $0.engages.append(Engage(reply: reply, fail: fail)) }
        }

        func releaseOverride(sleepIfLidClosed: Bool, reply: @escaping @Sendable (Bool, String?) -> Void) {
            connection.calls.withLock { $0.releases += 1 }
            reply(false, nil)
        }

        func currentState(reply: @escaping @Sendable (Bool) -> Void) { reply(false) }
        func heartbeat(reply: @escaping @Sendable (Bool) -> Void) { reply(true) }
        func helperBuild(reply: @escaping @Sendable (String, String) -> Void) { reply("1", "") }
    }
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
