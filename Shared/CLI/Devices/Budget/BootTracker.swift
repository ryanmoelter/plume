import Foundation

/// One kind's booted devices, as a claim of another kind sees them under the total cap: read
/// before the registry lock, counted and marked under it, shut down after it.
nonisolated protocol BootTracker: AnyObject {
    var kind: DeviceBootKind { get }
    /// Runs the kind's tool. Called before the lock is taken.
    func readLive()
    /// Called under the lock.
    func booted(boots: BootRegistry, now: Date) throws -> [BootedDevice]
    /// Called under the lock: keeps claimants off `ids` until `shutDown` runs. A change to
    /// `booted.json` goes through `boots`, which the caller saves.
    func markShuttingDown(_ ids: [String], boots: inout BootRegistry, now: Date) throws
    /// Called after the lock. Returns the ids that failed.
    func shutDown(_ ids: [String]) -> [String]
}

/// The devices of other kinds a claim chose to evict, marked under the lock.
nonisolated struct OtherKindEvictions {
    fileprivate var byTracker: [(tracker: any BootTracker, ids: [String])] = []

    var isEmpty: Bool { byTracker.allSatisfy(\.ids.isEmpty) }

    /// `<kind> <id>` for each that failed.
    func shutDown() -> [String] {
        byTracker.flatMap { tracker, ids in tracker.shutDown(ids).map { "\(tracker.kind) \($0)" } }
    }
}

nonisolated extension Array where Element == any BootTracker {
    func readLive() { forEach { $0.readLive() } }

    func booted(boots: BootRegistry, now: Date) throws -> [BootedDevice] {
        try flatMap { try $0.booted(boots: boots, now: now) }
    }

    /// Marks each of `devices` with the tracker of its kind; a kind with no tracker is skipped.
    func markEvictions(_ devices: [BootedDevice], boots: inout BootRegistry, now: Date) throws -> OtherKindEvictions {
        var evictions = OtherKindEvictions()
        for tracker in self {
            let ids = devices.filter { $0.kind == tracker.kind }.map(\.id)
            guard !ids.isEmpty else { continue }
            try tracker.markShuttingDown(ids, boots: &boots, now: now)
            evictions.byTracker.append((tracker, ids))
        }
        return evictions
    }
}

/// A claim refused because a cap is reached and nothing Plume booted is idle.
nonisolated struct BootCapReached: Error, Equatable, LocalizedError {
    var refusal: BootBudget.Refusal
    /// `emulator cap reached (2 booted, cap 2)`.
    var summary: String
    /// What holds each booted device.
    var lines: [String]

    init(_ refusal: BootBudget.Refusal, booted: [BootedDevice], lines: [String]? = nil) {
        self.refusal = refusal
        summary = refusal.summary(booted: booted)
        self.lines = lines ?? booted.map(\.line)
    }

    var errorDescription: String? {
        "\(summary), and none Plume booted is idle. Release one, or raise the cap in \(refusal.setting)."
    }
}

nonisolated enum BootCensus {
    /// Admits one more `kind` whose own devices are `own`, against every kind the trackers count,
    /// and marks the devices of other kinds it evicts. Their shutdown is the caller's.
    static func admit(
        _ kind: DeviceBootKind,
        reservationID: String,
        claimID: UUID,
        own: [BootedDevice],
        trackers: [any BootTracker],
        store: DeviceRegistryStore,
        budget: BootBudget,
        now: () -> Date
    ) throws -> OtherKindEvictions {
        trackers.readLive()
        return try store.withLock {
            let loaded = try store.loadBoots()
            var boots = loaded
            let now = now()
            let reserved = VMBootTracker.includingReservations(own, boots: boots)
            let booted = reserved + (try trackers.booted(boots: boots, now: now))
            if let existing = boots[kind, reservationID], VMBootTracker.isLive(existing) {
                throw CLIFailure("\(reservationID) is already reserved by a running Plume")
            }
            let evictions: OtherKindEvictions
            switch budget.admit(kind, booted: booted) {
            case .boot:
                evictions = OtherKindEvictions()
            case .refuse(let refusal):
                throw BootCapReached(refusal, booted: booted)
            case .evictThenBoot(let devices):
                evictions = try trackers.markEvictions(devices.filter { $0.kind != kind }, boots: &boots, now: now)
            }
            let pid = ProcessInfo.processInfo.processIdentifier
            guard let processInstanceID = BootProcessIdentity.running(pid) else {
                throw CLIFailure("couldn't identify this Plume process for the VM reservation")
            }
            boots[kind, reservationID] = BootRecord(
                bootedAt: now, idleSince: nil, claimID: claimID, processID: pid, processInstanceID: processInstanceID
            )
            try store.saveBoots(boots)
            return evictions
        }
    }
}

