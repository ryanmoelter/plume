import Foundation

/// A kind of device whose boots count against a cap. A struct rather than an enum, so a newer
/// writer's kinds in `booted.json` survive an older reader.
nonisolated struct DeviceBootKind: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    var rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    static let simulator = DeviceBootKind(rawValue: "simulator")

    var description: String { rawValue }
}

/// A booted device, as the budget sees it.
nonisolated struct BootedDevice: Equatable, Sendable {
    var kind: DeviceBootKind
    var id: String
    /// Leased, or with a boot or shutdown in flight.
    var inUse: Bool
    /// Only a device Plume booted is ever shut down by it; one booted by hand may be in use in Xcode.
    var bootedByPlume: Bool
    var idleSince: Date?

    init(kind: DeviceBootKind, id: String, inUse: Bool, bootedByPlume: Bool, idleSince: Date? = nil) {
        self.kind = kind
        self.id = id
        self.inUse = inUse
        self.bootedByPlume = bootedByPlume
        self.idleSince = idleSince
    }

    var isEvictable: Bool { bootedByPlume && !inUse && idleSince != nil }
}

/// How many devices may be booted at once, and which to shut down to make room. Pure policy:
/// callers gather the booted devices and act on the decision.
nonisolated struct BootBudget: Equatable, Sendable {
    struct KindPolicy: Equatable, Sendable {
        var cap: Int?
        /// How long a device Plume booted stays up once idle. Nil never shuts it down for idling.
        var grace: TimeInterval?
    }

    enum Refusal: Equatable, Sendable {
        case kindCap(DeviceBootKind, cap: Int)
        case totalCap(Int)
    }

    enum Decision: Equatable, Sendable {
        case boot
        /// Shut these down first, oldest idle first.
        case evictThenBoot([BootedDevice])
        case refuse(Refusal)
    }

    var policies: [DeviceBootKind: KindPolicy]
    var totalCap: Int?

    init(policies: [DeviceBootKind: KindPolicy], totalCap: Int? = nil) {
        self.policies = policies
        self.totalCap = totalCap
    }

    /// Whether one more `kind` may boot. Every booted device counts, hand-booted ones included,
    /// but only an idle one Plume booted is evicted.
    func admit(_ kind: DeviceBootKind, booted: [BootedDevice]) -> Decision {
        var remaining = booted
        var evicted: [BootedDevice] = []

        func makeRoom(cap: Int, counts: (BootedDevice) -> Bool) -> Bool {
            let excess = remaining.filter(counts).count + 1 - cap
            guard excess > 0 else { return true }
            let candidates = remaining.filter { counts($0) && $0.isEvictable }.sorted(by: Self.oldestIdleFirst)
            guard candidates.count >= excess else { return false }
            let chosen = candidates.prefix(excess)
            let chosenKeys = Set(chosen.map { "\($0.kind.rawValue):\($0.id)" })
            remaining.removeAll { chosenKeys.contains("\($0.kind.rawValue):\($0.id)") }
            evicted += chosen
            return true
        }

        if let cap = policies[kind]?.cap, !makeRoom(cap: cap, counts: { $0.kind == kind }) {
            return .refuse(.kindCap(kind, cap: cap))
        }
        if let totalCap, !makeRoom(cap: totalCap, counts: { _ in true }) {
            return .refuse(.totalCap(totalCap))
        }
        return evicted.isEmpty ? .boot : .evictThenBoot(evicted)
    }

    /// The idle devices Plume booted whose grace has run out, oldest idle first.
    func expired(_ booted: [BootedDevice], now: Date) -> [BootedDevice] {
        booted.filter { device in
            guard device.isEvictable, let grace = policies[device.kind]?.grace, let idleSince = device.idleSince else { return false }
            return now.timeIntervalSince(idleSince) >= grace
        }
        .sorted(by: Self.oldestIdleFirst)
    }

    private static func oldestIdleFirst(_ a: BootedDevice, _ b: BootedDevice) -> Bool {
        let (left, right) = (a.idleSince ?? .distantFuture, b.idleSince ?? .distantFuture)
        return left == right ? a.id < b.id : left < right
    }
}
