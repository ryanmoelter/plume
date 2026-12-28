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
    private let service = FakeHelperService()
    private let server: FakeHelperServer
    private let override: DaemonLidSleepOverride

    init() {
        server = FakeHelperServer(interface: NSXPCInterface(with: SleepHelperProtocol.self), exported: helper)
        override = DaemonLidSleepOverride(
            isInert: false,
            service: service,
            connect: server.connect,
            scheduler: scheduler,
            isSleepDisabled: { [helper] in helper.isSleepDisabled }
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
            service: service,
            connect: unreachable.connect,
            scheduler: scheduler,
            isSleepDisabled: { false }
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

    // MARK: - Removing the helper

    /// Unregistering kills the helper, and with it a release it has yet to get to.
    @Test func uninstallingWaitsForTheRelease() async {
        helper.script { $0.holdsReleases = true }
        override.apply(true)
        override.unregister()
        await helper.waitFor(.release, count: 2)
        override.apply(true)
        #expect(service.calls == [])
        #expect(helper.count(.engage) == 1)
        helper.answerHeldReleases()
        await waitForStatus(.notRegistered)
        #expect(service.calls == [.unregister])
        #expect(helper.count(.engage) == 1)
    }

    @Test func uninstallingAHelperThatNeverAnswersKeepsItWhileSleepIsDisabled() async {
        helper.script { $0.holdsReleases = true }
        override.apply(true)
        await waitForStatus(.engaged)
        override.unregister()
        await helper.waitFor(.release, count: 2)
        scheduler.advance(by: DaemonLidSleepOverride.removalReleaseTimeout)
        await waitForStatus(.kept(heldByAnotherApp: false))
        #expect(service.calls == [])
        helper.script { $0.holdsReleases = false }
        override.unregister()
        await waitForStatus(.notRegistered)
    }

    @Test func uninstallingAHelperThatNeverAnswersGoesAheadOnceSleepIsAllowed() async {
        helper.script {
            $0.holdsReleases = true
            $0.state = false
        }
        override.unregister()
        await helper.waitFor(.release, count: 1)
        #expect(service.calls == [])
        scheduler.advance(by: DaemonLidSleepOverride.removalReleaseTimeout)
        await waitForStatus(.notRegistered)
    }

    @Test func uninstallingUnderAnotherInstallsHoldKeepsTheHelper() async {
        helper.script {
            $0.releaseError = sleepHelperReleaseRefused
            $0.state = true
        }
        override.unregister()
        await waitForStatus(.kept(heldByAnotherApp: true))
        #expect(service.calls == [])
        override.refreshStatus()
        #expect(override.status == .kept(heldByAnotherApp: true))
        helper.script { $0.state = false }
        override.refreshStatus()
        #expect(override.status == .ready)
    }

    @Test func aHelperThatCannotClearTheSettingIsKept() async {
        helper.script {
            $0.releaseError = "powerd said no"
            $0.state = true
        }
        override.unregister()
        await waitForStatus(.kept(heldByAnotherApp: false))
        service.onRegister = { [helper] in helper.script { $0.releaseError = nil } }
        override.reinstall()
        await waitForStatus(.ready)
        #expect(service.calls == [.unregister, .register])
    }

    /// Another app can engage between the release and the unregister.
    @Test func anUninstallThatLeavesSleepDisabledSaysSo() async {
        service.onUnregister = { [helper] in helper.script { $0.state = true } }
        override.unregister()
        await waitForStatus(.sleepLeftDisabled(.noHelper))
    }

    @Test func aSecondUninstallOrRepairIsIgnoredDuringTheFirst() async throws {
        helper.script { $0.holdsReleases = true }
        override.unregister()
        await helper.waitFor(.release, count: 1)
        #expect(override.status == .changing(.uninstalling, sleepLeftDisabled: false))
        override.unregister()
        override.reinstall()
        await runMainQueue()
        for _ in 0..<5 { await askHelperForItsState() }
        try #require(helper.count(.release) == 1)
        helper.answerHeldReleases()
        await waitForStatus(.notRegistered)
        #expect(service.calls == [.unregister])
    }

    /// Dropping the connection fails the engage in flight, which must not
    /// start a recovery that blocks the next install.
    @Test func anEngageCutOffByAnUninstallDoesNotBlockInstalling() async {
        helper.script { $0.holdsEngages = true }
        override.apply(true)
        await helper.waitFor(.engage, count: 1)
        override.unregister()
        await waitForStatus(.notRegistered)
        // Gives the cut-off engage's error time to arrive.
        for _ in 0..<20 { await askHelperForItsState() }
        override.ensureRegistered()
        #expect(service.calls == [.unregister, .register])
        #expect(override.status == .ready)
    }

    @Test func reinstallingWaitsForTheReleaseThenEngagesAgain() async {
        helper.script { $0.holdsReleases = true }
        override.apply(true)
        override.reinstall()
        await helper.waitFor(.release, count: 1)
        #expect(service.calls == [])
        helper.answerHeldReleases()
        await helper.waitFor(.engage, count: 2)
        await waitForStatus(.engaged)
        #expect(service.calls == [.unregister, .register])
    }

    @Test func nothingEngagesWhileAReinstallWaits() async {
        helper.script { $0.holdsReleases = true }
        override.reinstall()
        await helper.waitFor(.release, count: 1)
        override.apply(true)
        var engagesBeforeRegistering: Int?
        service.onRegister = { [helper] in engagesBeforeRegistering = helper.count(.engage) }
        helper.answerHeldReleases()
        await waitForStatus(.engaged)
        #expect(engagesBeforeRegistering == 0)
        #expect(helper.count(.engage) == 1)
    }

    /// A reinstall is the repair for a helper that hangs, and the new one
    /// clears the override as it launches.
    @Test func reinstallingGoesAheadWithoutAnAnswer() async {
        helper.script { $0.holdsReleases = true }
        override.reinstall()
        await helper.waitFor(.release, count: 1)
        #expect(service.calls == [])
        await waitForCallback { resume in
            service.onRegister = resume
            scheduler.advance(by: DaemonLidSleepOverride.removalReleaseTimeout)
        }
        #expect(service.calls == [.unregister, .register])
    }

    @Test func aReinstallThatLeavesSleepDisabledWithNoHelperSaysSo() async {
        await leaveSleepDisabled()
        override.apply(true)
        override.refreshStatus()
        #expect(override.status == .sleepLeftDisabled(.noHelper))
    }

    @Test func aRepairThatLaunchdNeverLoadsSaysSleepIsStillOff() async {
        helper.script { $0.state = true }
        service.onRegister = { [service] in service.loaded = false }
        override.reinstall()
        #expect(override.status == .changing(.repairing, sleepLeftDisabled: false))
        await waitForStatus(.sleepLeftDisabled(.helperNotWorking))
    }

    @Test func aRepairWhoseHelperCannotClearTheSettingKeepsTheWarning() async {
        helper.script {
            $0.state = true
            $0.releaseError = "powerd said no"
        }
        override.reinstall()
        await waitForStatus(.sleepLeftDisabled(.helperNotWorking))
        helper.script { $0.state = false }
        scheduler.advance(by: DaemonLidSleepOverride.removalProblemCheckInterval)
        await waitForStatus(.ready)
    }

    @Test func aRepairThatAnotherAppEngagesUnderNamesIt() async {
        helper.script {
            $0.state = true
            $0.releaseError = sleepHelperReleaseRefused
        }
        override.reinstall()
        await waitForStatus(.sleepLeftDisabled(.heldByAnotherApp))
    }

    /// The other copy quit, and macOS then refused the helper's own release.
    @Test func aHoldThatIsNoLongerAnotherAppsOffersRepair() async {
        await leaveSleepDisabledByAnotherApp()
        helper.script { $0.releaseError = "powerd said no" }
        scheduler.advance(by: DaemonLidSleepOverride.removalProblemCheckInterval)
        await waitForStatus(.sleepLeftDisabled(.helperNotWorking))
    }

    @Test(arguments: [true, false])
    func checkingOnAnotherAppsHoldSleepsAShutLidUnlessWeWantIt(wantsHold: Bool) async {
        await leaveSleepDisabledByAnotherApp()
        if wantsHold {
            helper.script { $0.engageAnswers = Array(repeating: (true, sleepHelperHeldByAnotherApp), count: 3) }
            override.apply(true)
        }
        helper.script { $0.releaseError = "powerd said no" }
        // The first engage retry comes halfway to the check.
        await scheduler.waitUntilScheduled(wantsHold ? 2 : 1)
        scheduler.advance(by: .seconds(1))
        await scheduler.waitUntilScheduled(wantsHold ? 2 : 1)
        scheduler.advance(by: .seconds(1))
        await waitForStatus(.sleepLeftDisabled(.helperNotWorking))
        #expect(helper.lastSleepIfLidClosed == (!wantsHold && !ExternalDisplay.isConnected))
    }

    @Test func checkingOnAnotherAppsHoldNeverReleasesOurOwn() async {
        await leaveSleepDisabledByAnotherApp()
        helper.script { $0.holdsEngages = true }
        override.apply(true)
        await helper.waitFor(.engage, count: 1)
        let releases = helper.count(.release)
        scheduler.advance(by: DaemonLidSleepOverride.removalProblemCheckInterval)
        await runMainQueue()
        for _ in 0..<5 { await askHelperForItsState() }
        #expect(helper.count(.release) == releases)
    }

    @Test func installingClearsTheWarning() async {
        await leaveSleepDisabled()
        service.registerError = nil
        override.ensureRegistered()
        #expect(service.calls.last == .register)
        #expect(override.status == .changing(.installing, sleepLeftDisabled: true))
        await waitForStatus(.ready)
    }

    @Test func anInstallWhoseHelperCannotClearTheSettingKeepsTheWarning() async {
        await leaveSleepDisabled()
        service.registerError = nil
        helper.script { $0.releaseError = "powerd said no" }
        override.ensureRegistered()
        await waitForStatus(.sleepLeftDisabled(.helperNotWorking))
    }

    @Test func anInstallThatIsRefusedKeepsTheWarning() async {
        await leaveSleepDisabled()
        override.ensureRegistered()
        #expect(override.status == .sleepLeftDisabled(.installRefused))
    }

    @Test func theWarningClearsOnceSleepIsAllowed() async {
        await leaveSleepDisabled()
        helper.script { $0.state = false }
        override.refreshStatus()
        #expect(override.status == .notRegistered)
    }

    @Test func aReinstallThatNeedsApprovalWithSleepDisabledSaysSo() async {
        helper.script { $0.state = true }
        service.statusOnceRegistered = .requiresApproval
        override.reinstall()
        await waitForStatus(.sleepLeftDisabled(.needsApproval))
        service.status = .enabled
        override.refreshStatus()
        await waitForStatus(.ready)
    }

    @Test func aReinstallThatNeedsApprovalWithSleepAllowedOnlyAsksForIt() async {
        service.statusOnceRegistered = .requiresApproval
        override.reinstall()
        await waitForStatus(.needsApproval)
    }

    // MARK: - A helper launchd has not loaded

    @Test(arguments: [true, false])
    func aReregisterLeavesOurOwnHoldAlone(isEngaged: Bool) async throws {
        let connection = HeldConnection()
        service.holdsLoadChecks = true
        let override = makeOverride(connect: { connection }, isSleepDisabled: true, reregistersUnloadedHelper: true)
        override.apply(true)
        if isEngaged {
            connection.engages[0].reply(true, nil)
            await waitForObservedCondition { override.status == .engaged }
        }
        for loaded in [false, false, true] { await service.nextLoadCheck()?.resume(returning: loaded) }
        await runMainQueue()
        #expect(service.calls == [.register])
        #expect(connection.releaseCount == 0)
        if !isEngaged { connection.engages[0].reply(true, nil) }
        await waitForObservedCondition { override.status == .engaged }
        #expect(connection.releaseCount == 0)
    }

    @Test(arguments: [true, false])
    func aFailedEngageWaitsForAReregisterUnderWay(failsBeforeItStarts: Bool) async throws {
        let connection = HeldConnection()
        service.holdsLoadChecks = true
        let override = makeOverride(connect: { connection }, isSleepDisabled: true, reregistersUnloadedHelper: true)
        override.apply(true)
        let atLaunch = try #require(await service.nextLoadCheck())
        var afterFailure: CheckedContinuation<Bool?, Never>?
        if failsBeforeItStarts {
            connection.engages[0].fail()
            afterFailure = await service.nextLoadCheck()
        }
        atLaunch.resume(returning: false)
        let inReregister = try #require(await service.nextLoadCheck())
        if failsBeforeItStarts {
            afterFailure?.resume(returning: false)
        } else {
            connection.engages[0].fail()
        }
        await runMainQueue()
        scheduler.advance(by: .seconds(1))
        await runMainQueue()
        #expect(connection.engages.count == 1)
        inReregister.resume(returning: false)
        await service.nextLoadCheck()?.resume(returning: true)
        await runMainQueue()
        scheduler.advance(by: .seconds(1))
        await runMainQueue()
        try #require(connection.engages.count == 2)
        connection.engages[1].reply(true, nil)
        await waitForObservedCondition { override.status == .engaged }
    }

    private func makeOverride(
        connect: @escaping @Sendable () -> NSXPCConnection,
        isSleepDisabled: Bool = false,
        reregistersUnloadedHelper: Bool = false
    ) -> DaemonLidSleepOverride {
        DaemonLidSleepOverride(
            isInert: false,
            service: service,
            connect: connect,
            scheduler: scheduler,
            isSleepDisabled: { isSleepDisabled },
            reregistersUnloadedHelper: reregistersUnloadedHelper
        )
    }

    /// Lets the main-actor work that replies have already queued run first.
    private func runMainQueue() async {
        for _ in 0..<5 { await Task { @MainActor in }.value }
    }

    private func leaveSleepDisabled() async {
        helper.script { $0.state = true }
        service.registerError = CocoaError(.featureUnsupported)
        override.reinstall()
        await waitForStatus(.sleepLeftDisabled(.noHelper))
    }

    private func leaveSleepDisabledByAnotherApp() async {
        helper.script {
            $0.state = true
            $0.releaseError = sleepHelperReleaseRefused
        }
        override.reinstall()
        await waitForStatus(.sleepLeftDisabled(.heldByAnotherApp))
    }

    private func askHelperForItsState() async {
        let connection = server.connect()
        connection.resume()
        defer { connection.invalidate() }
        await waitForCallback { resume in
            let proxy = connection.remoteObjectProxyWithErrorHandler { @Sendable _ in resume() }
            (proxy as? any SleepHelperProtocol)?.currentState { _ in resume() }
        }
    }

    private func expectHeartbeat() async {
        scheduler.advance(by: .seconds(sleepHelperHeartbeatInterval))
        await helper.waitFor(.heartbeat, count: 1)
    }

    private func waitForStatus(_ expected: LidSleepOverrideStatus) async {
        await waitForObservedCondition { override.status == expected }
    }
}

private final class FakeHelperService: SleepHelperService {
    enum Call: Equatable { case register, unregister }

    var status = SMAppService.Status.enabled
    var statusOnceRegistered = SMAppService.Status.enabled
    private(set) var calls: [Call] = []
    var registerError: (any Error)?
    var loaded: Bool? = true
    var onRegister: () -> Void = {}
    var onUnregister: () -> Void = {}
    /// Whether each `isLoaded` waits for a test to answer it.
    var holdsLoadChecks = false
    private let heldLoadChecks = AsyncStream.makeStream(of: CheckedContinuation<Bool?, Never>.self)

    func register() throws {
        calls.append(.register)
        defer { onRegister() }
        if let registerError { throw registerError }
        status = statusOnceRegistered
    }

    func unregister() throws {
        calls.append(.unregister)
        defer { onUnregister() }
        status = .notRegistered
    }

    func unregisterAndWait() async throws { try unregister() }

    func isLoaded() async -> Bool? {
        guard holdsLoadChecks else { return loaded }
        return await withCheckedContinuation { _ = heldLoadChecks.continuation.yield($0) }
    }

    func nextLoadCheck() async -> CheckedContinuation<Bool?, Never>? {
        for await check in heldLoadChecks.stream { return check }
        return nil
    }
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

private nonisolated final class ScriptedHelper: NSObject, SleepHelperProtocol, Sendable {
    enum Call: Equatable { case engage, release, heartbeat, state }

    struct Script {
        /// Used in order; an exhausted script answers the way a healthy helper does.
        var engageAnswers: [(Bool, String?)] = []
        var heartbeatAnswers: [Bool] = []
        /// Whether sleep is disabled, as the helper and the registry report
        /// it. Nil follows the engages and releases the helper answered.
        var state: Bool?
        var releaseError: String?
        var holdsReleases = false
        var holdsEngages = false
    }

    private struct State {
        var script = Script()
        var isDisabled = false
        var lastSleepIfLidClosed: Bool?
        var calls: [Call] = []
        var heldReleases: [@Sendable (Bool, String?) -> Void] = []
        var heldEngages: [@Sendable (Bool, String?) -> Void] = []
        var waiters: [(id: UUID, call: Call, count: Int, continuation: CheckedContinuation<Void, Never>)] = []
        var reportsDisabled: Bool { script.state ?? isDisabled }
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
        let answer = state.withLock { state -> (Bool, String?)? in
            if disabled, state.script.holdsEngages {
                state.heldEngages.append(reply)
                return nil
            }
            let answer = disabled && !state.script.engageAnswers.isEmpty
                ? state.script.engageAnswers.removeFirst() : (disabled, nil)
            if answer.1 == nil { state.isDisabled = disabled }
            return answer
        }
        if let answer { reply(answer.0, answer.1) }
        record(disabled ? .engage : .release)
    }

    func releaseOverride(sleepIfLidClosed: Bool, reply: @escaping @Sendable (Bool, String?) -> Void) {
        let answer = state.withLock { state -> (Bool, String?)? in
            state.lastSleepIfLidClosed = sleepIfLidClosed
            if state.script.holdsReleases {
                state.heldReleases.append(reply)
                return nil
            }
            if state.script.releaseError == nil { state.isDisabled = false }
            return (state.reportsDisabled, state.script.releaseError)
        }
        if let answer { reply(answer.0, answer.1) }
        record(.release)
    }

    func answerHeldReleases() {
        let held = state.withLock { state in
            defer { state.heldReleases = [] }
            state.isDisabled = false
            return state.heldReleases
        }
        held.forEach { $0(false, nil) }
    }

    var isSleepDisabled: Bool { state.withLock { $0.reportsDisabled } }
    var lastSleepIfLidClosed: Bool? { state.withLock { $0.lastSleepIfLidClosed } }

    func currentState(reply: @escaping @Sendable (Bool) -> Void) {
        reply(state.withLock { $0.reportsDisabled })
        record(.state)
    }

    func heartbeat(reply: @escaping @Sendable (Bool) -> Void) {
        reply(state.withLock { $0.script.heartbeatAnswers.isEmpty ? true : $0.script.heartbeatAnswers.removeFirst() })
        record(.heartbeat)
    }

    func helperBuild(reply: @escaping @Sendable (String, String) -> Void) { reply("1", "") }
}
