import Foundation
import IOKit
import os

/// What the lease needs from the Mac. The helper's version is root-only, so
/// tests pass a fake.
nonisolated protocol SleepHelperSystem: AnyObject, Sendable {
    /// Nil when the setting can't be read.
    func readSleepDisabled() -> Bool?
    func writeSleepDisabled(_ disabled: Bool) -> kern_return_t
    var isLidClosed: Bool { get }
    var isOnBattery: Bool { get }
    func requestSleep() -> kern_return_t
    /// Blocks the calling thread.
    func wait(_ seconds: TimeInterval)
}

/// Owns the override on behalf of one app at a time. All state lives on `queue`.
nonisolated final class SleepHelperLease: @unchecked Sendable {
    struct Client: Equatable, Sendable {
        let connection: ObjectIdentifier
        let process: pid_t
    }

    private let queue = DispatchQueue(label: "com.ryanmoelter.Plume.SleepHelper.lease")
    private let system: any SleepHelperSystem
    private let scheduler: any TimeoutScheduler
    private let log: Logger
    private var holder: Client?
    private var cancelWatchdog: (@Sendable () -> Void)?
    /// Tells a watchdog that fired just as the lease was renewed that it is out of date.
    private var watchdogNumber = 0
    private var cancelSleepRequest: (@Sendable () -> Void)?
    /// Tells a sleep request that fired just as it was cancelled that it is out of date.
    private var sleepRequestNumber = 0
    /// The apps refused lately, which may be about to ask again, each with the
    /// number of its latest refusal.
    private var recentlyRefused: [pid_t: Int] = [:]
    private var refusalNumber = 0
    /// An app asked for a shut lid to sleep the Mac, but its release failed, so
    /// whichever clear succeeds does it. A failed release that asked for no
    /// sleep is not kept: a later clear without the app goes by the battery.
    private var owesSleepIfLidClosed = false

    init(system: any SleepHelperSystem, scheduler: any TimeoutScheduler = DispatchTimeoutScheduler(), log: Logger) {
        self.system = system
        self.scheduler = scheduler
        self.log = log
    }

    func engage(for client: Client, reply: @escaping @Sendable (Bool, String?) -> Void) {
        queue.async { [self] in
            // An app that reconnects may ask before its old connection is known to be gone.
            if let holder, holder.process != client.process {
                log.notice("engage from \(client.process): refused, held by \(holder.process)")
                noteRefusal(of: client.process)
                reply(false, sleepHelperHeldByAnotherApp)
                return
            }
            let kr = system.writeSleepDisabled(true)
            guard kr == KERN_SUCCESS else {
                log.error("engage from \(client.process): kr=\(kr)")
                reply(false, Self.writeFailure(kr))
                return
            }
            guard waitUntilSleepDisabled(is: true) else {
                log.error("engage from \(client.process): the setting never took effect")
                // powerd may still apply it, with no lease left to clear it.
                clear(reason: "engage never took effect", sleepIfLidClosed: false)
                reply(false, Self.notApplied)
                return
            }
            log.notice("engage from \(client.process): engaged")
            holder = client
            recentlyRefused[client.process] = nil
            dropSleepRequest()
            owesSleepIfLidClosed = false
            armWatchdog()
            reply(true, nil)
        }
    }

    /// powerd applies the setting after the call that writes it returns.
    private func waitUntilSleepDisabled(is wanted: Bool) -> Bool {
        for _ in 0..<40 {
            if (system.readSleepDisabled() ?? false) == wanted { return true }
            system.wait(0.05)
        }
        return (system.readSleepDisabled() ?? false) == wanted
    }

    private static let notApplied = "macOS accepted the setting but did not apply it"

    private static func writeFailure(_ kr: kern_return_t) -> String {
        "IOPMSetSystemPowerSetting returned \(kr)"
    }

    /// `sleepIfLidClosed` nil means the client did not say, so the helper
    /// sleeps a shut lid only on battery.
    func release(
        for client: Client?,
        reason: String,
        sleepIfLidClosed: Bool? = nil,
        reply: (@Sendable (Bool, String?) -> Void)? = nil
    ) {
        queue.async { [self] in
            // A client may only release its own lease, but the helper itself
            // (nil client) may release anything.
            guard client == nil || client == holder || holder == nil else {
                reply?(system.readSleepDisabled() ?? false, "another client holds the override")
                return
            }
            clear(reason: reason, sleepIfLidClosed: sleepIfLidClosed, reply: reply)
        }
    }

    func heartbeat(from client: Client, reply: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard holder == client else {
                reply(false)
                return
            }
            armWatchdog()
            reply(true)
        }
    }

    /// Whether a lease is live, or a release has a retry or a sleep request
    /// still to come.
    func checkMustKeepRunning(reply: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in reply(cancelWatchdog != nil || cancelSleepRequest != nil) }
    }

    private func clear(
        reason: String, sleepIfLidClosed: Bool? = nil, reply: (@Sendable (Bool, String?) -> Void)? = nil
    ) {
        let sleepIfLidClosed = owesSleepIfLidClosed ? true : sleepIfLidClosed
        let kr = system.writeSleepDisabled(false)
        let failure = if kr != KERN_SUCCESS {
            Self.writeFailure(kr)
        } else if !waitUntilSleepDisabled(is: false) {
            Self.notApplied
        } else {
            nil as String?
        }
        let now = system.readSleepDisabled() ?? false
        log.notice("release (\(reason)): kr=\(kr) now=\(now)")
        holder = nil
        disarmWatchdog()
        if let failure {
            owesSleepIfLidClosed = sleepIfLidClosed == true
            armWatchdog(reason: "trying a failed release again")
            reply?(now, failure)
            return
        }
        owesSleepIfLidClosed = false
        reply?(now, nil)
        sleepIfPutAway(clientSays: sleepIfLidClosed)
    }

    /// The lid closed while sleep was disabled, so powerd already made its
    /// decision for this close; only a fresh sleep request puts the Mac down.
    private func sleepIfPutAway(clientSays: Bool?) {
        guard system.isLidClosed else { return }
        let onBattery = system.isOnBattery
        let wants = clientSays ?? onBattery
        log.notice("lid is closed on release: sleep=\(wants) (client=\(String(describing: clientSays)) battery=\(onBattery))")
        guard wants, cancelSleepRequest == nil else { return }
        // Let the setting land in powerd before asking it to sleep. An app that
        // was refused may still be working, so let it ask again first.
        let delay = recentlyRefused.isEmpty ? 1 : sleepHelperContendedSleepDelay
        let number = sleepRequestNumber
        cancelSleepRequest = scheduler.schedule(after: .seconds(delay)) { [self] in
            queue.async { [self] in
                guard number == sleepRequestNumber else { return }
                dropSleepRequest()
                guard system.isLidClosed else { return }
                let kr = system.requestSleep()
                log.notice("sleep request after lid-closed release: kr=\(kr)")
            }
        }
    }

    private func dropSleepRequest() {
        sleepRequestNumber += 1
        cancelSleepRequest?()
        cancelSleepRequest = nil
    }

    private func noteRefusal(of process: pid_t) {
        refusalNumber += 1
        let number = refusalNumber
        recentlyRefused[process] = number
        _ = scheduler.schedule(after: .seconds(sleepHelperContendedSleepDelay)) { [weak self] in
            guard let self else { return }
            queue.async { [self] in
                if recentlyRefused[process] == number { recentlyRefused[process] = nil }
            }
        }
    }

    private func armWatchdog(reason: String = "lease expired without a heartbeat") {
        disarmWatchdog()
        let number = watchdogNumber
        cancelWatchdog = scheduler.schedule(after: .seconds(sleepHelperLeaseTimeout)) { [weak self] in
            guard let self else { return }
            queue.async { [self] in
                guard number == watchdogNumber else { return }
                clear(reason: reason)
            }
        }
    }

    private func disarmWatchdog() {
        watchdogNumber += 1
        cancelWatchdog?()
        cancelWatchdog = nil
    }
}
