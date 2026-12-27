import Foundation

/// `plume devices` for iOS Simulators, named by UDID. Unlike VMs these need no running app: the
/// leases live in `simulators.json` beside the registry.
nonisolated extension Devices {
    enum SimulatorCommand: Equatable {
        case claim(udid: String?, form: SimulatorForm?, runtime: String?, owner: String?, ttl: TimeInterval, json: Bool)
        case release(udid: String, owner: String?, force: Bool)
        case renew(udid: String, owner: String?, ttl: TimeInterval)
        case rotate(udid: String, clockwise: Bool, owner: String?)
        case fold(udid: String, folded: Bool, owner: String?)
        case installed(udid: String, branch: String?)
        case list(json: Bool)
    }

    static let simulatorKind = "simulator"

    /// simctl prints UDIDs in upper case.
    static func normalizedUDID(_ text: String) -> String? {
        UUID(uuidString: text)?.uuidString
    }

    static func runSimulator(
        _ command: SimulatorCommand,
        pool: SimulatorPool,
        environment: [String: String],
        console: any CLIConsole,
        devices: any DeviceEnvironment,
        app: any DeviceAppClient
    ) throws {
        switch command {
        case .claim(let udid, let form, let runtime, let ownerFlag, let ttl, let json):
            let claimant = try claimant(ownerFlag: ownerFlag, environment: environment, devices: devices)
            let claim = try pool.acquire(claimant: claimant, ttl: ttl, udid: udid, filter: SimulatorFilter(form: form, runtime: runtime))
            if case .tab(let tabID, let socket) = claimant.owner {
                if Simulator.isDrivableInTab(runtime: claim.lease.runtime) {
                    showSimulatorTab(udid: claim.udid, name: claim.lease.name, callerTab: tabID, socket: socket, app: app, console: console)
                } else {
                    console.printError("==> no device tab opened: a device tab can't show \(claim.lease.runtime)")
                }
            }
            if json {
                try console.print(jsonLine(SimulatorClaimResult(claim)))
            } else {
                let verb = claim.reused ? "renewed lease on" : "claimed"
                console.printError("==> \(verb) \(claim.udid) (\(claim.lease.name), \(claim.lease.runtime))")
                console.print(claim.udid)
            }
        case .release(let udid, let ownerFlag, let force):
            let owner = try claimant(ownerFlag: ownerFlag, environment: environment, devices: devices).owner
            if let released = try pool.release(udid, owner: owner, force: force) {
                closeClaimedTab(udid: udid, owner: released.owner, app: app)
                console.print("released \(udid)")
            } else {
                console.print("\(udid) was not leased")
            }
        case .renew(let udid, let ownerFlag, let ttl):
            let owner = try claimant(ownerFlag: ownerFlag, environment: environment, devices: devices).owner
            _ = try pool.renew(udid, owner: owner, ttl: ttl)
            console.print("renewed \(udid) for \(Int(ttl))s")
        case .rotate(let udid, let clockwise, let ownerFlag):
            let owner = try claimant(ownerFlag: ownerFlag, environment: environment, devices: devices).owner
            guard let lease = try pool.lease(udid, owner: owner) else { throw CLIFailure(notLeased(udid)) }
            guard lease.form?.rotates == true else {
                throw CLIFailure("\(lease.name) doesn't rotate; only an iPhone or iPad simulator does")
            }
            console.print(try rotate(.init(udid: udid, clockwise: clockwise), environment: environment, app: app))
        case .fold(let udid, let folded, let ownerFlag):
            let owner = try claimant(ownerFlag: ownerFlag, environment: environment, devices: devices).owner
            guard try pool.lease(udid, owner: owner) != nil else { throw CLIFailure(notLeased(udid)) }
            try fold(.init(udid: udid, folded: folded), environment: environment, app: app)
            console.print(folded ? "folded" : "unfolded")
        case .installed(let udid, let branchArgument):
            let info = devices.ownerInfo()
            guard let branch = branchArgument ?? info?.branch else {
                throw CLIFailure("no <branch> given and none detectable from the current repo")
            }
            if try pool.noteInstalled(udid, branch: branch, worktree: info?.worktree) {
                console.print("recorded \(branch) on \(udid)")
            } else {
                console.printError("\(programName): \(udid) has no lease to annotate (claim it first)")
            }
        case .list(let json):
            let listing = try pool.listing()
            if json {
                try console.print(jsonLine(SimulatorListResult(simulators: listing), pretty: true))
            } else {
                let color = console.stdoutIsTerminal && environment["NO_COLOR"] == nil
                for line in simulatorSection(listing, grace: pool.limits.simulatorGrace, now: pool.environment.now(), color: color) {
                    console.print(line)
                }
            }
        }
    }

    /// Best effort: the lease stands whether or not a tab opens.
    /// Best effort: the owning app closes the device tab a claim opened for this simulator, if
    /// the user hasn't changed it.
    static func closeClaimedTab(udid: String, owner: DeviceLeaseOwner, app: any DeviceAppClient) {
        guard case .tab(let tabID, let socket) = owner else { return }
        _ = try? app.send(.closeClaimedDeviceTab(.init(tabID: tabID, kind: .simulator, udid: udid)), to: socket)
    }

    static func showSimulatorTab(udid: String, name: String, callerTab: UUID, socket: String, app: any DeviceAppClient, console: any CLIConsole) {
        let request = CLIRequest.showDevice(.init(tabID: callerTab, kind: .simulator, displayName: name, udid: udid))
        do {
            let response = try app.send(request, to: socket)
            if !response.ok {
                console.printError("\(programName): couldn't open a device tab: \(response.error ?? "Plume refused")")
            }
        } catch {
            console.printError("\(programName): couldn't open a device tab: \(describe(error))")
        }
    }

    static func simulatorSection(_ listing: SimulatorListing, grace: TimeInterval, now: Date, color: Bool) -> [String] {
        ["Simulators: \(listing.booted) booted, cap \(listing.cap)"]
            + listing.simulators.map { SimulatorPool.line($0, grace: grace, now: now, color: color) }
    }

    /// The simulator listing for a plain `list`, or nil without an Xcode to ask.
    static func simulatorListingIfAvailable(_ pool: SimulatorPool) -> SimulatorListing? {
        guard pool.environment.isAvailable() else { return nil }
        return try? pool.listing()
    }

    /// `release --mine`'s simulators. Skipped when nothing is tracked, so an Android-only Mac never
    /// runs simctl.
    static func releaseSimulators(ownedBy owner: DeviceLeaseOwner, pool: SimulatorPool, app: any DeviceAppClient) throws -> [String] {
        guard pool.hasTrackedState() else { return [] }
        let released = try pool.releaseMine(owner: owner)
        for (udid, lease) in released { closeClaimedTab(udid: udid, owner: lease.owner, app: app) }
        return released.map(\.udid)
    }

    static func printCapReached(_ error: BootCapReached, console: any CLIConsole) -> Int32 {
        console.printError("\(programName): \(error.summary), and none Plume booted is idle:")
        for line in error.lines { console.printError(line) }
        console.printError("(wait, release one you own, shut down one booted by hand, or raise the cap in \(error.refusal.setting))")
        return exhaustedExitCode
    }

    static func printSimulatorFailure(_ error: SimulatorPoolError, console: any CLIConsole, now: Date) -> Int32 {
        switch error {
        case .conflict(let udid, let lease):
            console.printError("\(programName): \(udid) is leased by another owner:")
            let expiry = DevicePool.relativeTime(lease.expiresAt.timeIntervalSince(now))
            console.printError("  \(udid)  \(lease.name) (\(lease.runtime))  held by \(SimulatorPool.holder(lease)), expires in \(expiry)")
            console.printError("(release it with 'plume devices release \(udid) --force' if it's abandoned)")
            return conflictExitCode
        case .busy(let udid, let pending):
            switch pending.action {
            case .boot: console.printError("\(programName): \(udid) is booting for another owner, \(pending.owner?.description ?? "unknown")")
            case .shutdown: console.printError("\(programName): \(udid) is shutting down; claim again in a moment")
            }
            return conflictExitCode
        case .exhausted(let lines):
            console.printError("\(programName): no free simulator matches; current leases:")
            for line in lines.isEmpty ? ["  (none)"] : lines { console.printError(line) }
            console.printError("(wait, or 'plume devices release <udid>' one you own)")
            return exhaustedExitCode
        }
    }

    struct SimulatorClaimResult: Encodable {
        var udid: String
        var name: String
        var runtime: String
        var form: SimulatorForm?
        var owner: DeviceLeaseOwner
        var expiresAt: Date
        var reused: Bool

        init(_ claim: SimulatorPool.Claim) {
            udid = claim.udid
            name = claim.lease.name
            runtime = claim.lease.runtime
            form = claim.lease.form
            owner = claim.lease.owner
            expiresAt = claim.lease.expiresAt
            reused = claim.reused
        }
    }

    struct SimulatorListResult: Encodable {
        var simulators: SimulatorListing
    }
}
