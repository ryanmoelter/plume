import Foundation

nonisolated struct DeviceOwnerInfo: Equatable, Sendable {
    var worktree: String
    var branch: String?
}

/// Everything the pool asks of the machine, so tests can fake adb, the emulator and git.
nonisolated protocol DeviceEnvironment: AnyObject {
    var hasADB: Bool { get }
    var processID: Int32 { get }
    func isProcessAlive(_ pid: Int32) -> Bool
    func now() -> Date
    /// Every device adb lists, emulators included. Throws when adb can't be run.
    func adbDevices() throws -> [PhysicalDevice]
    /// The device's `ro.serialno`, or nil when the read fails.
    func hardwareSerial(of serial: String) -> String?
    /// The AVD behind each running emulator's serial, booting ones included.
    func emulatorAVDs() -> [String: String]
    func emulatorInstanceIDs() -> [String: String]
    /// Best effort: an AVD's `config.ini` first, else the screen adb reports.
    func form(of device: PhysicalDevice, avd: String?) -> DeviceForm?
    /// The AVDs that could be booted, in preference order. Throws when the emulator isn't installed.
    func avds() throws -> [String]
    func avdForm(_ avd: String) -> DeviceForm?
    /// Boots `avd` and waits until it finishes booting. Returns its serial.
    func boot(avd: String, log: (String) -> Void, onDiscovered: (String, String) -> Void) throws -> String
    /// Stops the emulator and waits until adb no longer lists it.
    func shutDownEmulator(serial: String) throws
    /// The enclosing git worktree, or nil outside one.
    func ownerInfo() -> DeviceOwnerInfo?
    func sleep(_ seconds: TimeInterval)
}

nonisolated extension DeviceEnvironment {
    var hasADB: Bool { true }
    var processID: Int32 { ProcessInfo.processInfo.processIdentifier }
    func isProcessAlive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 || errno == EPERM }
}

nonisolated struct DeviceClaimant: Equatable, Sendable {
    var owner: DeviceLeaseOwner
    var worktree: String?
    var branch: String?
}

nonisolated enum DeviceKindFilter: String, CaseIterable, Sendable {
    case emulator
    case physical
    case any

    func admits(isEmulator: Bool) -> Bool {
        switch self {
        case .emulator: isEmulator
        case .physical: !isEmulator
        case .any: true
        }
    }
}

nonisolated enum DevicePoolError: Error, Equatable {
    /// `key` is leased by another owner.
    case conflict(key: String, lease: DeviceLease)
    /// The device's AVD is booting for another claimant, who hasn't leased it yet.
    case booting(key: String, pending: PendingDevice)
    /// Nothing free matches. `leaseLines` describes what holds the devices.
    case exhausted(leaseLines: [String])
}

nonisolated struct DeviceListingRow: Encodable, Equatable {
    var serial: String?
    var kind: DeviceKind
    var avd: String?
    var form: DeviceForm?
    /// adb's word for the device (`device`, `offline`, `unauthorized`), `booting` for a pending
    /// boot, `reserving` for a pending remote claim, `remote` for a remote lease adb doesn't list,
    /// or `absent` for a local lease adb doesn't list.
    var state: String
    var lease: DeviceLease?
    var pending: PendingDevice?
}

