import Foundation

/// The emulators' side of `booted.json`: which are up, which Plume booted, and their grace.
nonisolated extension DevicePool {
    struct EmulatorShutdown {
        var avd: String
        var token: UUID
        var serial: String?
        var instanceID: String?

        func matches(_ row: BootRecord?) -> Bool {
            row?.shutdownID == token && row?.emulatorSerial == serial && row?.emulatorInstanceID == instanceID
        }
    }
    /// How long a device tab's showing holds an emulator or simulator in use. The app renews it every minute.
    static let shownHold: TimeInterval = 180
    /// How long one `adb emu kill` may take to drop the emulator from adb.
    static let shutdownTimeout: TimeInterval = 60

    /// Every running or booting emulator, keyed by AVD where adb names one, else by serial. One
    /// being shut down is left out, since it is already leaving.
    static func bootedEmulators(registry: DeviceRegistry, boots: BootRegistry, live: Live, now: Date) -> [BootedDevice] {
        let grouped = Dictionary(grouping: live.emulatorAVDs.keys, by: { live.emulatorAVDs[$0]! })
        let serialsByAVD = grouped.mapValues { serials in
            serials.sorted { left, right in
                guard left != right else { return false }
                let avd = live.emulatorAVDs[left]!
                let held = boots[.emulator, avd]?.emulatorSerial
                return left == held ? true : right == held ? false : left < right
            }.first!
        }
        let unnamed = ((try? live.devices.get()) ?? [])
            .map(\.serial)
            .filter { isEmulator($0) && live.emulatorAVDs[$0] == nil }
        let newer = boots.ids(of: .emulator).filter {
            (try? live.devices.get()) == nil || (boots[.emulator, $0]?.bootedAt ?? .distantPast).timeIntervalSince1970 >= floor(live.readAt.timeIntervalSince1970)
        }
        let ids = Set(serialsByAVD.keys).union(unnamed).union(registry.pendingAVDs).union(newer)
        let leasedAVDs = Set(registry.devices.values.filter { $0.kind == .emulator }.compactMap(\.avd))
        var result = ids.sorted().compactMap { id -> BootedDevice? in
            let row = boots[.emulator, id]
            let serial = serialsByAVD[id]
            let matches = serial == nil || row?.emulatorInstanceID != nil && row?.emulatorInstanceID == live.emulatorInstanceIDs[serial!]
            if matches, row?.isShuttingDown(at: now) == true { return nil }
            let inUse = leasedAVDs.contains(id)
                || registry.devices[serialsByAVD[id] ?? id] != nil
                || registry.pendingAVDs.contains(id)
                || row?.isShown(at: now) == true
                || serial == nil && newer.contains(id)
            return BootedDevice(kind: .emulator, id: id, inUse: inUse, bootedByPlume: row != nil && matches, idleSince: inUse || !matches ? nil : row?.idleSince)
        }
        for (avd, serials) in grouped {
            for serial in serials where serial != serialsByAVD[avd] {
                result.append(BootedDevice(kind: .emulator, id: serial, inUse: registry.devices[serial] != nil, bootedByPlume: false))
            }
        }
        return result
    }

    /// Brings each emulator row up to date: drops one whose emulator is gone, starts or stops its
    /// idle clock, and lets a lapsed tab hold or shutdown mark go. When `shutsDown`, marks the
    /// ones whose grace ran out and returns them, for the caller to shut down after the lock.
    static func sweepBoots(
        _ boots: inout BootRegistry,
        registry: DeviceRegistry,
        live: Live,
        now: Date,
        budget: BootBudget,
        shutsDown: Bool
    ) -> (messages: [String], shutdowns: [EmulatorShutdown]) {
        let adbAnswered = (try? live.devices.get()) != nil
        let serials = Set(((try? live.devices.get()) ?? []).map(\.serial))
        let running = Set(live.emulatorAVDs.values).union(serials)
        let pending = registry.pendingAVDs
        let leasedAVDs = Set(registry.devices.values.filter { $0.kind == .emulator }.compactMap(\.avd))
        for id in boots.ids(of: .emulator) {
            guard var row = boots[.emulator, id] else { continue }
            if let serial = row.emulatorSerial, let instance = live.emulatorInstanceIDs[serial], instance != row.emulatorInstanceID {
                boots[.emulator, id] = nil
                continue
            }
            if row.shuttingDownUntil != nil, !row.isShuttingDown(at: now) { row.shuttingDownUntil = nil }
            if row.isShuttingDown(at: now) {
                boots[.emulator, id] = row
                continue
            }
            // A row newer than the adb read is a boot that finished after it.
            if adbAnswered, !running.contains(id), !pending.contains(id), !leasedAVDs.contains(id), row.bootedAt.timeIntervalSince1970 < floor(live.readAt.timeIntervalSince1970) {
                boots[.emulator, id] = nil
                continue
            }
            if row.shownUntil != nil, !row.isShown(at: now) { row.shownUntil = nil }
            let held = leasedAVDs.contains(id) || pending.contains(id) || row.isShown(at: now)
            row.idleSince = held ? nil : row.idleSince ?? now
            boots[.emulator, id] = row
        }
        guard shutsDown else { return ([], []) }
        let expired = budget.expired(bootedEmulators(registry: registry, boots: boots, live: live, now: now), now: now)
        let ids = expired.map(\.id)
        let shutdowns = markShuttingDown(ids, boots: &boots, now: now)
        let messages = expired.map { device in
            "shutting down emulator \(device.id), idle for \(relativeTime(now.timeIntervalSince(device.idleSince ?? now)))"
        }
        return (messages, shutdowns)
    }

    /// Keeps claimants off the emulators until they are gone. Shutdowns run one after another, so
    /// each later one gets longer.
    static func markShuttingDown(_ ids: [String], boots: inout BootRegistry, now: Date) -> [EmulatorShutdown] {
        ids.enumerated().compactMap { index, id in
            guard let row = boots[.emulator, id] else { return nil }
            let token = UUID()
            boots[.emulator, id]?.shuttingDownUntil = now.addingTimeInterval(shutdownTimeout * Double(index + 1) + 60)
            boots[.emulator, id]?.shutdownID = token
            return EmulatorShutdown(avd: id, token: token, serial: row.emulatorSerial, instanceID: row.emulatorInstanceID)
        }
    }

    /// Shuts down emulators marked under the lock, then drops their rows. Returns the ones that
    /// failed, whose rows stay, with the mark cleared, so a later sweep tries again.
    @discardableResult
    func finishEmulatorShutdowns(_ shutdowns: [EmulatorShutdown]) -> [String] {
        guard !shutdowns.isEmpty else { return [] }
        var failed: [String] = []
        for shutdown in shutdowns {
            let id = shutdown.avd
            guard shutdown.matches(try? store.loadBoots()[.emulator, id]),
                  let serial = shutdown.serial, let identity = shutdown.instanceID,
                  environment.emulatorAVDs()[serial] == id,
                  environment.emulatorInstanceIDs()[serial] == identity else {
                failed.append(id)
                continue
            }
            do {
                try environment.shutDownEmulator(serial: serial)
            } catch {
                warn("couldn't shut down emulator \(id): \(error.localizedDescription)")
                failed.append(id)
            }
        }
        try? store.withLock {
            var boots = try store.loadBoots()
            let before = boots
            for shutdown in shutdowns {
                let id = shutdown.avd
                guard shutdown.matches(boots[.emulator, id]) else { continue }
                if failed.contains(id) {
                    boots[.emulator, id]?.shuttingDownUntil = nil
                    boots[.emulator, id]?.shutdownID = nil
                } else {
                    boots[.emulator, id] = nil
                }
            }
            if boots != before { try store.saveBoots(boots) }
        }
        return failed
    }

    func hasTrackedBoots() -> Bool {
        (try? store.loadBoots().ids(of: .emulator).isEmpty == false) ?? false
    }
}