/// Devices whose count is already known, such as the app's own VMs. They are never shut down.
nonisolated final class FixedBootTracker: BootTracker {
    let kind: DeviceBootKind
    private let devices: [BootedDevice]

    init(kind: DeviceBootKind, devices: [BootedDevice]) {
        self.kind = kind
        self.devices = devices
    }

    func readLive() {}
    func booted(boots: BootRegistry, now: Date) throws -> [BootedDevice] { devices }
    func markShuttingDown(_ ids: [String], boots: inout BootRegistry, now: Date) throws {}
    func shutDown(_ ids: [String]) -> [String] { ids }
}

/// The running app's VMs, asked over its socket. With no app answering, there are none.
nonisolated final class VMBootTracker: BootTracker {
    let kind = DeviceBootKind.vm
    private let app: any DeviceAppClient
    private let socket: String?
    private var vms: [BootedDevice] = []

    init(app: any DeviceAppClient, socket: String?) {
        self.app = app
        self.socket = socket
    }

    /// The states in which a slot's VM holds memory. A stopping one is leaving.
    static let bootedStates: Set<VMSlotState> = [.reserved, .cloning, .starting, .ready]

    static func devices(_ slots: [VMLeaseInfo]) -> [BootedDevice] {
        slots.filter { bootedStates.contains($0.state) || $0.stillRunning == true }
            .map { BootedDevice(kind: .vm, id: $0.key, inUse: $0.owner != nil || $0.state != .failed, bootedByPlume: true, idleSince: $0.owner == nil && $0.state == .failed ? .distantPast : nil) }
    }

    func readLive() {
        guard let socket, let response = try? app.send(.listVMs, to: socket), response.ok else {
            vms = []
            return
        }
        vms = Self.devices(response.vms ?? [])
    }

    func booted(boots: BootRegistry, now: Date) throws -> [BootedDevice] {
        Self.includingReservations(vms, boots: boots)
    }

    static func isLive(_ record: BootRecord) -> Bool {
        guard let pid = record.processID, let instance = record.processInstanceID else { return false }
        return BootProcessIdentity.running(pid) == instance
    }

    static func includingReservations(_ devices: [BootedDevice], boots: BootRegistry) -> [BootedDevice] {
        var result = devices
        let known = Set(devices.filter { $0.kind == .vm }.map(\.id))
        for id in boots.ids(of: .vm) where !known.contains(id) {
            guard let record = boots[.vm, id], isLive(record) else { continue }
            result.append(BootedDevice(kind: .vm, id: id, inUse: true, bootedByPlume: true))
        }
        return result
    }
    func markShuttingDown(_ ids: [String], boots: inout BootRegistry, now: Date) throws {}
    func shutDown(_ ids: [String]) -> [String] {
        guard let socket else { return ids }
        return ids.filter { (try? app.send(.evictIdleVM(.init(key: $0)), to: socket).ok) != true }
    }
}