/// The lease operations behind `plume devices`. Each takes the registry lock, reaps, mutates and
/// saves. `acquire` releases the lock around an emulator boot; its pending entry is what keeps a
/// second claimant from booting the same AVD meanwhile.
///
/// Every running emulator counts against the caps, but Plume only ever shuts down one it booted,
/// which `booted.json` records: once idle for the grace period, or to make room for a boot.
/// `docs/device-leases.md` is the reference.
nonisolated final class DevicePool {
    static let defaultTTL: TimeInterval = 3600
    /// A cold boot can run past five minutes, and an expired pending entry invites a double boot.
    static let pendingBootTTL: TimeInterval = 900

    let store: DeviceRegistryStore
    let environment: any DeviceEnvironment
    let limits: DeviceLimits
    /// The other kinds a boot counts against the total cap, and may evict to stay under it.
    let otherKinds: [any BootTracker]
    let warn: (String) -> Void
    let log: (String) -> Void

    init(
        store: DeviceRegistryStore,
        environment: any DeviceEnvironment,
        limits: DeviceLimits = DeviceLimits(),
        otherKinds: [any BootTracker] = [],
        warn: @escaping (String) -> Void,
        log: @escaping (String) -> Void
    ) {
        self.store = store
        self.environment = environment
        self.limits = limits
        self.otherKinds = otherKinds
        self.warn = warn
        self.log = log
    }

    /// What adb and the emulator report, read before the lock is taken.
    struct Live {
        var devices: Result<[PhysicalDevice], any Error>
        var emulatorAVDs: [String: String]
        var emulatorInstanceIDs: [String: String] = [:]
        /// Each listed physical device's lease key, by adb serial.
        var phoneKeys: [String: String] = [:]
        var readAt: Date

        func key(of serial: String) -> String { phoneKeys[serial] ?? serial }

        /// The listed serials and their lease keys, which `reap` keeps leases on.
        var liveKeys: Set<String> {
            let serials = ((try? devices.get()) ?? []).map(\.serial)
            return Set(serials).union(serials.map(key(of:)))
        }

        /// Each phone's ready serials by lease key, USB first, then an mDNS name, then an address.
        var connections: [String: [String]] {
            func rank(_ serial: String) -> Int {
                !ADBWireless.isNetworkSerial(serial) ? 0 : ADBWireless.address(serial) == nil ? 1 : 2
            }
            let ready = ((try? devices.get()) ?? []).filter { $0.isReady && phoneKeys[$0.serial] != nil }.map(\.serial)
            return Dictionary(grouping: ready, by: key(of:)).mapValues { serials in
                serials.enumerated()
                    .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
                    .map(\.element)
            }
        }

        /// Whether a claim may hand out `serial`: not a phone, or the phone's preferred connection.
        func isPreferredConnection(_ serial: String) -> Bool {
            guard phoneKeys[serial] != nil else { return true }
            return connections[key(of: serial)]?.first == serial
        }
    }

    private struct Snapshot {
        var registry: DeviceRegistry
        var live: Live
        var reaped: [String]
        /// `booted.json`, saved after the body when it changed.
        var boots: BootRegistry
        /// Set when `trackPhones` changed a lease, which the registry must save.
        var tracked = false

        var emulatorAVDs: [String: String] { live.emulatorAVDs }

        /// Throws adb's failure, for the operations that can't work without it.
        func connected() throws -> [PhysicalDevice] { try live.devices.get() }
    }

    func readLive() -> Live {
        let readAt = environment.now()
        let devices = Result { try environment.adbDevices() }
        return Live(
            devices: devices,
            emulatorAVDs: environment.emulatorAVDs(),
            emulatorInstanceIDs: environment.emulatorInstanceIDs(),
            phoneKeys: phoneKeys(of: (try? devices.get()) ?? []),
            readAt: readAt
        )
    }

    /// Reads `ro.serialno` only from a ready Wi-Fi device, since a USB serial already is one.
    private func phoneKeys(of devices: [PhysicalDevice]) -> [String: String] {
        var keys: [String: String] = [:]
        for device in devices where !Self.isEmulator(device.serial) && !Self.isRemoteSerial(device.serial) {
            let hardware = device.isReady && device.isNetwork ? environment.hardwareSerial(of: device.serial) : nil
            keys[device.serial] = DeviceRegistry.phoneKey(adbSerial: device.serial, hardwareSerial: hardware)
        }
        return keys
    }

    /// Reaps, sweeps the emulator boot rows, then runs `body` under the lock. adb is read first,
    /// so the lock is held only for file I/O. When adb fails, reaping goes by expiry alone, so a
    /// missing or hung adb never stops a release. `reapsLeases` false leaves every lease alone, as
    /// the app must for leases that aren't its own. When `shutsDown`, the emulators Plume booted
    /// whose grace ran out shut down after the lock is released; only commands that change who
    /// holds a device do that, so a `list` never stops an emulator.
    private func withReaped<T>(
        live: Live? = nil,
        warnReaped: Bool = true,
        reapsLeases: Bool = true,
        shutsDown: Bool = false,
        _ body: (inout Snapshot) throws -> T
    ) throws -> T {
        let live = live ?? readLive()
        var shutdowns: [EmulatorShutdown] = []
        let outcome: Result<T, any Error> = try store.withLock {
            var registry = try store.load()
            let unreapedPending = registry.pendingAVDs
            let now = environment.now()
            var reaped = registry.reap(liveKeys: live.liveKeys, emulatorAVDs: live.emulatorAVDs, readAt: Date(timeIntervalSince1970: floor(live.readAt.timeIntervalSince1970)), now: now)
            let loadedBoots = try store.loadBoots()
            var boots = loadedBoots
            for avd in registry.pendingAVDs {
                guard let pid = boots[.emulator, avd]?.processID, !environment.isProcessAlive(pid) else { continue }
                registry.pending[DeviceRegistry.pendingKey(avd: avd)] = nil
                reaped.append("reaped stale pending boot of \(avd)")
            }
            if !reapsLeases { reaped = [] }
            let tracked = reapsLeases && registry.trackPhones(phoneKeys: live.phoneKeys, connections: live.connections)
            let swept = Self.sweepBoots(&boots, registry: registry, live: live, now: now, budget: limits.budget, shutsDown: shutsDown)
            shutdowns = swept.shutdowns
            if warnReaped { (reaped + swept.messages).forEach(warn) }
            var snapshot = Snapshot(registry: registry, live: live, reaped: reaped + swept.messages, boots: boots, tracked: tracked)
            let outcome = Result { try body(&snapshot) }
            var saved = if case .success = outcome { snapshot.boots } else { boots }
            if !reapsLeases {
                for avd in unreapedPending where saved[.emulator, avd] == nil {
                    saved[.emulator, avd] = loadedBoots[.emulator, avd]
                }
            }
            if saved != loadedBoots { try store.saveBoots(saved) }
            return outcome
        }
        finishEmulatorShutdowns(shutdowns)
        return try outcome.get()
    }

    private func saveIfReaped(_ snapshot: Snapshot) throws {
        if !snapshot.reaped.isEmpty || snapshot.tracked { try store.save(snapshot.registry) }
    }

    private func newLease(
        for device: PhysicalDevice, avd: String?, form: DeviceForm?, claimant: DeviceClaimant, ttl: TimeInterval, now: Date
    ) -> DeviceLease {
        let isEmulator = Self.isEmulator(device.serial)
        return DeviceLease(
            kind: isEmulator ? .emulator : .physical,
            serial: device.serial,
            avd: avd,
            form: form,
            model: device.model,
            owner: claimant.owner,
            worktree: claimant.worktree,
            branch: claimant.branch,
            claimedAt: now,
            expiresAt: now.addingTimeInterval(ttl)
        )
    }

    static func isEmulator(_ serial: String) -> Bool { serial.hasPrefix("emulator-") }

    /// Device Streaming attaches its devices as `localhost:<port>`. Only `--kind=remote` leases
    /// one, through the app that holds its reservation.
    static func isRemoteSerial(_ serial: String) -> Bool { serial.hasPrefix("localhost:") }

    /// The forms of the devices a `--form` claim might lease, read before the lock is taken: a
    /// physical device's costs `adb shell` round trips, which must not hold every other claimant up.
    /// A device another owner holds is skipped, since the claim can't take it.
    private func formsOutsideLock(live: Live, claimant: DeviceClaimant, of serials: (PhysicalDevice) -> Bool) -> [String: DeviceForm] {
        guard let devices = try? live.devices.get() else { return [:] }
        let leased = (try? store.load())?.devices ?? [:]
        var forms: [String: DeviceForm] = [:]
        for device in devices where device.isReady && !Self.isRemoteSerial(device.serial) && serials(device) {
            let held = leased[live.key(of: device.serial)]
            if let held, held.owner != claimant.owner { continue }
            if let form = held?.form ?? environment.form(of: device, avd: live.emulatorAVDs[device.serial]) {
                forms[device.serial] = form
            }
        }
        return forms
    }

    /// An emulator's form comes from its AVD's `config.ini`, which costs no adb round trip.
    private func cheapForm(avd: String?) -> DeviceForm? { avd.flatMap(environment.avdForm) }

    /// Claims one connected device. Claiming your own lease again renews it. The key is the
    /// lease's registry key, which for a remote device isn't its serial.
    func claimSerial(_ serial: String, claimant: DeviceClaimant, ttl: TimeInterval) throws -> (key: String, lease: DeviceLease, reused: Bool) {
        try withReaped(shutsDown: true) { snapshot in
            let now = environment.now()
            guard let device = try snapshot.connected().first(where: { $0.serial == serial }) else {
                try saveIfReaped(snapshot)
                throw CLIFailure("\(serial) is not a connected device (not in `adb devices`)")
            }
            let phone = snapshot.live.key(of: serial)
            let key = snapshot.registry.devices[phone] != nil ? phone : snapshot.registry.leaseKey(for: serial) ?? phone
            if var held = snapshot.registry.devices[key] {
                guard held.owner == claimant.owner else { throw DevicePoolError.conflict(key: key, lease: held) }
                held.expiresAt = now.addingTimeInterval(ttl)
                snapshot.registry.devices[key] = held
                try store.save(snapshot.registry)
                return (key, held, true)
            }
            if Self.isRemoteSerial(serial) {
                try saveIfReaped(snapshot)
                throw CLIFailure("\(serial) is a remote device; reserve one with --kind=remote")
            }
            guard device.isReady else {
                try saveIfReaped(snapshot)
                throw CLIFailure("\(serial) is \(Self.adbWord(device.state)), not ready to use")
            }
            let avd = snapshot.emulatorAVDs[serial]
            if let avd, let booting = snapshot.registry.pending[DeviceRegistry.pendingKey(avd: avd)],
               booting.owner != claimant.owner || snapshot.boots[.emulator, avd]?.processID.map(environment.isProcessAlive) == true {
                try saveIfReaped(snapshot)
                throw DevicePoolError.booting(key: DeviceRegistry.pendingKey(avd: avd), pending: booting)
            }
            if let avd, snapshot.boots[.emulator, avd]?.isShuttingDown(at: now) == true {
                try saveIfReaped(snapshot)
                throw CLIFailure("\(serial) (\(avd)) is shutting down; claim again in a moment")
            }
            let lease = newLease(for: device, avd: avd, form: cheapForm(avd: avd), claimant: claimant, ttl: ttl, now: now)
            snapshot.registry.devices[key] = lease
            if let avd { snapshot.boots[.emulator, avd]?.idleSince = nil }
            try store.save(snapshot.registry)
            return (key, lease, false)
        }
    }

    private enum AcquirePlan {
        case leased(key: String, serial: String, lease: DeviceLease, reused: Bool)
        /// A boot must first count the other kinds, which is read outside the lock.
        case needsCensus
        case boot(BootTicket)
    }

    /// A boot admitted under the caps, with its pending entry and boot row written.
    struct BootTicket {
        var avd: String
        var claimID: UUID
        var evict: [EmulatorShutdown]
        var others: OtherKindEvictions
    }

    /// Gets a free device matching the filters, or boots one, and claims it. A booted device is
    /// preferred, and is the only way to a physical one; otherwise an AVD that is neither running
    /// nor already booting for someone is started, once the caps admit it.
    func acquire(
        claimant: DeviceClaimant,
        ttl: TimeInterval,
        kind: DeviceKindFilter,
        form: DeviceForm?
    ) throws -> (key: String, serial: String, lease: DeviceLease, reused: Bool) {
        try withReaped(shutsDown: true) { try saveIfReaped($0) }
        var live = readLive()
        var forms = form == nil ? [:] : formsOutsideLock(live: live, claimant: claimant) { kind.admits(isEmulator: Self.isEmulator($0.serial)) }
        // `emulator -list-avds` can be slow, so it runs before the lock too.
        let avdList = kind == .physical ? nil : Result { try environment.avds() }
        let plan = { (counted: Bool) in
            try self.plan(claimant: claimant, ttl: ttl, kind: kind, form: form, live: live, forms: forms, avdList: avdList, countsOtherKinds: counted)
        }
        var chosen = try plan(otherKinds.isEmpty)
        if case .needsCensus = chosen {
            otherKinds.readLive()
            live = readLive()
            forms = form == nil ? [:] : formsOutsideLock(live: live, claimant: claimant) { kind.admits(isEmulator: Self.isEmulator($0.serial)) }
            chosen = try plan(true)
        }

        switch chosen {
        case .leased(let key, let serial, let lease, let reused):
            return (key, serial, lease, reused)
        case .needsCensus:
            preconditionFailure("a counted plan never needs a census")
        case .boot(let ticket):
            try evict(for: ticket)
            let avd = ticket.avd
            let serial: String
            do {
                serial = try environment.boot(avd: avd, log: log) { serial, identity in
                    try? self.store.withLock {
                        var boots = try self.store.loadBoots()
                        guard boots[.emulator, avd]?.claimID == ticket.claimID else { return }
                        boots[.emulator, avd]?.emulatorSerial = serial
                        boots[.emulator, avd]?.emulatorInstanceID = identity
                        try self.store.saveBoots(boots)
                    }
                }
            } catch {
                abandonBoot(avd, claimID: ticket.claimID)
                throw error
            }
            return try withReaped { snapshot in
                let now = environment.now()
                guard snapshot.boots[.emulator, avd]?.claimID == ticket.claimID else {
                    throw CLIFailure("the boot claim for \(avd) expired or was replaced; claim again")
                }
                snapshot.registry.pending[DeviceRegistry.pendingKey(avd: avd)] = nil
                let instanceID = snapshot.boots[.emulator, avd]?.emulatorInstanceID
                Self.recordFinishedBoot(avd, serial: serial, instanceID: instanceID, in: &snapshot.boots, now: now)
                if let held = snapshot.registry.devices[serial], held.owner != claimant.owner {
                    try store.save(snapshot.registry)
                    throw DevicePoolError.conflict(key: serial, lease: held)
                }
                let lease = DeviceLease(
                    kind: .emulator,
                    serial: serial,
                    avd: avd,
                    form: environment.avdForm(avd),
                    owner: claimant.owner,
                    worktree: claimant.worktree,
                    branch: claimant.branch,
                    claimedAt: now,
                    expiresAt: now.addingTimeInterval(ttl)
                )
                snapshot.registry.devices[serial] = lease
                try store.save(snapshot.registry)
                return (serial, serial, lease, false)
            }
        }
    }

    private func plan(
        claimant: DeviceClaimant,
        ttl: TimeInterval,
        kind: DeviceKindFilter,
        form: DeviceForm?,
        live: Live,
        forms: [String: DeviceForm],
        avdList: Result<[String], any Error>?,
        countsOtherKinds: Bool
    ) throws -> AcquirePlan {
        try withReaped(live: live) { snapshot in
            let now = environment.now()
            let runningAVDs = Set(snapshot.emulatorAVDs.values)
            let pendingAVDs = snapshot.registry.pendingAVDs
            let registry = snapshot.registry
            let boots = snapshot.boots
            let live = snapshot.live
            func isMine(_ device: PhysicalDevice) -> Bool { registry.devices[live.key(of: device.serial)]?.owner == claimant.owner }
            let ready = try snapshot.connected().filter {
                $0.isReady && !Self.isRemoteSerial($0.serial) && live.isPreferredConnection($0.serial)
            }
            // A device the claimant already holds comes first, so claiming again renews it.
            for device in ready.filter(isMine) + ready.filter({ !isMine($0) }) {
                let isEmulator = Self.isEmulator(device.serial)
                guard kind.admits(isEmulator: isEmulator) else { continue }
                let key = live.key(of: device.serial)
                let held = snapshot.registry.devices[key]
                if let held, held.owner != claimant.owner { continue }
                let avd = snapshot.emulatorAVDs[device.serial]
                // Booted for another claimant who hasn't leased it yet. The claimant's own boot is
                // theirs to lease, as after an interrupted claim.
                if let avd, held == nil, let pending = registry.pending[DeviceRegistry.pendingKey(avd: avd)] {
                    if pending.owner != claimant.owner { continue }
                    if let pid = boots[.emulator, avd]?.processID, environment.isProcessAlive(pid) { continue }
                }
                if let avd, held == nil, boots[.emulator, avd]?.isShuttingDown(at: now) == true { continue }
                // A device that appeared after the forms were read has none, and fails a --form filter.
                let deviceForm = held?.form ?? forms[device.serial] ?? cheapForm(avd: avd)
                if let form, deviceForm != form { continue }

                var lease = held ?? newLease(for: device, avd: avd, form: deviceForm, claimant: claimant, ttl: ttl, now: now)
                lease.expiresAt = now.addingTimeInterval(ttl)
                snapshot.registry.devices[key] = lease
                if let avd {
                    snapshot.registry.pending[DeviceRegistry.pendingKey(avd: avd)] = nil
                    snapshot.boots[.emulator, avd]?.idleSince = nil
                }
                try store.save(snapshot.registry)
                return .leased(key: key, serial: lease.serial ?? device.serial, lease: lease, reused: held != nil)
            }

            guard let avdList else {
                try saveIfReaped(snapshot)
                throw DevicePoolError.exhausted(leaseLines: Self.leaseLines(snapshot.registry, now: now))
            }
            let avds = try avdList.get()
            guard !avds.isEmpty else {
                try saveIfReaped(snapshot)
                throw CLIFailure("no AVDs to boot; create one in Android Studio's Device Manager first")
            }
            let target = avds.first { avd in
                !runningAVDs.contains(avd) && !pendingAVDs.contains(avd) && (form == nil || environment.avdForm(avd) == form)
            }
            guard let target else {
                try saveIfReaped(snapshot)
                throw DevicePoolError.exhausted(leaseLines: Self.leaseLines(snapshot.registry, now: now))
            }
            guard countsOtherKinds else {
                try saveIfReaped(snapshot)
                return .needsCensus
            }
            let ticket = try admitBoot(target, owner: claimant.owner, in: &snapshot, now: now)
            try store.save(snapshot.registry)
            return .boot(ticket)
        }
    }

    /// Runs the budget for one more emulator, marks what it evicts, and records the boot: its
    /// pending entry, and its row before the boot, so a claim killed mid-boot leaves an emulator
    /// Plume shuts down after its grace, not one that reads as started by hand. Saving the
    /// registry is the caller's.
    private func admitBoot(_ avd: String, owner: DeviceLeaseOwner, in snapshot: inout Snapshot, now: Date) throws -> BootTicket {
        if let row = snapshot.boots[.emulator, avd], row.bootedAt.timeIntervalSince1970 >= floor(snapshot.live.readAt.timeIntervalSince1970) {
            throw CLIFailure("\(avd) changed while checking running devices; try the claim again")
        }
        let own = Self.bootedEmulators(registry: snapshot.registry, boots: snapshot.boots, live: snapshot.live, now: now)
        let booted = own + (try otherKinds.booted(boots: snapshot.boots, now: now))
        var evict: [EmulatorShutdown] = []
        var others = OtherKindEvictions()
        var evictionCount = 0
        switch limits.budget.admit(.emulator, booted: booted) {
        case .boot:
            break
        case .evictThenBoot(let devices):
            evictionCount = devices.count
            evict = Self.markShuttingDown(devices.filter { $0.kind == .emulator }.map(\.id), boots: &snapshot.boots, now: now)
            others = try otherKinds.markEvictions(devices.filter { $0.kind != .emulator }, boots: &snapshot.boots, now: now)
        case .refuse(let refusal):
            let shown = if case .kindCap = refusal { own } else { booted }
            throw BootCapReached(refusal, booted: booted, lines: shown.map(\.line))
        }
        snapshot.registry.pending[DeviceRegistry.pendingKey(avd: avd)] = PendingDevice(
            owner: owner,
            kind: .emulator,
            avd: avd,
            startedAt: now,
            expiresAt: now.addingTimeInterval(Self.pendingBootTTL + Double(evictionCount) * Self.shutdownTimeout)
        )
        let claimID = UUID()
        snapshot.boots[.emulator, avd] = BootRecord(bootedAt: now, idleSince: nil, claimID: claimID, processID: environment.processID)
        return BootTicket(avd: avd, claimID: claimID, evict: evict, others: others)
    }

    /// Shuts down what the ticket evicted. A failure abandons the boot.
    private func evict(for ticket: BootTicket) throws {
        guard !ticket.evict.isEmpty || !ticket.others.isEmpty else { return }
        log("at a device cap; shutting down the device Plume booted that has been idle longest")
        let failed = finishEmulatorShutdowns(ticket.evict).map { "emulator \($0)" } + ticket.others.shutDown()
        guard failed.isEmpty else {
            abandonBoot(ticket.avd, claimID: ticket.claimID)
            throw CLIFailure("couldn't shut down \(failed.joined(separator: ", ")) to stay under the device caps")
        }
    }

    /// Drops the boot's pending entry, and its row unless the emulator came up anyway.
    private func abandonBoot(_ avd: String, claimID: UUID) {
        let running = Set(environment.emulatorAVDs().values).contains(avd)
        try? store.withLock {
            var boots = try store.loadBoots()
            guard boots[.emulator, avd]?.claimID == claimID else { return }
            var registry = try store.load()
            if registry.pending.removeValue(forKey: DeviceRegistry.pendingKey(avd: avd)) != nil { try store.save(registry) }
            if !running, boots[.emulator, avd] != nil {
                boots[.emulator, avd] = nil
                try store.saveBoots(boots)
            }
        }
    }

    /// Dated at the finish, so a sweep that read the emulators mid-boot sees a row newer than its
    /// list. A device tab's hold carries over.
    private static func recordFinishedBoot(_ avd: String, serial: String?, instanceID: String?, in boots: inout BootRegistry, now: Date) {
        boots[.emulator, avd] = BootRecord(bootedAt: now, idleSince: nil, shownUntil: boots[.emulator, avd]?.shownUntil, emulatorSerial: serial, emulatorInstanceID: instanceID)
    }

    // MARK: Device tabs

    /// For a device tab's own boot: admits `avd` under the caps as a claim would, records the
    /// boot, and shuts down what it evicts. The tab boots the emulator itself, then calls
    /// `finishTabBoot`. Leaves every lease alone, since the app may only reap its own.
    func beginTabBoot(avd: String, owner: DeviceLeaseOwner) throws -> UUID {
        try withReaped(warnReaped: false, reapsLeases: false, shutsDown: true) { _ in }
        otherKinds.readLive()
        let ticket: BootTicket = try withReaped(warnReaped: false, reapsLeases: false) { snapshot in
            let now = environment.now()
            if environment.hasADB { _ = try snapshot.connected() }
            guard !snapshot.emulatorAVDs.values.contains(avd) else {
                throw CLIFailure("\(avd) is already running; choose it from the running devices")
            }
            if let pending = snapshot.registry.pending[DeviceRegistry.pendingKey(avd: avd)] {
                throw CLIFailure("\(avd) is already booting for \(pending.owner)")
            }
            let ticket = try admitBoot(avd, owner: owner, in: &snapshot, now: now)
            snapshot.boots[.emulator, avd]?.shownUntil = now.addingTimeInterval(Self.shownHold)
            var persisted = try store.load()
            persisted.pending[DeviceRegistry.pendingKey(avd: avd)] = snapshot.registry.pending[DeviceRegistry.pendingKey(avd: avd)]
            try store.save(persisted)
            return ticket
        }
        try evict(for: ticket)
        return ticket.claimID
    }

    func finishTabBoot(avd: String, claimID: UUID, instance: (serial: String, id: String)?) {
        guard let instance else { return abandonBoot(avd, claimID: claimID) }
        try? store.withLock {
            var boots = try store.loadBoots()
            guard boots[.emulator, avd]?.claimID == claimID else { return }
            var registry = try store.load()
            if registry.pending.removeValue(forKey: DeviceRegistry.pendingKey(avd: avd)) != nil { try store.save(registry) }
            let now = environment.now()
            Self.recordFinishedBoot(avd, serial: instance.serial, instanceID: instance.id, in: &boots, now: now)
            boots[.emulator, avd]?.shownUntil = now.addingTimeInterval(Self.shownHold)
            try store.saveBoots(boots)
        }
    }

    /// The app's periodic reap: renews the hold of each AVD a device tab shows, then shuts down the
    /// emulators whose grace ran out. Leaves every lease alone.
    func sweepBoots(showing shown: Set<String>) throws {
        try store.withLock {
            var boots = try store.loadBoots()
            let before = boots
            let until = environment.now().addingTimeInterval(Self.shownHold)
            for avd in shown where boots[.emulator, avd] != nil {
                boots[.emulator, avd]?.shownUntil = until
                boots[.emulator, avd]?.idleSince = nil
            }
            if boots != before { try store.saveBoots(boots) }
        }
        try withReaped(warnReaped: false, reapsLeases: false, shutsDown: true) { _ in }
    }

    /// The lease removed, or nil when `key` wasn't leased. Another owner's lease needs `force`.
    func release(_ key: String, owner: DeviceLeaseOwner, force: Bool) throws -> DeviceLease? {
        try withReaped(shutsDown: true) { snapshot in
            guard let held = snapshot.registry.devices[key] else {
                try saveIfReaped(snapshot)
                return nil
            }
            guard held.owner == owner || force else { throw DevicePoolError.conflict(key: key, lease: held) }
            Self.endLease(key, in: &snapshot, now: environment.now())
            try store.save(snapshot.registry)
            return held
        }
    }

    /// Releases every local lease `owner` holds, and returns them by key. A remote lease is left for
    /// the app holding its reservation to release.
    func releaseMine(owner: DeviceLeaseOwner) throws -> [(key: String, lease: DeviceLease)] {
        try withReaped(shutsDown: true) { snapshot in
            let mine = snapshot.registry.devices
                .filter { $0.value.owner == owner && $0.value.kind != .remote }
                .sorted { $0.key < $1.key }
            for (key, _) in mine { Self.endLease(key, in: &snapshot, now: environment.now()) }
            if mine.isEmpty { try saveIfReaped(snapshot) } else { try store.save(snapshot.registry) }
            return mine.map { (key: $0.key, lease: $0.value) }
        }
    }

    /// The lease at `key`, after reaping. Another owner's lease throws unless `force`.
    func lease(_ key: String, owner: DeviceLeaseOwner, force: Bool) throws -> DeviceLease? {
        try withReaped { snapshot in
            try saveIfReaped(snapshot)
            guard let held = snapshot.registry.devices[key] else { return nil }
            guard held.owner == owner || force else { throw DevicePoolError.conflict(key: key, lease: held) }
            return held
        }
    }

    func remoteLeases(ownedBy owner: DeviceLeaseOwner) throws -> [(key: String, lease: DeviceLease)] {
        try store.load().devices
            .filter { $0.value.owner == owner && $0.value.kind == .remote }
            .sorted { $0.key < $1.key }
            .map { (key: $0.key, lease: $0.value) }
    }

    /// The registry key a command names: a key itself, a remote or physical lease's current adb
    /// serial, or a Wi-Fi serial of a phone leased under another connection.
    func leaseKey(for serial: String) throws -> String {
        if let key = try store.load().leaseKey(for: serial) { return key }
        guard ADBWireless.isNetworkSerial(serial) else { return serial }
        return DeviceRegistry.phoneKey(adbSerial: serial, hardwareSerial: environment.hardwareSerial(of: serial))
    }

    /// The remote lease `owner` holds, not yet renewed, since the reservation behind it has to be
    /// extended first. A pending claim of `owner`'s that failed is dropped, so the next one starts
    /// afresh.
    func heldRemoteLease(owner: DeviceLeaseOwner) throws -> (key: String, lease: DeviceLease)? {
        try withReaped { snapshot in
            let failed = snapshot.registry.pending.filter { key, entry in
                entry.owner == owner && key.hasPrefix(DeviceRegistry.pendingClaimPrefix) && entry.error != nil
            }
            for key in failed.keys { snapshot.registry.pending[key] = nil }
            if failed.isEmpty { try saveIfReaped(snapshot) } else { try store.save(snapshot.registry) }
            return snapshot.registry.devices.sorted(by: { $0.key < $1.key })
                .first(where: { $0.value.owner == owner && $0.value.kind == .remote })
                .map { (key: $0.key, lease: $0.value) }
        }
    }

    /// The owner of a remote lease held by `tabID`, in whichever app owns that tab.
    func remoteOwner(ofTab tabID: UUID) throws -> DeviceLeaseOwner? {
        try withReaped { snapshot in
            try saveIfReaped(snapshot)
            return snapshot.registry.devices.sorted(by: { $0.key < $1.key })
                .first { $0.value.kind == .remote && $0.value.owner.tabID == tabID }?.value.owner
        }
    }

    func renew(_ key: String, owner: DeviceLeaseOwner, ttl: TimeInterval) throws -> DeviceLease {
        try withReaped { snapshot in
            guard var held = snapshot.registry.devices[key] else {
                try saveIfReaped(snapshot)
                throw CLIFailure("\(key) is not leased")
            }
            guard held.owner == owner else { throw DevicePoolError.conflict(key: key, lease: held) }
            held.expiresAt = environment.now().addingTimeInterval(ttl)
            snapshot.registry.devices[key] = held
            try store.save(snapshot.registry)
            return held
        }
    }

    /// Records which build is on the device. False when it has no lease to annotate.
    func noteInstalled(_ key: String, branch: String, worktree: String?) throws -> Bool {
        try withReaped { snapshot in
            guard snapshot.registry.devices[key] != nil else {
                try saveIfReaped(snapshot)
                return false
            }
            snapshot.registry.devices[key]?.installed = .init(branch: branch, worktree: worktree, at: environment.now())
            try store.save(snapshot.registry)
            return true
        }
    }

    /// Notes the tab showing a lease's device. A tab an earlier claim created stays marked so.
    func recordDeviceTab(_ key: String, owner: DeviceLeaseOwner, tabID: UUID, created: Bool) throws {
        try store.withLock {
            var registry = try store.load()
            guard var lease = registry.devices[key], lease.owner == owner else { return }
            lease.deviceTabCreatedByClaim = created || (lease.deviceTabID == tabID && lease.deviceTabCreatedByClaim)
            lease.deviceTabID = tabID
            registry.devices[key] = lease
            try store.save(registry)
        }
    }

    /// Ends a lease; an emulator Plume booted starts its grace period rather than shutting down.
    private static func endLease(_ key: String, in snapshot: inout Snapshot, now: Date) {
        guard let lease = snapshot.registry.devices.removeValue(forKey: key) else { return }
        if lease.kind == .emulator, let avd = lease.avd, snapshot.boots[.emulator, avd]?.isShown(at: now) != true {
            snapshot.boots[.emulator, avd]?.idleSince = now
        }
    }

    /// Reaps now, and returns what went.
    func prune() throws -> [String] {
        try withReaped(warnReaped: false, shutsDown: true) { snapshot in
            try saveIfReaped(snapshot)
            return snapshot.reaped
        }
    }

    /// Live devices merged with their leases, then remote leases and pending entries.
    func listing() throws -> [DeviceListingRow] {
        let snapshot = try withReaped { snapshot in
            try saveIfReaped(snapshot)
            return snapshot
        }
        let connected = try snapshot.connected()
        let registry = snapshot.registry
        let remoteBySerial = registry.remoteLeasesBySerial
        var rows: [DeviceListingRow] = connected.map { device in
            let remote = remoteBySerial[device.serial]?.lease
            let lease = registry.devices[snapshot.live.key(of: device.serial)] ?? remote
            let avd = snapshot.emulatorAVDs[device.serial]
            return DeviceListingRow(
                serial: device.serial,
                kind: remote != nil || Self.isRemoteSerial(device.serial) ? .remote : Self.isEmulator(device.serial) ? .emulator : .physical,
                avd: avd,
                form: lease?.form ?? cheapForm(avd: avd),
                state: Self.adbWord(device.state),
                lease: lease
            )
        }
        let live = snapshot.live.liveKeys
        for (key, lease) in registry.devices.sorted(by: { $0.key < $1.key }) where !live.contains(lease.serial ?? key) && !live.contains(key) {
            let state = lease.kind == .remote ? "remote" : "absent"
            rows.append(DeviceListingRow(serial: lease.serial ?? key, kind: lease.kind, avd: lease.avd, form: lease.form, state: state, lease: lease))
        }
        for (_, pending) in registry.pending.sorted(by: { $0.key < $1.key }) {
            let state = pending.kind == .remote ? "reserving" : "booting"
            rows.append(DeviceListingRow(serial: nil, kind: pending.kind, avd: pending.avd, form: nil, state: state, pending: pending))
        }
        return rows
    }

    static func adbWord(_ state: PhysicalDevice.State) -> String {
        switch state {
        case .ready: "device"
        case .unauthorized: "unauthorized"
        case .offline: "offline"
        case .other(let word): word
        }
    }

    static func leaseLines(_ registry: DeviceRegistry, now: Date) -> [String] {
        var lines: [String] = []
        for (key, lease) in registry.devices.sorted(by: { $0.key < $1.key }) {
            lines.append("  \(key)  \(describe(lease))  held by \(holder(lease)), expires in \(relativeTime(lease.expiresAt.timeIntervalSince(now)))")
        }
        for (key, pending) in registry.pending.sorted(by: { $0.key < $1.key }) {
            let what = pending.avd ?? pending.model ?? key
            let state = pending.kind == .remote ? "(reserving)" : "(booting)"
            lines.append("  \(state)  \(what)  held by \(pending.owner), started \(relativeTime(now.timeIntervalSince(pending.startedAt))) ago")
        }
        return lines
    }

    static func describe(_ lease: DeviceLease) -> String {
        var what = lease.avd ?? lease.model ?? lease.kind.rawValue
        if let form = lease.form { what += " [\(form.rawValue)]" }
        return what
    }

    static func holder(_ lease: DeviceLease) -> String {
        lease.branch.map { "\(lease.owner) (branch \($0))" } ?? lease.owner.description
    }

    static func relativeTime(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        if seconds >= 3600 { return "\(seconds / 3600)h" + String(format: "%02dm", seconds % 3600 / 60) }
        if seconds >= 60 { return "\(seconds / 60)m" }
        return "\(seconds)s"
    }
}
