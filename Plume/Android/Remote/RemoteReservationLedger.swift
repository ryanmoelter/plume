import Foundation

/// Every reservation Plume created and hasn't yet removed, on disk. Reservations are billed, so
/// a crash or force-quit must not leak one past the next launch: `sweep` removes them all.
nonisolated final class RemoteReservationLedger: @unchecked Sendable {
    struct Entry: Codable, Hashable, Sendable {
        var reservationID: String
        var projectID: String
    }

    static let shared = RemoteReservationLedger(fileURL: AppPaths.applicationSupport.appending(path: fileName))

    private static var fileName: String {
        #if DEBUG
        if FakeDeviceStreaming.active != nil { return FakeDeviceStreaming.ledgerFileName }
        #endif
        return "remote-reservations.json"
    }

    let fileURL: URL
    private let lock = NSLock()
    /// What this run reserved and hasn't released, which outlasts the file being corrupt or unreadable.
    private var held: [Entry] = []

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    var entries: [Entry] {
        lock.withLock { sync() }
    }

    func add(reservationID: String, projectID: String) {
        lock.withLock {
            guard !held.contains(where: { $0.reservationID == reservationID }) else { return }
            held.append(Entry(reservationID: reservationID, projectID: projectID))
            sync()
        }
    }

    func remove(reservationID: String) {
        lock.withLock {
            held.removeAll { $0.reservationID == reservationID }
            sync(removing: reservationID)
        }
    }

    /// Releases every entry. An entry stays when its release fails, so the next launch tries again.
    func sweep(cli: AndroidCLIRunning) async {
        for entry in entries {
            EmulatorLog.info("releasing leftover reservation \(entry.reservationID)")
            await RemoteReservation.release(reservationID: entry.reservationID, projectID: entry.projectID, cli: cli, ledger: self)
        }
    }

    /// Everything in the file and in `held`, saved when the file lacks any of it.
    @discardableResult
    private func sync(removing removedID: String? = nil) -> [Entry] {
        guard let saved = load() else { return held }
        var entries = saved.filter { $0.reservationID != removedID }
        entries += held.filter { mine in !entries.contains { $0.reservationID == mine.reservationID } }
        if entries != saved { write(entries) }
        return entries
    }

    /// Empty when there is no file. Any other failure throws, since saving over the file would
    /// lose track of reservations that still bill.
    private func read() throws -> [Entry] {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        return try JSONDecoder().decode([Entry].self, from: data)
    }

    /// Moves a ledger that doesn't decode aside and starts an empty one. Nil when the file is
    /// still in place and must not be written.
    private func load() -> [Entry]? {
        do {
            return try read()
        } catch let error as DecodingError {
            EmulatorLog.error("the reservation ledger is corrupt: \(error)")
        } catch {
            EmulatorLog.error("couldn't read the reservation ledger: \(error.localizedDescription)")
            return nil
        }
        do {
            let backup = try moveAside()
            EmulatorLog.error("moved the corrupt reservation ledger to \(backup.path); any reservation it lists may still be billed")
            return []
        } catch {
            EmulatorLog.error("couldn't move the corrupt reservation ledger aside: \(error.localizedDescription)")
            return nil
        }
    }

    private func moveAside() throws -> URL {
        let base = "\(fileURL.lastPathComponent).\(Int(Date.now.timeIntervalSince1970))"
        let folder = fileURL.deletingLastPathComponent()
        var backup = folder.appending(path: "\(base).bak")
        var copy = 1
        while FileManager.default.fileExists(atPath: backup.path) {
            copy += 1
            backup = folder.appending(path: "\(base)-\(copy).bak")
        }
        try FileManager.default.moveItem(at: fileURL, to: backup)
        return backup
    }

    private func write(_ entries: [Entry]) {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: fileURL, options: .atomic)
        } catch {
            EmulatorLog.error("couldn't write the reservation ledger: \(error.localizedDescription)")
        }
    }
}

nonisolated extension RemoteReservationLedger {
    /// A quit ends every reservation, so whatever is left at launch was leaked by a crash or a
    /// release that failed. A remote tab never reconnects; it offers Reserve Again.
    static func sweepAtLaunch() {
        let ledger = shared
        Task.detached(priority: .utility) {
            await ledger.sweep(cli: AndroidCLI.shared)
        }
    }
}
