import Foundation

nonisolated enum SimulatorPoolError: Error, Equatable {
    /// `udid` is leased by another owner.
    case conflict(udid: String, lease: SimulatorLease)
    /// `udid` is booting for another claimant, or shutting down.
    case busy(udid: String, pending: PendingSimulator)
    /// Nothing free matches. `lines` describes what holds the simulators.
    case exhausted(lines: [String])
}

nonisolated struct SimulatorListingRow: Encodable, Equatable {
    var udid: String
    var name: String
    var runtime: String
    var form: SimulatorForm?
    /// simctl's word, lowercased (`booted`, `shutdown`, `booting`), or `absent` for a lease on a
    /// device simctl no longer lists.
    var state: String
    var bootedByPlume: Bool
    var idleSince: Date?
    var lease: SimulatorLease?
    var pending: PendingSimulator?

    var isUp: Bool { state == "booted" || state == "booting" || pending?.action == .boot }
}

nonisolated struct SimulatorListing: Encodable, Equatable {
    var cap: Int
    /// Every booted simulator, hand-booted ones included.
    var booted: Int
    var simulators: [SimulatorListingRow]
}

/// The lease operations behind `plume devices --kind=simulator`. Each reads simctl, then takes the
/// registry lock, sweeps, mutates and saves `simulators.json` and `booted.json`. A boot or shutdown
/// runs outside the lock; its pending entry keeps anyone else off that device meanwhile.
///
/// The cap counts every booted simulator, but Plume only ever shuts down one it booted, once it
/// has been idle for the grace period or to make room for a claim. `docs/device-leases.md` is the
/// reference.
///
/// Unchecked because it holds only constants, and the file lock serializes everything it does.
nonisolated final class SimulatorPool: @unchecked Sendable {
    /// Outlasts the slowest claim: evicting as many as the largest cap, then the boot. An entry
    /// that expired mid-claim would let a second claimant boot the same device.
    static let pendingBootTTL: TimeInterval = seconds(LiveSimulatorEnvironment.bootTimeout)
        + Double(DeviceLimits.maxSimulatorsRange.upperBound) * seconds(LiveSimulatorEnvironment.shutdownTimeout)
        + 300
    /// Shutdowns run one after another, so each entry waits out the ones queued before it.
    static func pendingShutdownTTL(position: Int) -> TimeInterval {
        Double(position) * seconds(LiveSimulatorEnvironment.shutdownTimeout) + 60
    }

    let store: DeviceRegistryStore
    let environment: any SimulatorEnvironment
    let limits: DeviceLimits
    /// The other kinds a boot counts against the total cap, and may evict to stay under it.
    let otherKinds: [any BootTracker]
    let warn: (String) -> Void
    let log: (String) -> Void
    /// Called with a simulator this pool shut down, or is about to boot from Shutdown, so its
    /// guest starts fresh.
    let onFreshGuest: (String) -> Void

    init(
        store: DeviceRegistryStore,
        environment: any SimulatorEnvironment,
        limits: DeviceLimits,
        otherKinds: [any BootTracker] = [],
        warn: @escaping (String) -> Void,
        log: @escaping (String) -> Void,
        onFreshGuest: @escaping (String) -> Void = { _ in }
    ) {
        self.store = store
        self.environment = environment
        self.limits = limits
        self.otherKinds = otherKinds
        self.warn = warn
        self.log = log
        self.onFreshGuest = onFreshGuest
    }

    struct State: Equatable {
        var registry: SimulatorRegistry
        var boots: BootRegistry
    }

    struct Claim: Equatable {
        var udid: String
        var lease: SimulatorLease
        var reused: Bool
    }

    private struct Live {
        var simulators: Result<[Simulator], any Error>
        var readAt: Date
    }

    /// simctl for one operation. The Xcode is resolved once, before any lock is taken, and never
    /// cached past the operation, so a newly selected Xcode applies to the next one.
    private struct Simctl {
        let environment: any SimulatorEnvironment
        let developerDirectory: String?

        func list(timeout: Duration) throws -> [Simulator] {
            try environment.simulators(timeout: timeout, developerDirectory: developerDirectory)
        }
    }

    private func simctl() -> Simctl {
        Simctl(environment: environment, developerDirectory: environment.developerDirectory())
    }

    private func readLive(_ simctl: Simctl, timeout: Duration = LiveSimulatorEnvironment.listTimeout) -> Live {
        let readAt = environment.now()
        return Live(simulators: Result { try simctl.list(timeout: timeout) }, readAt: readAt)
    }

    /// Marks `udids` for shutdown, queued behind every shutdown already pending.
    static func markShuttingDown(_ udids: [String], in registry: inout SimulatorRegistry, now: Date) {
        var queued = registry.pending.values.filter { $0.action == .shutdown && $0.expiresAt >= now }.count
        for udid in udids {
            queued += 1
            registry.pending[udid] = PendingSimulator(
                action: .shutdown, owner: nil, startedAt: now, expiresAt: now.addingTimeInterval(pendingShutdownTTL(position: queued))
            )
        }
    }

    /// A claimant's own pending boot whose process has died is theirs to take over. A live one is
    /// another concurrent claim under the same owner, such as a second shell in one worktree.
    private func isAbandoned(_ pending: PendingSimulator) -> Bool {
        pending.pid.map { !environment.isProcessAlive($0) } ?? true
    }

    private func load() throws -> State {
        State(registry: try store.loadSimulators(), boots: try store.loadBoots())
    }

    private func save(_ state: State, over loaded: State) throws {
        if state.registry != loaded.registry { try store.saveSimulators(state.registry) }
        if state.boots != loaded.boots { try store.saveBoots(state.boots) }
    }

    private static func seconds(_ duration: Duration) -> TimeInterval { TimeInterval(duration.components.seconds) }

    // MARK: Sweeping

    /// Sweeps, then runs `body` under the lock, then, when `shutsDown`, shuts down what the sweep
    /// found past its grace. simctl is read before the lock, so the sweep holds it only for file
    /// I/O, unless `listsUnderLock`: a claim must decide on a list no other claim can change, so it
    /// reads one there, with a shorter timeout. When simctl fails, the sweep goes by expiry alone,
    /// so a missing Xcode never stops a release. A body that throws still saves the sweep. Only
    /// commands that change who holds a device shut one down, so a `list` never stops a simulator.
    private func withSwept<T>(
        simctl given: Simctl? = nil,
        live givenLive: Live? = nil,
        listsUnderLock: Bool = false,
        onlyApp: String? = nil,
        showing shown: Set<String> = [],
        warnReaped: Bool = true,
        shutsDown: Bool = true,
        _ body: (inout State, Live) throws -> T
    ) throws -> (value: T, messages: [String]) {
        let simctl = given ?? simctl()
        let before = listsUnderLock ? nil : givenLive ?? readLive(simctl)
        var swept: (messages: [String], shutdowns: [String]) = ([], [])
        let outcome: Result<T, any Error> = try store.withLock {
            let live = before ?? readLive(simctl, timeout: LiveSimulatorEnvironment.lockedListTimeout)
            let loaded = try load()
            var state = loaded
            swept = Self.sweep(
                &state,
                live: try? live.simulators.get(),
                readAt: live.readAt,
                now: environment.now(),
                budget: limits.budget,
                onlyApp: onlyApp,
                showing: shown,
                shutsDown: shutsDown,
                isProcessAlive: environment.isProcessAlive
            )
            let afterSweep = state
            let outcome = Result { try body(&state, live) }
            if case .failure = outcome { state = afterSweep }
            try save(state, over: loaded)
            return outcome
        }
        if warnReaped { swept.messages.forEach(warn) }
        finishShutdowns(swept.shutdowns, simctl: simctl)
        return (try outcome.get(), swept.messages)
    }

    /// Drops expired leases and pending entries, and boot rows for devices no longer up, and marks
    /// for shutdown, when `shutsDown`, each idle device Plume booted whose grace ran out. Returns a
    /// line for each change and the UDIDs to shut down. `onlyApp` limits reaping to that app's
    /// leases, as the app's own sweep must. A lease or boot row written since simctl was read at
    /// `readAt` is newer than that list, so only expiry reaps it. A simulator in `shown` is held
    /// for `DevicePool.shownHold`, so any process's sweep leaves it up while a device tab shows it.
    static func sweep(
        _ state: inout State,
        live: [Simulator]?,
        readAt: Date,
        now: Date,
        budget: BootBudget,
        onlyApp: String? = nil,
        showing shown: Set<String> = [],
        shutsDown: Bool = true,
        isProcessAlive: (Int32) -> Bool = { _ in true }
    ) -> (messages: [String], shutdowns: [String]) {
        var messages: [String] = []
        func inScope(_ owner: DeviceLeaseOwner?) -> Bool {
            guard let onlyApp, let owner else { return true }
            return owner.app == onlyApp
        }
        let listed = live.map { Dictionary($0.map { ($0.udid, $0) }, uniquingKeysWith: { first, _ in first }) }

        for udid in state.registry.leases.keys.sorted() {
            guard let lease = state.registry.leases[udid], inScope(lease.owner) else { continue }
            if lease.expiresAt < now {
                messages.append("reaped expired lease on \(udid) (\(lease.owner))")
            } else if let listed, !listed.isEmpty, listed[udid] == nil, lease.claimedAt < readAt {
                messages.append("reaped lease on vanished simulator \(udid) (\(lease.owner))")
            } else {
                continue
            }
            state.registry.leases[udid] = nil
        }
        for udid in state.registry.pending.keys.sorted() {
            guard let entry = state.registry.pending[udid], inScope(entry.owner) else { continue }
            // A boot whose claiming process died is over, whoever owns it; one with no pid can only expire.
            let claimDied = entry.pid.map { !isProcessAlive($0) } ?? false
            guard entry.expiresAt < now || claimDied else { continue }
            messages.append("reaped stale pending \(entry.action.rawValue) of \(udid)" + (entry.owner.map { " (\($0))" } ?? ""))
            state.registry.pending[udid] = nil
        }
        for udid in shown where state.boots[.simulator, udid] != nil {
            state.boots[.simulator, udid]?.shownUntil = now.addingTimeInterval(DevicePool.shownHold)
        }
        for udid in state.boots.ids(of: .simulator) {
            guard var record = state.boots[.simulator, udid] else { continue }
            // A leased device stays Plume's while its holder shuts it down and boots it again.
            let isClaimed = state.registry.pending[udid] != nil || state.registry.leases[udid] != nil
            if let listed, !listed.isEmpty, !isClaimed, record.bootedAt < readAt, listed[udid]?.isUp != true {
                state.boots[.simulator, udid] = nil
                continue
            }
            if record.shownUntil != nil, !record.isShown(at: now) { record.shownUntil = nil }
            // A row whose claim died mid-boot has neither, so its grace starts here.
            let isHeld = state.registry.leases[udid] != nil || state.registry.pending[udid] != nil || record.isShown(at: now)
            record.idleSince = isHeld ? nil : record.idleSince ?? now
            if record != state.boots[.simulator, udid] { state.boots[.simulator, udid] = record }
        }

        guard let live, shutsDown else { return (messages, []) }
        let expired = budget.expired(bootedDevices(state, live: live), now: now)
        markShuttingDown(expired.map(\.id), in: &state.registry, now: now)
        for device in expired {
            let idle = device.idleSince.map { DevicePool.relativeTime(now.timeIntervalSince($0)) } ?? "?"
            messages.append("shutting down simulator \(device.id), idle for \(idle)")
        }
        return (messages, expired.map(\.id))
    }

    /// Every simulator up or booting for a claimant, as the budget counts them. One shutting down
    /// is leaving, so it neither counts nor can be evicted again.
    static func bootedDevices(_ state: State, live: [Simulator]) -> [BootedDevice] {
        var udids = Set(live.filter(\.isUp).map(\.udid))
        udids.formUnion(state.registry.pending.filter { $0.value.action == .boot }.keys)
        udids.subtract(state.registry.pending.filter { $0.value.action == .shutdown }.keys)
        return udids.sorted().map { udid in
            let record = state.boots[.simulator, udid]
            return BootedDevice(
                kind: .simulator,
                id: udid,
                // Swept just before, so a shown hold still set hasn't lapsed.
                inUse: state.registry.leases[udid] != nil || state.registry.pending[udid] != nil || record?.shownUntil != nil,
                bootedByPlume: record != nil,
                idleSince: record?.idleSince
            )
        }
    }

    /// For a claim of another kind that evicted `udids`, already marked for shutdown.
    func shutDownEvicted(_ udids: [String]) -> [String] { finishShutdowns(udids, simctl: simctl()) }

    /// For a claim of another kind, which counts these against the total cap. Nil when simctl fails.
    func listForCensus() -> [Simulator]? { try? simctl().list(timeout: LiveSimulatorEnvironment.listTimeout) }

    /// Shuts each down, then clears its pending entry and, once down, its boot row. Returns the
    /// UDIDs that failed; their rows stay, so the next sweep tries again.
    @discardableResult
    private func finishShutdowns(_ udids: [String], simctl: Simctl) -> [String] {
        guard !udids.isEmpty else { return [] }
        var failed: [String] = []
        for udid in udids {
            do {
                log("shutting down simulator \(udid)…")
                try environment.shutdown(udid: udid, developerDirectory: simctl.developerDirectory)
                onFreshGuest(udid)
            } catch {
                warn("couldn't shut down \(udid): \(Devices.describe(error))")
                failed.append(udid)
            }
        }
        try? store.withLock {
            let loaded = try load()
            var state = loaded
            for udid in udids where state.registry.pending[udid]?.action == .shutdown {
                state.registry.pending[udid] = nil
                if !failed.contains(udid) { state.boots[.simulator, udid] = nil }
            }
            try save(state, over: loaded)
        }
        return failed
    }

    /// Clears this claim's pending entry, never a later claimant's. A boot that failed may still
    /// have brought the device up, so its row goes only once simctl shows the device down.
    private func abandonBoot(_ udid: String, pending: PendingSimulator, recordedBoot: Bool, simctl: Simctl) {
        let isUp = recordedBoot ? (try? simctl.list(timeout: LiveSimulatorEnvironment.listTimeout))?.first { $0.udid == udid }?.isUp : nil
        try? store.withLock {
            let loaded = try load()
            var state = loaded
            if state.registry.pending[udid]?.isSameClaim(as: pending) == true { state.registry.pending[udid] = nil }
            if isUp == false, state.registry.leases[udid] == nil { state.boots[.simulator, udid] = nil }
            try save(state, over: loaded)
        }
    }

    // MARK: Leasing

    private enum Plan {
        case leased(Claim)
        /// A boot must first count the other kinds, which is read outside the lock.
        case needsCensus
        case boot(Simulator, evict: [String], others: OtherKindEvictions, pending: PendingSimulator, startsBoot: Bool)
    }

    private func newLease(_ simulator: Simulator, held: SimulatorLease?, claimant: DeviceClaimant, ttl: TimeInterval, now: Date) -> SimulatorLease {
        var lease = held ?? SimulatorLease(
            name: simulator.name,
            runtime: simulator.runtime,
            form: simulator.form,
            owner: claimant.owner,
            worktree: claimant.worktree,
            branch: claimant.branch,
            claimedAt: now,
            expiresAt: now
        )
        lease.expiresAt = now.addingTimeInterval(ttl)
        return lease
    }

    /// Claims `udid`, or a free simulator matching `filter`, booting one when none is up. Claiming
    /// your own lease again renews it. Preferred, in order: your own lease, a booted free device
    /// Plume booted, then a shut-down one, newest runtime first. Without a UDID or a form, only
    /// phones match. A simulator booted by hand is never picked unless named, since it may be in
    /// use in Xcode. A boot past the cap first shuts down the simulator Plume booted that has been
    /// idle longest; with none, the claim is refused. `onlyApp` limits its sweeps' reaping to that
    /// app's leases, as the app's claims must.
    func acquire(
        claimant: DeviceClaimant, ttl: TimeInterval, udid: String?, filter requested: SimulatorFilter, onlyApp: String? = nil
    ) throws -> Claim {
        let filter = udid == nil && requested.form == nil ? SimulatorFilter(form: .phone, runtime: requested.runtime) : requested
        let simctl = simctl()
        // Finish grace shutdowns before admission, then decide from a fresh list under the lock.
        _ = try withSwept(simctl: simctl, onlyApp: onlyApp) { _, _ in }
        var plan = try self.plan(
            claimant: claimant, ttl: ttl, udid: udid, filter: filter, simctl: simctl, onlyApp: onlyApp, countsOtherKinds: otherKinds.isEmpty
        )
        if case .needsCensus = plan {
            otherKinds.readLive()
            plan = try self.plan(claimant: claimant, ttl: ttl, udid: udid, filter: filter, simctl: simctl, onlyApp: onlyApp, countsOtherKinds: true)
        }

        switch plan {
        case .leased(let claim):
            return claim
        case .needsCensus:
            preconditionFailure("a counted plan never needs a census")
        case .boot(let target, let evict, let others, let pending, let startsBoot):
            if !evict.isEmpty || !others.isEmpty {
                log("at a device cap; shutting down the device Plume booted that has been idle longest")
                let failed = finishShutdowns(evict, simctl: simctl) + others.shutDown()
                guard failed.isEmpty else {
                    abandonBoot(target.udid, pending: pending, recordedBoot: startsBoot, simctl: simctl)
                    throw CLIFailure("couldn't shut down \(failed.joined(separator: ", ")) to stay under the device caps")
                }
            }
            do {
                if startsBoot { onFreshGuest(target.udid) }
                try environment.boot(udid: target.udid, developerDirectory: simctl.developerDirectory, log: log)
            } catch {
                abandonBoot(target.udid, pending: pending, recordedBoot: startsBoot, simctl: simctl)
                throw error
            }
            return try store.withLock {
                let loaded = try load()
                var state = loaded
                let now = environment.now()
                if state.registry.pending[target.udid]?.isSameClaim(as: pending) == true { state.registry.pending[target.udid] = nil }
                // Dated at the finish, so a sweep that read simctl mid-boot sees a row newer than its list.
                // A tab may have shown it mid-boot, so the rest of the row stays.
                if startsBoot {
                    if state.boots[.simulator, target.udid] == nil {
                        state.boots[.simulator, target.udid] = BootRecord(bootedAt: now, idleSince: nil)
                    } else {
                        state.boots[.simulator, target.udid]?.bootedAt = now
                    }
                }
                let held = state.registry.leases[target.udid]
                if let held, held.owner != claimant.owner {
                    try save(state, over: loaded)
                    throw SimulatorPoolError.conflict(udid: target.udid, lease: held)
                }
                let lease = newLease(target, held: held, claimant: claimant, ttl: ttl, now: now)
                state.registry.leases[target.udid] = lease
                state.boots[.simulator, target.udid]?.idleSince = nil
                try save(state, over: loaded)
                return Claim(udid: target.udid, lease: lease, reused: held != nil)
            }
        }
    }

    /// Decides the claim under the lock. A boot that must count the other kinds first, and
    /// hasn't, returns `needsCensus` having changed nothing it can't redo.
    private func plan(
        claimant: DeviceClaimant,
        ttl: TimeInterval,
        udid: String?,
        filter: SimulatorFilter,
        simctl: Simctl,
        onlyApp: String?,
        countsOtherKinds: Bool
    ) throws -> Plan {
        try withSwept(simctl: simctl, listsUnderLock: true, onlyApp: onlyApp, shutsDown: false) { state, live in
            let now = environment.now()
            let simulators = try live.simulators.get()
            let registry = state.registry
            let boots = state.boots
            func isPending(_ simulator: Simulator) -> Bool {
                guard let pending = registry.pending[simulator.udid] else { return false }
                return !(pending.action == .boot && pending.owner == claimant.owner && isAbandoned(pending))
            }
            func isFree(_ simulator: Simulator) -> Bool { registry.leases[simulator.udid] == nil && !isPending(simulator) }
            func isBootedByHand(_ simulator: Simulator) -> Bool { simulator.isUp && boots[.simulator, simulator.udid] == nil }
            let target: Simulator
            if let udid {
                guard let simulator = simulators.first(where: { $0.udid == udid }) else {
                    throw CLIFailure("\(udid) is not an available simulator (not in `xcrun simctl list devices available`)")
                }
                if let held = registry.leases[udid], held.owner != claimant.owner {
                    throw SimulatorPoolError.conflict(udid: udid, lease: held)
                }
                if let pending = registry.pending[udid], pending.action == .shutdown || pending.owner != claimant.owner || !isAbandoned(pending) {
                    throw SimulatorPoolError.busy(udid: udid, pending: pending)
                }
                if !filter.admits(simulator) {
                    var what = simulator.runtime
                    if let form = simulator.form { what = "a \(form.rawValue) on \(what)" }
                    throw CLIFailure("\(udid) (\(simulator.name)) is \(what), which doesn't match --form or --runtime")
                }
                target = simulator
            } else {
                let matching = simulators.filter(filter.admits)
                guard !matching.isEmpty else {
                    throw CLIFailure("no available simulator matches; create one in Xcode's Devices and Simulators window")
                }
                let mine = matching.filter { registry.leases[$0.udid]?.owner == claimant.owner && !isPending($0) }
                let free = matching.filter { isFree($0) && !isBootedByHand($0) }
                let candidates = mine.filter(\.isBooted) + mine.filter { !$0.isBooted } + free.filter(\.isBooted) + free.filter { !$0.isBooted }
                guard let first = candidates.first else {
                    throw SimulatorPoolError.exhausted(lines: Self.lines(Self.rows(state, live: simulators), grace: limits.simulatorGrace, now: now))
                }
                target = first
            }

            let held = state.registry.leases[target.udid]
            // The claimant's own boot, left by a claim whose process died, is theirs to take over.
            if let pending = state.registry.pending[target.udid], pending.action == .boot, pending.owner == claimant.owner, isAbandoned(pending) {
                state.registry.pending[target.udid] = nil
            }
            if target.isBooted {
                let lease = newLease(target, held: held, claimant: claimant, ttl: ttl, now: now)
                state.registry.leases[target.udid] = lease
                state.boots[.simulator, target.udid]?.idleSince = nil
                return .leased(Claim(udid: target.udid, lease: lease, reused: held != nil))
            }

            let startsBoot = !target.isUp
            var evict: [String] = []
            var others = OtherKindEvictions()
            if startsBoot {
                guard countsOtherKinds else { return .needsCensus }
                let own = Self.bootedDevices(state, live: simulators)
                let booted = own + (try otherKinds.booted(boots: state.boots, now: now))
                switch limits.budget.admit(.simulator, booted: booted) {
                case .boot:
                    break
                case .evictThenBoot(let devices):
                    evict = devices.filter { $0.kind == .simulator }.map(\.id)
                    others = try otherKinds.markEvictions(devices.filter { $0.kind != .simulator }, boots: &state.boots, now: now)
                case .refuse(let refusal):
                    var lines = Self.lines(Self.rows(state, live: simulators).filter(\.isUp), grace: limits.simulatorGrace, now: now)
                    if case .totalCap = refusal { lines += booted.filter { $0.kind != .simulator }.map(\.line) }
                    throw BootCapReached(refusal, booted: booted, lines: lines)
                }
            }
            Self.markShuttingDown(evict, in: &state.registry, now: now)
            let pending = PendingSimulator(
                action: .boot,
                owner: claimant.owner,
                startedAt: now,
                expiresAt: now.addingTimeInterval(Self.pendingBootTTL),
                pid: environment.processID,
                claimID: UUID()
            )
            state.registry.pending[target.udid] = pending
            // Recorded before the boot, so a claim killed mid-boot leaves a device Plume shuts down
            // after its grace, not one that reads as booted by hand.
            if startsBoot { state.boots[.simulator, target.udid] = BootRecord(bootedAt: now, idleSince: nil) }
            return .boot(target, evict: evict, others: others, pending: pending, startsBoot: startsBoot)
        }.value
    }

    /// Ends a lease; a simulator Plume booted starts its grace period rather than shutting down.
    /// One a tab still shows starts it at the first sweep after the shown hold lapses.
    private static func endLease(_ udid: String, in state: inout State, now: Date) {
        state.registry.leases[udid] = nil
        guard let record = state.boots[.simulator, udid] else { return }
        state.boots[.simulator, udid]?.idleSince = record.isShown(at: now) ? nil : now
    }

    /// The lease removed, or nil when `udid` wasn't leased. Another owner's lease needs `force`.
    func release(_ udid: String, owner: DeviceLeaseOwner, force: Bool, onlyApp: String? = nil) throws -> SimulatorLease? {
        try withSwept(onlyApp: onlyApp) { state, _ in
            guard let held = state.registry.leases[udid] else { return nil }
            guard held.owner == owner || force else { throw SimulatorPoolError.conflict(udid: udid, lease: held) }
            Self.endLease(udid, in: &state, now: environment.now())
            return held
        }.value
    }

    func releaseMine(owner: DeviceLeaseOwner) throws -> [(udid: String, lease: SimulatorLease)] {
        try withSwept { state, _ in
            let mine = state.registry.leases.filter { $0.value.owner == owner }.sorted { $0.key < $1.key }
            for (udid, _) in mine { Self.endLease(udid, in: &state, now: environment.now()) }
            return mine.map { (udid: $0.key, lease: $0.value) }
        }.value
    }

    /// For the app: ends the leases `matches` picks without reading simctl, so a tab closing never
    /// waits on it. Returns the UDIDs.
    @discardableResult
    func releaseLeases(where matches: (SimulatorLease) -> Bool) throws -> [String] {
        try store.withLock {
            let loaded = try load()
            var state = loaded
            let udids = state.registry.leases.filter { matches($0.value) }.keys.sorted()
            for udid in udids { Self.endLease(udid, in: &state, now: environment.now()) }
            try save(state, over: loaded)
            return udids
        }
    }

    /// Another owner's lease throws; nil when `udid` isn't leased.
    func lease(_ udid: String, owner: DeviceLeaseOwner) throws -> SimulatorLease? {
        try withSwept(shutsDown: false) { state, _ in
            guard let held = state.registry.leases[udid] else { return nil }
            guard held.owner == owner else { throw SimulatorPoolError.conflict(udid: udid, lease: held) }
            return held
        }.value
    }

    func renew(_ udid: String, owner: DeviceLeaseOwner, ttl: TimeInterval, onlyApp: String? = nil) throws -> SimulatorLease {
        try withSwept(onlyApp: onlyApp, shutsDown: false) { state, _ in
            guard var held = state.registry.leases[udid] else { throw CLIFailure("\(udid) is not leased") }
            guard held.owner == owner else { throw SimulatorPoolError.conflict(udid: udid, lease: held) }
            held.expiresAt = environment.now().addingTimeInterval(ttl)
            state.registry.leases[udid] = held
            return held
        }.value
    }

    /// For the app: holds `udid` for `DevicePool.shownHold` without a lease, as a device tab showing
    /// it does. Runs no sweep, so showing a simulator near the end of its grace never shuts it down,
    /// and leaves a pending shutdown alone. Only a simulator Plume booted has a row to mark.
    func markShown(_ udid: String) throws {
        try store.withLock {
            var boots = try store.loadBoots()
            guard boots[.simulator, udid] != nil else { return }
            Self.markShown(udid, in: &boots, now: environment.now())
            try store.saveBoots(boots)
        }
    }

    private static func markShown(_ udid: String, in boots: inout BootRegistry, now: Date) {
        boots[.simulator, udid]?.shownUntil = now.addingTimeInterval(DevicePool.shownHold)
        boots[.simulator, udid]?.idleSince = nil
    }

    /// For the app: ends the lease a device tab's Boot took, when `owner` still holds it. With
    /// `showing`, the simulator moves to the shown hold in the same write, so its grace never
    /// starts in between; otherwise it starts now.
    func endBootLease(_ udid: String, owner: DeviceLeaseOwner, showing: Bool) throws {
        try store.withLock {
            let loaded = try load()
            var state = loaded
            guard state.registry.leases[udid]?.owner == owner else { return }
            let now = environment.now()
            Self.endLease(udid, in: &state, now: now)
            if showing { Self.markShown(udid, in: &state.boots, now: now) }
            try save(state, over: loaded)
        }
    }

    /// Records which build is on the simulator. False when it has no lease to annotate.
    func noteInstalled(_ udid: String, branch: String, worktree: String?) throws -> Bool {
        try withSwept(shutsDown: false) { state, _ in
            guard state.registry.leases[udid] != nil else { return false }
            state.registry.leases[udid]?.installed = .init(branch: branch, worktree: worktree, at: environment.now())
            return true
        }.value
    }

    /// Sweeps now, and returns what changed. `onlyApp` limits reaping to that app's leases, and
    /// `shown` holds the simulators its device tabs show.
    func sweep(onlyApp: String? = nil, showing shown: Set<String> = []) throws -> [String] {
        try withSwept(onlyApp: onlyApp, showing: shown, warnReaped: false) { _, _ in }.messages
    }

    /// Whether either file holds anything for simulators, read without the lock: a cheap check
    /// before a sweep that would run simctl.
    func hasTrackedState() -> Bool {
        let registry = (try? store.loadSimulators()) ?? SimulatorRegistry()
        let boots = (try? store.loadBoots()) ?? BootRegistry()
        return !registry.leases.isEmpty || !registry.pending.isEmpty || !boots.ids(of: .simulator).isEmpty
    }

    /// The simulators up, leased or pending, then leases on devices simctl no longer lists.
    func listing() throws -> SimulatorListing {
        let simctl = simctl()
        let live = readLive(simctl)
        let simulators = try live.simulators.get()
        let state = try withSwept(simctl: simctl, live: live, shutsDown: false) { state, _ in state }.value
        return SimulatorListing(cap: limits.maxSimulators, booted: simulators.filter(\.isUp).count, simulators: Self.rows(state, live: simulators))
    }

    static func rows(_ state: State, live: [Simulator]) -> [SimulatorListingRow] {
        let registry = state.registry
        var rows: [SimulatorListingRow] = []
        for simulator in live {
            let udid = simulator.udid
            let record = state.boots[.simulator, udid]
            guard simulator.isUp || registry.leases[udid] != nil || registry.pending[udid] != nil else { continue }
            rows.append(SimulatorListingRow(
                udid: udid,
                name: simulator.name,
                runtime: simulator.runtime,
                form: simulator.form,
                state: simulator.state.lowercased(),
                bootedByPlume: record != nil,
                idleSince: record?.idleSince,
                lease: registry.leases[udid],
                pending: registry.pending[udid]
            ))
        }
        let listed = Set(live.map(\.udid))
        for (udid, lease) in registry.leases.sorted(by: { $0.key < $1.key }) where !listed.contains(udid) {
            rows.append(SimulatorListingRow(
                udid: udid, name: lease.name, runtime: lease.runtime, form: lease.form, state: "absent",
                bootedByPlume: state.boots[.simulator, udid] != nil, lease: lease
            ))
        }
        return rows
    }

    static func lines(_ rows: [SimulatorListingRow], grace: TimeInterval, now: Date) -> [String] {
        rows.map { "  " + line($0, grace: grace, now: now, color: false) }
    }

    static func holder(_ lease: SimulatorLease) -> String {
        lease.branch.map { "\(lease.owner) (branch \($0))" } ?? lease.owner.description
    }

    static func line(_ row: SimulatorListingRow, grace: TimeInterval, now: Date, color: Bool) -> String {
        func paint(_ text: String, _ code: String) -> String { color ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text }
        var what = "\(row.name) (\(row.runtime))"
        if let form = row.form { what += " [\(form.rawValue)]" }
        let state: String
        if let pending = row.pending {
            state = paint(pending.action == .boot ? "booting for \(pending.owner?.description ?? "?")" : "shutting down", "33")
        } else if let lease = row.lease {
            var held = paint("held by \(holder(lease)), expires in \(DevicePool.relativeTime(lease.expiresAt.timeIntervalSince(now)))", "33")
            if row.state != "booted" { held += paint(" · \(row.state)", "2") }
            if let installed = lease.installed { held += paint(" · installed: \(installed.branch)", "2") }
            state = held
        } else if row.state == "booted", !row.bootedByPlume {
            state = paint("booted by hand, claim by UDID", "32")
        } else if row.state == "booted", let idleSince = row.idleSince {
            let idle = now.timeIntervalSince(idleSince)
            state = paint("free, idle \(DevicePool.relativeTime(idle)), shuts down in \(DevicePool.relativeTime(max(0, grace - idle)))", "32")
        } else if row.state == "booted" {
            state = paint("free", "32")
        } else {
            state = row.state
        }
        return Devices.pad(row.udid, 37) + " " + Devices.pad(what, 32) + " " + state
    }
}