/// The iOS Simulators, for a claim of another kind.
nonisolated final class SimulatorBootTracker: BootTracker {
    let kind = DeviceBootKind.simulator
    private let pool: SimulatorPool
    private var live: [Simulator]?
    private var readAt = Date.distantPast
    private var available = false

    init(
        store: DeviceRegistryStore,
        environment: any SimulatorEnvironment,
        log: @escaping (String) -> Void = { _ in },
        onFreshGuest: @escaping (String) -> Void = { _ in }
    ) {
        pool = SimulatorPool(store: store, environment: environment, limits: DeviceLimits(), warn: log, log: log, onFreshGuest: onFreshGuest)
    }

    /// Without an Xcode no simulator can be up, and only a boot in flight counts.
    func readLive() {
        readAt = pool.environment.now()
        available = pool.environment.isAvailable()
        guard available else {
            live = nil
            return
        }
        live = pool.listForCensus()
    }

    func booted(boots: BootRegistry, now: Date) throws -> [BootedDevice] {
        if live == nil, available {
            throw CLIFailure("couldn't count running simulators; try the claim again")
        }
        var state = SimulatorPool.State(registry: try pool.store.loadSimulators(), boots: boots)
        let readSecond = Date(timeIntervalSince1970: floor(readAt.timeIntervalSince1970))
        _ = SimulatorPool.sweep(&state, live: live, readAt: readSecond, now: now, budget: pool.limits.budget, shutsDown: false, isProcessAlive: pool.environment.isProcessAlive)
        var result = SimulatorPool.bootedDevices(state, live: live ?? [])
        let known = Set(result.map(\.id))
        for id in state.boots.ids(of: .simulator) where !known.contains(id) {
            guard (state.boots[.simulator, id]?.bootedAt ?? .distantPast) >= readSecond else { continue }
            result.append(BootedDevice(kind: .simulator, id: id, inUse: true, bootedByPlume: true))
        }
        return result
    }

    func markShuttingDown(_ ids: [String], boots: inout BootRegistry, now: Date) throws {
        var registry = try pool.store.loadSimulators()
        SimulatorPool.markShuttingDown(ids, in: &registry, now: now)
        try pool.store.saveSimulators(registry)
    }

    func shutDown(_ ids: [String]) -> [String] { pool.shutDownEvicted(ids) }
}

/// The Android emulators, for a claim of another kind.
nonisolated final class EmulatorBootTracker: BootTracker {
    let kind = DeviceBootKind.emulator
    private let pool: DevicePool
    private var live: DevicePool.Live?
    private var shutdowns: [String: DevicePool.EmulatorShutdown] = [:]

    init(store: DeviceRegistryStore, environment: any DeviceEnvironment, log: @escaping (String) -> Void = { _ in }) {
        pool = DevicePool(store: store, environment: environment, warn: log, log: log)
    }

    func readLive() { live = pool.readLive() }

    func booted(boots: BootRegistry, now: Date) throws -> [BootedDevice] {
        let live = live ?? pool.readLive()
        if pool.environment.hasADB, case .failure(let error) = live.devices { throw error }
        var registry = try pool.store.load()
        _ = registry.reap(liveKeys: live.liveKeys, emulatorAVDs: live.emulatorAVDs, readAt: Date(timeIntervalSince1970: floor(live.readAt.timeIntervalSince1970)), now: now)
        for avd in registry.pendingAVDs {
            guard let pid = boots[.emulator, avd]?.processID, !pool.environment.isProcessAlive(pid) else { continue }
            registry.pending[DeviceRegistry.pendingKey(avd: avd)] = nil
        }
        var sweptBoots = boots
        _ = DevicePool.sweepBoots(&sweptBoots, registry: registry, live: live, now: now, budget: pool.limits.budget, shutsDown: false)
        return DevicePool.bootedEmulators(registry: registry, boots: sweptBoots, live: live, now: now)
    }

    func markShuttingDown(_ ids: [String], boots: inout BootRegistry, now: Date) throws {
        for shutdown in DevicePool.markShuttingDown(ids, boots: &boots, now: now) {
            shutdowns[shutdown.avd] = shutdown
        }
    }

    func shutDown(_ ids: [String]) -> [String] {
        ids.filter { shutdowns[$0] == nil } + pool.finishEmulatorShutdowns(ids.compactMap { shutdowns[$0] })
    }
}
