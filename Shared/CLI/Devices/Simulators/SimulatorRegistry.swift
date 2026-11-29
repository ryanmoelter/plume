import Foundation

nonisolated struct SimulatorLease: Codable, Equatable, Sendable {
    var name: String
    var runtime: String
    var form: SimulatorForm?
    var owner: DeviceLeaseOwner
    var worktree: String?
    var branch: String?
    var claimedAt: Date
    var expiresAt: Date
    var installed: DeviceLease.Installed?

    init(
        name: String,
        runtime: String,
        form: SimulatorForm? = nil,
        owner: DeviceLeaseOwner,
        worktree: String? = nil,
        branch: String? = nil,
        claimedAt: Date,
        expiresAt: Date,
        installed: DeviceLease.Installed? = nil
    ) {
        self.name = name
        self.runtime = runtime
        self.form = form
        self.owner = owner
        self.worktree = worktree
        self.branch = branch
        self.claimedAt = claimedAt
        self.expiresAt = expiresAt
        self.installed = installed
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        runtime = try container.decode(String.self, forKey: .runtime)
        // An unknown form from a newer writer reads as unclassified rather than failing the file.
        form = try? container.decodeIfPresent(SimulatorForm.self, forKey: .form)
        owner = try container.decode(DeviceLeaseOwner.self, forKey: .owner)
        worktree = try container.decodeIfPresent(String.self, forKey: .worktree)
        branch = try container.decodeIfPresent(String.self, forKey: .branch)
        claimedAt = try container.decode(Date.self, forKey: .claimedAt)
        expiresAt = try container.decode(Date.self, forKey: .expiresAt)
        installed = try container.decodeIfPresent(DeviceLease.Installed.self, forKey: .installed)
    }
}

/// A boot or shutdown in flight. It keeps a second claimant from booting the same device, and a
/// claimant from leasing one about to shut down.
nonisolated struct PendingSimulator: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable {
        case boot
        case shutdown
    }

    var action: Action
    /// Nil for a shutdown, which nobody owns.
    var owner: DeviceLeaseOwner?
    var startedAt: Date
    var expiresAt: Date
    /// The claiming process, for a boot: two claims under one owner must not take over each
    /// other's boot while both run.
    var pid: Int32? = nil
    /// Names one claim's boot, so it clears only its own entry. The entry itself can't be compared,
    /// because the file keeps dates to the whole second.
    var claimID: UUID? = nil

    func isSameClaim(as other: PendingSimulator) -> Bool { claimID != nil && claimID == other.claimID }
}

/// `simulators.json`, keyed by UDID. Separate from `registry.json` because `DeviceKind` decodes
/// strictly there, so a simulator lease would make the file unreadable to an older `plume`.
nonisolated struct SimulatorRegistry: VersionedDeviceFile {
    static let currentVersion = 1

    var version = currentVersion
    var leases: [String: SimulatorLease] = [:]
    var pending: [String: PendingSimulator] = [:]

    init() {}

    init(leases: [String: SimulatorLease], pending: [String: PendingSimulator] = [:]) {
        self.leases = leases
        self.pending = pending
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? Self.currentVersion
        leases = try container.decodeIfPresent([String: SimulatorLease].self, forKey: .leases) ?? [:]
        pending = try container.decodeIfPresent([String: PendingSimulator].self, forKey: .pending) ?? [:]
    }
}

nonisolated extension DeviceRegistryStore {
    static let simulatorsFileName = "simulators.json"

    var simulatorsFile: String { "\(directory)/\(Self.simulatorsFileName)" }

    func loadSimulators() throws -> SimulatorRegistry { try loadFile(SimulatorRegistry.self, at: simulatorsFile) }
    func saveSimulators(_ registry: SimulatorRegistry) throws { try saveFile(registry, at: simulatorsFile) }
}
