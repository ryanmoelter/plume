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
}

/// Owns the override on behalf of one client at a time. All state lives on `queue`.
nonisolated final class SleepHelperLease: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.ryanmoelter.Plume.SleepHelper.lease")
    private let system: any SleepHelperSystem
    private let scheduler: any TimeoutScheduler
    private let log: Logger
    private var holder: ObjectIdentifier?
    private var cancelWatchdog: (@Sendable () -> Void)?
    /// Tells a watchdog that fired just as the lease was renewed that it is out of date.
    private var watchdogNumber = 0

    init(system: any SleepHelperSystem, scheduler: any TimeoutScheduler = DispatchTimeoutScheduler(), log: Logger) {
        self.system = system
        self.scheduler = scheduler
        self.log = log
    }

    func engage(for client: ObjectIdentifier, reply: @escaping @Sendable (Bool, String?) -> Void) {
        queue.async { [self] in
            let kr = system.writeSleepDisabled(true)
            let now = system.readSleepDisabled() ?? false
            log.notice("engage from \(client.hashValue): kr=\(kr) now=\(now)")
            if kr == KERN_SUCCESS {
                holder = client
                armWatchdog()
            }
            reply(now, kr == KERN_SUCCESS ? nil : "IORegistryEntrySetCFProperty returned \(kr)")
        }
    }

    /// `sleepIfLidClosed` nil means the client did not say, so the helper
    /// sleeps a shut lid only on battery.
    func release(
        for client: ObjectIdentifier?,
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

    func heartbeat(from client: ObjectIdentifier, reply: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard holder == client else {
                reply(false)
                return
            }
            armWatchdog()
            reply(true)
        }
    }

    private func clear(
        reason: String, sleepIfLidClosed: Bool? = nil, reply: (@Sendable (Bool, String?) -> Void)? = nil
    ) {
        let kr = system.writeSleepDisabled(false)
        let now = system.readSleepDisabled() ?? false
        log.notice("release (\(reason)): kr=\(kr) now=\(now)")
        holder = nil
        disarmWatchdog()
        reply?(now, kr == KERN_SUCCESS ? nil : "IORegistryEntrySetCFProperty returned \(kr)")
        sleepIfPutAway(clientSays: sleepIfLidClosed)
    }

    /// The lid closed while sleep was disabled, so powerd already made its
    /// decision for this close; only a fresh sleep request puts the Mac down.
    private func sleepIfPutAway(clientSays: Bool?) {
        guard system.isLidClosed else { return }
        let onBattery = system.isOnBattery
        let wants = clientSays ?? onBattery
        log.notice("lid is closed on release: sleep=\(wants) (client=\(String(describing: clientSays)) battery=\(onBattery))")
        guard wants else { return }
        // Let the setting land in powerd before asking it to sleep.
        _ = scheduler.schedule(after: .seconds(1)) { [self] in
            queue.async { [self] in
                let kr = system.requestSleep()
                log.notice("sleep request after lid-closed release: kr=\(kr)")
            }
        }
    }

    private func armWatchdog() {
        disarmWatchdog()
        let number = watchdogNumber
        cancelWatchdog = scheduler.schedule(after: .seconds(sleepHelperLeaseTimeout)) { [weak self] in
            guard let self else { return }
            queue.async { [self] in
                guard number == watchdogNumber else { return }
                clear(reason: "lease expired without a heartbeat")
            }
        }
    }

    private func disarmWatchdog() {
        watchdogNumber += 1
        cancelWatchdog?()
        cancelWatchdog = nil
    }
}
