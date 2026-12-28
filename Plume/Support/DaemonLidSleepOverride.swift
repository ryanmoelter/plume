import AppKit
import Foundation
import Observation
import os
import ServiceManagement

/// Drives `PlumeSleepHelper`, the root LaunchDaemon that flips `SleepDisabled`.
///
/// The helper owns crash safety (it clears the override when this connection
/// dies or its lease lapses), so this side only has to keep the lease renewed
/// while the override is wanted and re-engage after the helper restarts.
@MainActor
@Observable
final class DaemonLidSleepOverride: LidSleepOverride {
    private(set) var status: LidSleepOverrideStatus = .notRegistered

    @ObservationIgnored private let service: any SleepHelperService
    @ObservationIgnored private let connect: @Sendable () -> NSXPCConnection
    @ObservationIgnored private let scheduler: any TimeoutScheduler
    @ObservationIgnored private let isSleepDisabled: @Sendable () -> Bool
    @ObservationIgnored private lazy var registrar = ServiceRegistrar(service: service)
    @ObservationIgnored private var connection: NSXPCConnection?
    @ObservationIgnored private var cancelHeartbeat: (@Sendable () -> Void)?
    @ObservationIgnored private var cancelStaleReplyCheck: (@Sendable () -> Void)?
    /// Bumped when a lease starts or ends, so a heartbeat or reply from an
    /// earlier lease is ignored.
    @ObservationIgnored private var leaseNumber = 0
    @ObservationIgnored private var approvalPoll: Timer?
    @ObservationIgnored private var activationObserver: (any NSObjectProtocol)?
    @ObservationIgnored private var wantsEngaged = false
    @ObservationIgnored private var isEngaged = false
    /// The engage whose answer still counts. A reply or error from any other
    /// belongs to a hold that has ended.
    @ObservationIgnored private var pendingEngage: Int?
    @ObservationIgnored private var engageNumber = 0
    private var engagePending: Bool { pendingEngage != nil }
    @ObservationIgnored private var probePending = false
    @ObservationIgnored private var retryPolicy = SleepHelperRetryPolicy()
    /// Why the helper, though it answers, could not engage, until an engage
    /// works or the hold ends.
    @ObservationIgnored private var engageFailure: String?
    @ObservationIgnored private var engageFailureCount = 0
    @ObservationIgnored private var cancelRetry: (@Sendable () -> Void)?
    /// Set from a failed engage until its retry is scheduled, and through a
    /// reinstall, so nothing engages while launchd is being asked or changed.
    @ObservationIgnored private var isRecovering = false
    /// The latest re-register of a helper launchd had not loaded.
    @ObservationIgnored private var reregistration: Task<Void, Never>?
    /// Kept until sleep is allowed again or a helper engages, so a status
    /// read can't replace the warning.
    @ObservationIgnored private var removalProblem: RemovalProblem?
    @ObservationIgnored private var cancelRemovalProblemCheck: (@Sendable () -> Void)?
    /// The install, uninstall or repair under way. The next one waits for it.
    @ObservationIgnored private var change: SleepHelperChange?
    /// Bumped by uninstall and reinstall. Recovery work that suspended across
    /// one checks it on resuming, so it never re-registers a helper the user
    /// removed or races a reinstall.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var versionPolicy = SleepHelperVersionPolicy(
        appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        appBundlePath: Bundle.main.bundlePath
    )
    @ObservationIgnored private var deferredCheckTimer: Timer?
    @ObservationIgnored private var lastRelease: Date?
    @ObservationIgnored private var lastReadingSawOverride = false
    @ObservationIgnored private var reachability = SleepHelperReachabilityCheck()

    /// The daemon's designated identity, so a process squatting on the Mach
    /// service name cannot impersonate it.
    private nonisolated static let helperRequirement =
        "anchor apple generic and certificate leaf[subject.OU] = \"\(sleepHelperTeamID)\""
        + " and identifier \"\(sleepHelperServiceName)\""

    /// The test host is the Debug app, and launchd has one job for every
    /// Plume install, so a test run must never re-register it on its own.
    private static let changesRegistrationOnItsOwn =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
        && NSClassFromString("XCTestCase") == nil

    @ObservationIgnored private let isInert: Bool
    @ObservationIgnored private let reregistersUnloadedHelper: Bool

    convenience init() {
        self.init(
            isInert: !SleepHelperRegistrationGate.allowsRegistrationInThisProcess,
            service: SMAppService.daemon(plistName: sleepHelperPlistName),
            connect: { Self.makeConnection() },
            scheduler: DispatchTimeoutScheduler(queue: .main),
            isSleepDisabled: { rootDomainFlag("SleepDisabled") ?? false }
        )
    }

    init(
        isInert: Bool,
        service: any SleepHelperService,
        connect: @escaping @Sendable () -> NSXPCConnection,
        scheduler: any TimeoutScheduler,
        isSleepDisabled: @escaping @Sendable () -> Bool,
        reregistersUnloadedHelper: Bool = changesRegistrationOnItsOwn
    ) {
        self.isInert = isInert
        self.reregistersUnloadedHelper = reregistersUnloadedHelper
        self.service = service
        self.connect = connect
        self.scheduler = scheduler
        self.isSleepDisabled = isSleepDisabled
        if isInert {
            status = .unavailable(SleepHelperRegistrationGate.disabledReason)
            return
        }
        readStatus()
        if status == .ready, reregistersUnloadedHelper {
            let generation = generation
            Task { await reregisterIfNotLoaded(generation: generation) }
        }
        // Approval happens in System Settings, so coming back to Plume is the
        // moment the status is most likely to have changed.
        activationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshStatus() }
        }
    }

    // MARK: - LidSleepOverride

    /// With no hold wanting the helper, nothing else retries it, so an
    /// unresponsive helper is asked again here, on the user's return.
    func refreshStatus() {
        guard !isInert else { return }
        readStatus()
        // Only a helper that failed an engage is re-asked here. One that failed
        // `verifyReachable` waits for the next opening, so app activation never
        // makes launchd respawn a broken daemon.
        if retryPolicy.isUnresponsive, !wantsEngaged { checkResponsive() }
    }

    func verifyReachable() {
        guard !isInert,
              reachability.beginCheck(
                  serviceEnabled: service.status == .enabled,
                  isEngaged: isEngaged || engagePending,
                  isRecovering: isRecovering
              )
        else { return }
        let generation = generation
        Task {
            let reading = await SleepHelperVersionQuery.ask(
                timeout: 5,
                connect: connect,
                legacyBundlePath: { nil }
            )
            guard generation == self.generation else {
                reachability.abandonCheck()
                return
            }
            reachability.record(reading.answer)
            if reachability.isUnreachable {
                Log.app.error("Sleep helper is registered but did not answer")
            }
            readStatus()
        }
    }

    func ensureRegistered() {
        guard !isInert, change == nil else { return }
        // A re-register passes through notRegistered and owns the registration until it ends.
        guard status.isNotInstalled, !isRecovering else { return }
        do {
            try service.register()
            versionPolicy.recordManualReinstall()
            Log.app.notice("Registered the sleep helper")
        } catch {
            // A daemon's first registration reports "Operation not permitted"
            // and lands in requiresApproval; that is the approval flow, not a
            // failure. Anything else surfaces through the status read below.
            Log.app.notice("Sleep helper registration: \(error.localizedDescription, privacy: .public)")
        }
        if removalProblem != nil {
            let isRefused = service.status == .notRegistered || service.status == .notFound
            removalProblem = .noHelper(installRefused: isRefused)
        }
        readStatus()
        if status == .notRegistered {
            set(.unavailable("macOS refused to register the sleep helper."))
        }
    }

    func unregister() {
        guard !isInert, change == nil, !status.isNotInstalled else { return }
        change = .uninstalling
        apply(false)
        stopDeferredCheck()
        resetRecovery()
        isRecovering = true
        readStatus()
        Task {
            let release = await askForRelease()
            dropConnection()
            var failure: (any Error)?
            if case .stillDisabled(let heldByAnotherApp) = release {
                removalProblem = .kept(heldByAnotherApp: heldByAnotherApp)
                Log.app.error("Sleep helper kept: sleep is still disabled (held by another app: \(heldByAnotherApp))")
            } else {
                do {
                    // Waits for the helper to exit, so nothing engages it after the check below.
                    try await service.unregisterAndWait()
                    Log.app.notice("Sleep helper unregistered")
                    noteSleepLeftDisabled(.noHelper(installRefused: false))
                } catch {
                    failure = error
                    Log.app.error("Sleep helper unregister failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            finishChange()
            if let failure {
                set(.unavailable("macOS refused to remove the sleep helper: \(failure.localizedDescription)"))
            }
        }
    }

    func reinstall() {
        guard !isInert, change == nil else { return }
        change = .repairing
        versionPolicy.recordManualReinstall()
        stopDeferredCheck()
        resetRecovery()
        isEngaged = false
        stopHeartbeat()
        isRecovering = true
        readStatus()
        let generation = generation
        Task {
            // Goes ahead whatever the answer: a reinstall is the repair for a
            // helper that hangs, and a new helper clears the override as it launches.
            _ = await askForRelease()
            dropConnection()
            await reregister(generation: generation)
            finishChange()
            // A repair only shows as working once the new helper answers.
            if status == .ready { verifyReachable() }
        }
    }

    private func finishChange() {
        change = nil
        isRecovering = false
        readStatus()
    }

    func apply(_ engaged: Bool) {
        guard !isInert else { return }
        wantsEngaged = engaged
        if engaged {
            guard service.status == .enabled else {
                readStatus()
                return
            }
            engage()
        } else {
            disengage()
        }
    }

    private func readStatus() {
        if removalProblem != nil, !isSleepDisabled() { removalProblem = nil }
        checkRemovalProblemAgainLater()
        if let change {
            set(.changing(change, sleepLeftDisabled: removalProblem != nil))
            return
        }
        switch service.status {
        // A daemon that has never been registered reads `.notFound`; `.notRegistered`
        // only appears after an unregister. Both mean "register me".
        case .notRegistered, .notFound:
            if case .noHelper(installRefused: true) = removalProblem {
                set(.sleepLeftDisabled(.installRefused))
            } else {
                set(removalProblem == nil ? .notRegistered : .sleepLeftDisabled(.noHelper))
            }
            stopApprovalPoll()
        case .requiresApproval:
            set(removalProblem == nil ? .needsApproval : .sleepLeftDisabled(.needsApproval))
            startApprovalPoll()
        case .enabled:
            if case .noHelper = removalProblem, !isRecovering {
                stopApprovalPoll()
                waitForNewHelper()
                return
            }
            if let removalProblem, !isEngaged {
                set(removalProblem.status)
            } else if retryPolicy.isUnresponsive || reachability.isUnreachable {
                set(.unresponsive)
            } else if isEngaged {
                set(.engaged)
            } else if let engageFailure {
                set(.unavailable(engageFailure))
            } else {
                set(.ready)
            }
            stopApprovalPoll()
            if wantsEngaged, !isEngaged { engage() }
            if !retryPolicy.isUnresponsive { checkVersionIfNeeded() }
        @unknown default:
            set(.unavailable("Unknown helper state \(service.status.rawValue)."))
        }
    }

    // MARK: - Removing

    /// Outlasts the two seconds the helper can spend on an engage before it
    /// gets to the release, and the two it can spend on the release.
    nonisolated static let removalReleaseTimeout: Duration = .seconds(5)

    private enum RemovalProblem {
        case noHelper(installRefused: Bool)
        case helperNotWorking
        case heldByAnotherApp
        case kept(heldByAnotherApp: Bool)

        /// What it reads as while a helper is registered.
        var status: LidSleepOverrideStatus {
            switch self {
            case .noHelper, .helperNotWorking: .sleepLeftDisabled(.helperNotWorking)
            case .heldByAnotherApp: .sleepLeftDisabled(.heldByAnotherApp)
            case .kept(let heldByAnotherApp): .kept(heldByAnotherApp: heldByAnotherApp)
            }
        }
    }

    /// The setting changes without telling anyone: another copy quits, or the
    /// helper's own retry succeeds.
    nonisolated static let removalProblemCheckInterval: Duration = .seconds(2)

    private struct ReleaseAnswer: Sendable {
        let error: String?
    }

    private enum RemovalRelease {
        case sleepAllowed
        case stillDisabled(heldByAnotherApp: Bool)

        var problem: RemovalProblem? {
            switch self {
            case .sleepAllowed: nil
            case .stillDisabled(let heldByAnotherApp): heldByAnotherApp ? .heldByAnotherApp : .helperNotWorking
            }
        }
    }

    private func checkRemovalProblemAgainLater() {
        guard removalProblem != nil else {
            cancelRemovalProblemCheck?()
            cancelRemovalProblemCheck = nil
            return
        }
        guard cancelRemovalProblemCheck == nil else { return }
        cancelRemovalProblemCheck = scheduler.schedule(after: Self.removalProblemCheckInterval) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.cancelRemovalProblemCheck = nil
                await self.checkAnotherAppStillHolds()
                self.readStatus()
            }
        }
    }

    /// The other copy can quit while macOS refuses to let sleep back on. Only
    /// the helper knows whose hold it was, and it answers a release with that.
    private func checkAnotherAppStillHolds() async {
        guard case .heldByAnotherApp = removalProblem, change == nil,
              !isEngaged, !engagePending, !isRecovering
        else { return }
        let generation = generation
        // The other copy may have quit with the lid shut, and this can beat the
        // helper's own retry, which would have put the Mac to sleep.
        let release = await askForRelease(sleepIfLidClosed: !wantsEngaged && !ExternalDisplay.isConnected)
        guard generation == self.generation, case .heldByAnotherApp = removalProblem else { return }
        removalProblem = release.problem
    }

    /// Call once a removal is over.
    private func noteSleepLeftDisabled(_ problem: RemovalProblem) {
        removalProblem = isSleepDisabled() ? problem : nil
        if removalProblem != nil { Log.app.error("Sleep is still disabled after removing the sleep helper") }
    }

    /// `.enabled` means approved, not running, so the new helper has to confirm
    /// that sleep is allowed. Its answer comes after the sweep at its launch.
    /// A hold of our own disables sleep too, and is not a problem to release.
    private func confirmSleepAllowed(generation: Int) async {
        guard !isEngaged, isSleepDisabled() else {
            removalProblem = nil
            return
        }
        guard !engagePending else { return }
        let release = await askForRelease()
        guard generation == self.generation else { return }
        removalProblem = release.problem
    }

    /// A helper was registered or approved after the last one left sleep disabled.
    private func waitForNewHelper() {
        resetRecovery()
        change = .installing
        isRecovering = true
        set(.changing(.installing, sleepLeftDisabled: true))
        let generation = generation
        Task {
            await confirmSleepAllowed(generation: generation)
            finishChange()
        }
    }

    /// Unregistering kills the helper, and `SleepDisabled` outlives it and a
    /// reboot. So this asks for a release and waits for the answer. Sleep is
    /// allowed again when the helper says so, or when the setting reads off.
    private func askForRelease(sleepIfLidClosed: Bool = false) async -> RemovalRelease {
        let answer = ResumeOnce<ReleaseAnswer>()
        let cancelTimeout = scheduler.schedule(after: Self.removalReleaseTimeout) { answer.resume(nil) }
        defer { cancelTimeout() }
        let released = await withCheckedContinuation { continuation in
            answer.attach(continuation)
            let helper = proxy { answer.resume(nil) }
            guard let helper else {
                answer.resume(nil)
                return
            }
            helper.releaseOverride(sleepIfLidClosed: sleepIfLidClosed) { _, error in
                answer.resume(ReleaseAnswer(error: error))
            }
        }
        if let released, released.error == nil { return .sleepAllowed }
        guard isSleepDisabled() else { return .sleepAllowed }
        return .stillDisabled(heldByAnotherApp: released?.error == sleepHelperReleaseRefused)
    }

    // MARK: - Engaging

    /// powerd applies the setting well within a second.
    nonisolated static let staleReplyCheckDelay: Duration = .seconds(2)

    private func engage() {
        guard !isEngaged, !engagePending, !isRecovering, cancelRetry == nil else { return }
        engageNumber += 1
        let number = engageNumber
        pendingEngage = number
        let generation = generation
        let helper = proxy { [weak self] in
            Task { @MainActor in self?.engageFailed(number: number) }
        }
        helper?.setSleepDisabled(true) { [weak self] now, error in
            Task { @MainActor in
                guard let self, generation == self.generation else { return }
                if number == self.pendingEngage {
                    self.didEngage(now: now, error: error)
                } else if !self.wantsEngaged {
                    self.didEngageAfterTheHold(error: error)
                }
            }
        }
    }

    private func didEngageAfterTheHold(error: String?) {
        let wasUnresponsive = retryPolicy.isUnresponsive || reachability.isUnreachable
        retryPolicy.recordSuccess()
        reachability.recordReached()
        // Can't end a newer hold: none has been asked for yet, and the helper
        // refuses a release from a connection that doesn't hold the lease.
        if error == nil { sendRelease() }
        if wasUnresponsive { readStatus() }
    }

    private func didEngage(now: Bool, error: String?) {
        pendingEngage = nil
        retryPolicy.recordSuccess()
        reachability.recordReached()
        if let error {
            engageRefused(error)
            return
        }
        isEngaged = true
        removalProblem = nil
        set(.engaged)
        startHeartbeat()
        if now {
            clearEngageFailure()
            Log.app.notice("Lid-closed override engaged")
        } else {
            checkStaleReply(lease: leaseNumber)
        }
    }

    /// `(false, nil)` comes only from an older helper, which took the lease
    /// but read the setting back too early.
    private func checkStaleReply(lease: Int) {
        Log.app.notice("Lid-closed override engaged by an older helper; checking that it took effect")
        cancelStaleReplyCheck = scheduler.schedule(after: Self.staleReplyCheckDelay) { [weak self] in
            Task { @MainActor in
                guard let self, lease == self.leaseNumber else { return }
                self.proxy()?.currentState { [weak self] engaged in
                    Task { @MainActor in
                        guard let self, lease == self.leaseNumber else { return }
                        if engaged {
                            self.clearEngageFailure()
                        } else {
                            self.proxy()?.releaseOverride(sleepIfLidClosed: false) { _, _ in }
                            self.engageRefused("The sleep helper could not set the override.")
                        }
                    }
                }
            }
        }
    }

    private func engageRefused(_ reason: String) {
        isEngaged = false
        stopHeartbeat()
        // A refusal says nothing about how long a real failure will last.
        if (engageFailure == sleepHelperHeldByAnotherApp) != (reason == sleepHelperHeldByAnotherApp) {
            engageFailureCount = 0
        }
        engageFailure = reason
        engageFailureCount += 1
        let delay = SleepHelperRetryPolicy.delay(
            afterFailures: engageFailureCount,
            cap: reason == sleepHelperHeldByAnotherApp
                ? SleepHelperRetryPolicy.maxDelayWhileHeldByAnotherApp : SleepHelperRetryPolicy.maxDelay
        )
        Log.app.error("Lid-closed override failed: \(reason, privacy: .public); retrying in \(delay, privacy: .public)s")
        scheduleRetry(after: delay)
        readStatus()
    }

    private func clearEngageFailure() {
        engageFailure = nil
        engageFailureCount = 0
    }

    private func disengage() {
        stopHeartbeat()
        if versionPolicy.isReinstallDeferred { scheduleDeferredCheck(after: Self.releaseSettleDelay) }
        let hadFailed = engageFailure != nil
        if hadFailed {
            clearEngageFailure()
            stopRetry()
        }
        guard isEngaged || engagePending else {
            if hadFailed { readStatus() }
            return
        }
        isEngaged = false
        pendingEngage = nil
        sendRelease()
        readStatus()
    }

    private func sendRelease() {
        let sleepIfLidClosed = !ExternalDisplay.isConnected
        lastRelease = Date()
        proxy()?.releaseOverride(sleepIfLidClosed: sleepIfLidClosed) { _, _ in }
        Log.app.notice("Lid-closed override released (sleepIfLidClosed=\(sleepIfLidClosed))")
    }

    // MARK: - Recovery

    /// XPC calls exactly one of a message's reply or its error handler, so
    /// this runs once per failed engage, however the connection died. An
    /// engage from before an uninstall or reinstall was torn down on purpose,
    /// so its failure says nothing about the helper.
    private func engageFailed(number: Int) {
        guard number == pendingEngage else { return }
        pendingEngage = nil
        let generation = generation
        clearEngageFailure()
        isRecovering = true
        let delay = retryPolicy.recordFailure()
        Log.app.error(
            "Sleep helper unreachable (\(self.retryPolicy.consecutiveFailures) in a row); retrying in \(delay, privacy: .public)s"
        )
        readStatus()
        Task {
            await reregisterIfNotLoaded(generation: generation)
            // One that started at launch can still be under way.
            await reregistration?.value
            guard generation == self.generation else { return }
            isRecovering = false
            scheduleRetry(after: delay)
        }
    }

    private func scheduleRetry(after delay: TimeInterval) {
        stopRetry()
        cancelRetry = scheduler.schedule(after: .seconds(delay)) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.cancelRetry = nil
                self.readStatus()
            }
        }
    }

    private func stopRetry() {
        cancelRetry?()
        cancelRetry = nil
    }

    /// Drops the back-off and any recovery still suspended.
    private func resetRecovery() {
        generation += 1
        pendingEngage = nil
        stopRetry()
        clearEngageFailure()
        retryPolicy = SleepHelperRetryPolicy()
        reachability = SleepHelperReachabilityCheck()
        isRecovering = false
    }

    private func dropConnection() {
        connection?.invalidate()
        connection = nil
    }

    /// Asks an unresponsive helper for its state; any answer means it is back.
    /// A failure only drops the connection, which does not come back here.
    private func checkResponsive() {
        guard !probePending else { return }
        probePending = true
        let generation = generation
        let helper = proxy { [weak self] in
            Task { @MainActor in self?.probePending = false }
        }
        helper?.currentState { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.probePending = false
                guard generation == self.generation else { return }
                self.retryPolicy.recordSuccess()
                self.reachability.recordReached()
                self.readStatus()
            }
        }
    }

    /// A Homebrew upgrade's `launchctl` uninstall step leaves the helper
    /// approved but unloaded, and launchd will not load it again by itself.
    private func reregisterIfNotLoaded(generation: Int) async {
        guard reregistersUnloadedHelper, !retryPolicy.hasCheckedLoad else { return }
        // Loaded when `launchctl` can't run, so nothing is re-registered on a guess.
        let loaded = await service.isLoaded() ?? true
        guard generation == self.generation,
              service.status == .enabled,
              retryPolicy.claimReregister(helperLoaded: loaded)
        else { return }
        Log.app.notice("Sleep helper is approved but not loaded; re-registering")
        let wasRecovering = isRecovering
        isRecovering = true
        let reregistration = Task { await reregister(generation: generation) }
        self.reregistration = reregistration
        await reregistration.value
        guard generation == self.generation, !wasRecovering else { return }
        isRecovering = false
        readStatus()
    }

    /// A failure leaves the panel offering Install or Repair, never "Installed".
    private func reregister(generation: Int) async {
        let outcome = await SleepHelperReregistration.run(
            registrar,
            isCurrent: { generation == self.generation },
            log: { Log.app.notice("\($0, privacy: .public)") }
        )
        switch outcome {
        case .loaded(let attempts):
            Log.app.notice("Re-registered the sleep helper (register attempts after unregistering: \(attempts))")
            await confirmSleepAllowed(generation: generation)
            guard generation == self.generation else { return }
        case .needsApproval:
            Log.app.notice("Re-registering the sleep helper needs approval in Login Items")
            noteSleepLeftDisabled(.noHelper(installRefused: false))
        case .failed(let reason):
            Log.app.error("Sleep helper re-register failed: \(reason, privacy: .public)")
            // A notRegistered status already offers Install.
            let isRegistered = service.status == .enabled
            if isRegistered { retryPolicy.markUnresponsive() }
            noteSleepLeftDisabled(isRegistered ? .helperNotWorking : .noHelper(installRefused: false))
        case .cancelled:
            Log.app.notice("Sleep helper re-register superseded")
            return
        }
        readStatus()
    }

    /// The bundle of the helper launchd is running, for a helper too old to
    /// report it.
    private nonisolated static func runningHelperBundlePath() async -> String? {
        guard let job = await printHelperJob(), job.loaded else { return nil }
        let parsed = SleepHelperVersionQuery.helperExecutable(inLaunchctlPrint: job.output)
        let executable = parsed.executable
        return SleepHelperVersionQuery.legacyHelperBundle(
            job: parsed,
            executable: executable,
            executableExists: executable.map { FileManager.default.fileExists(atPath: $0.path) } ?? false,
            appBundlePath: Bundle.main.bundlePath,
            appBundleIdentifier: Bundle.main.bundleIdentifier
        )
    }

    /// `launchctl print` needs no root. Nil when it cannot run.
    fileprivate nonisolated static func printHelperJob() async -> (loaded: Bool, output: String)? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                let stdout = Pipe.closeOnExec()
                process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
                process.arguments = ["print", "system/\(sleepHelperServiceName)"]
                process.standardOutput = stdout
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                    let data = stdout.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    continuation.resume(returning: (
                        process.terminationStatus == 0,
                        String(decoding: data, as: UTF8.self)
                    ))
                } catch {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private final class ServiceRegistrar: SleepHelperRegistrar {
        let service: any SleepHelperService

        init(service: any SleepHelperService) {
            self.service = service
        }

        var status: SleepHelperServiceStatus {
            switch service.status {
            case .notRegistered, .notFound: .notRegistered
            case .requiresApproval: .requiresApproval
            case .enabled: .enabled
            @unknown default: .unknown
            }
        }

        func register() -> SleepHelperRegisterResult {
            do {
                try service.register()
                return .registered
            } catch let error as NSError {
                let denied = error.code == Int(EPERM) || error.code == kSMErrorLaunchDeniedByUser
                let reason = "\(error.localizedDescription) (\(error.domain) \(error.code))"
                return denied ? .denied(reason) : .failed(reason)
            }
        }

        func unregister() async -> String? {
            do {
                try await service.unregisterAndWait()
                return nil
            } catch {
                return error.localizedDescription
            }
        }

        func isLoaded() async -> Bool? {
            await service.isLoaded()
        }

        func wait(_ seconds: TimeInterval) async {
            try? await Task.sleep(for: .seconds(seconds))
        }
    }

    // MARK: - Version

    private var isLocalHoldActive: Bool { wantsEngaged || isEngaged || engagePending }

    /// The helper requests a lid-closed sleep some seconds after a release,
    /// and a reinstall inside that window would kill the request.
    private var releasedRecently: Bool {
        guard let lastRelease else { return false }
        return Date().timeIntervalSince(lastRelease) < Self.releaseSettleDelay
    }

    private static let releaseSettleDelay: TimeInterval = sleepHelperContendedSleepDelay + 2
    /// How often to look again while another install holds the override.
    private static let remoteHoldRecheckDelay: TimeInterval = 60

    /// The launch sweep's init call and every `.enabled` read land here, so
    /// the first time the helper is reachable is when this runs.
    private func checkVersionIfNeeded() {
        guard Self.changesRegistrationOnItsOwn, !isRecovering, versionPolicy.beginCheck() else { return }
        let generation = generation
        Task {
            let reading = await SleepHelperVersionQuery.ask(
                timeout: 5,
                connect: connect,
                legacyBundlePath: { await Self.runningHelperBundlePath() }
            )
            guard generation == self.generation else {
                versionPolicy.abandonCheck()
                return
            }
            // Another install's hold counts too: launchd has one job for all.
            // A hold seen last time and gone now may have been released within
            // the helper's sleep-request window, so wait that out once too.
            let holdActive = isLocalHoldActive || releasedRecently || reading.overrideEngaged || lastReadingSawOverride
            lastReadingSawOverride = reading.overrideEngaged
            let described = "\(reading.answer) at \(reading.helperBundlePath ?? "an unknown bundle"), "
                + "app build \(versionPolicy.appBuild) at \(versionPolicy.appBundlePath)"
            switch versionPolicy.record(reading.answer, helperBundlePath: reading.helperBundlePath, holdActive: holdActive) {
            case .current:
                Log.app.notice("Sleep helper version: \(described, privacy: .public)")
            case .reinstall:
                Log.app.notice("Sleep helper is outdated (\(described, privacy: .public)); reinstalling")
                reinstallForVersion()
            case .deferReinstall:
                Log.app.notice("Sleep helper is outdated (\(described, privacy: .public)); reinstalling once no hold needs it")
                // A local hold schedules the recheck when it is released.
                if !isLocalHoldActive {
                    scheduleDeferredCheck(after: reading.overrideEngaged ? Self.remoteHoldRecheckDelay : Self.releaseSettleDelay)
                }
            case .notOwnBundle:
                Log.app.notice("Sleep helper is outdated (\(described, privacy: .public)), but another install registered it; leaving it")
            case .stillOutdated:
                Log.app.error("Sleep helper is still outdated after reinstalling (\(described, privacy: .public)); leaving it")
            case .retryLater:
                Log.app.notice("Sleep helper did not answer the version check; asking again later")
            case .giveUp:
                Log.app.error("Sleep helper did not answer the version check; not asking again this launch")
            }
        }
    }

    private func scheduleDeferredCheck(after delay: TimeInterval) {
        stopDeferredCheck()
        deferredCheckTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.deferredCheckTimer = nil
                self.versionPolicy.resumeDeferred()
                self.readStatus()
            }
        }
    }

    private func stopDeferredCheck() {
        deferredCheckTimer?.invalidate()
        deferredCheckTimer = nil
    }

    private func reinstallForVersion() {
        guard service.status == .enabled else { return }
        resetRecovery()
        dropConnection()
        isRecovering = true
        let generation = generation
        Task {
            await reregister(generation: generation)
            guard generation == self.generation else { return }
            isRecovering = false
            readStatus()
        }
    }

    // MARK: - Lease

    private func startHeartbeat() {
        stopHeartbeat()
        scheduleHeartbeat(lease: leaseNumber)
    }

    private func scheduleHeartbeat(lease: Int) {
        cancelHeartbeat = scheduler.schedule(after: .seconds(sleepHelperHeartbeatInterval)) { [weak self] in
            Task { @MainActor in
                guard let self, lease == self.leaseNumber else { return }
                self.scheduleHeartbeat(lease: lease)
                self.sendHeartbeat(lease: lease)
            }
        }
    }

    private func stopHeartbeat() {
        leaseNumber += 1
        cancelHeartbeat?()
        cancelHeartbeat = nil
        cancelStaleReplyCheck?()
        cancelStaleReplyCheck = nil
    }

    /// A `false` reply means the helper no longer knows this lease — it
    /// restarted, or the lease lapsed — so the override has to be re-asked.
    private func sendHeartbeat(lease: Int) {
        proxy()?.heartbeat { [weak self] alive in
            guard !alive else { return }
            Task { @MainActor in
                guard let self, lease == self.leaseNumber else { return }
                self.isEngaged = false
                if self.wantsEngaged { self.engage() }
            }
        }
    }

    // MARK: - Connection

    private func proxy(onError: (@Sendable () -> Void)? = nil) -> (any SleepHelperProtocol)? {
        if connection == nil {
            let connection = connect()
            connection.invalidationHandler = { [weak self, weak connection] in
                Task { @MainActor in self?.connectionDropped(connection) }
            }
            connection.interruptionHandler = { [weak self, weak connection] in
                Task { @MainActor in self?.connectionDropped(connection) }
            }
            connection.resume()
            self.connection = connection
        }
        return connection?.remoteObjectProxyWithErrorHandler { @Sendable error in
            Log.app.error("Sleep helper XPC error: \(error.localizedDescription, privacy: .public)")
            onError?()
        } as? any SleepHelperProtocol
    }

    private nonisolated static func makeConnection() -> NSXPCConnection {
        let connection = NSXPCConnection(machServiceName: sleepHelperServiceName, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: SleepHelperProtocol.self)
        connection.setCodeSigningRequirement(helperRequirement)
        return connection
    }

    /// The helper clears the override when a connection dies, so anything
    /// still wanted has to be asked for again over a fresh connection. A
    /// pending engage is left to its error handler, which backs off.
    private func connectionDropped(_ dropped: NSXPCConnection?) {
        guard let dropped, dropped === connection else { return }
        // An interrupted connection stays valid; invalidating it keeps it from
        // living on beside its replacement.
        dropped.invalidate()
        connection = nil
        isEngaged = false
        stopHeartbeat()
        readStatus()
    }

    // MARK: - Approval

    /// `SMAppService.status` is not observable, and the approval happens in
    /// another app, so poll while it is the only thing left to wait for.
    private func startApprovalPoll() {
        guard approvalPoll == nil else { return }
        approvalPoll = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.readStatus() }
        }
    }

    private func stopApprovalPoll() {
        approvalPoll?.invalidate()
        approvalPoll = nil
    }

    private func set(_ new: LidSleepOverrideStatus) {
        if status != new { status = new }
    }
}

/// The parts of `SMAppService` and `launchctl` the override uses, so a test never reaches the
/// real one.
protocol SleepHelperService: AnyObject {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
    func unregisterAndWait() async throws
    /// Nil when `launchctl` cannot run.
    func isLoaded() async -> Bool?
}

extension SMAppService: SleepHelperService {
    func unregisterAndWait() async throws { try await unregister() }
    func isLoaded() async -> Bool? { await DaemonLidSleepOverride.printHelperJob()?.loaded }
}
