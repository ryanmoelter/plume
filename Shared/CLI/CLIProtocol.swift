import Foundation

// Shared/ is compiled into both the app and the `plume` tool, whose default
// actor isolations differ, so every declaration here is explicitly
// nonisolated. `docs/cli.md` is the wire reference.

/// One request line from `plume` to the running app.
nonisolated enum CLIRequest: Equatable, Sendable {
    case ping
    case quota
    case notify(Notify)
    case newTab(NewTab)
    case openMarkdown(OpenMarkdown)
    case openWeb(OpenWeb)
    case newTask(NewTask)
    case openSettings(OpenSettings)
    case showDevice(ShowDevice)
    case closeClaimedDeviceTab(ShowDevice)
    case reserveDevice(ReserveDevice)
    case releaseDevice(ReleaseDevice)
    case extendDevice(ExtendDevice)
    case rotateDevice(RotateDevice)
    case foldDevice(FoldDevice)
    case linkIssue(LinkIssue)
    case unlinkIssue(LinkIssue)
    case claimVM(ClaimVM)
    case vmStatus(VMKey)
    case releaseVM(ReleaseVM)
    case evictIdleVM(VMKey)
    case renewVM(RenewVM)
    case listVMs
    case resetVM(VMKey)
    case vmInstalled(VMInstalled)
    case listAgents(ListAgents)
    case messageAgent(MessageAgent)
    case watchQuota(WatchQuota)
    case unwatchQuota(UnwatchQuota)

    struct Notify: Codable, Equatable, Sendable {
        var tabID: UUID
        var title: String
        var body: String
    }

    /// Names its task outright, or through a tab in it — the calling tab,
    /// whose task can change when the tab is moved. `taskID` wins.
    struct NewTab: Codable, Equatable, Sendable {
        var taskID: UUID?
        var tabID: UUID?
        var directory: String?
        var select: Bool
        /// As on `NewTask`: what `wt` created at `directory`.
        var createdWorktree: Bool? = nil
        var createdBranch: Bool? = nil
    }

    /// Opens the markdown, image or video file at `path`, an absolute path,
    /// in a tab of the task `taskID` names, or the task holding `tabID`, or selects the tab
    /// already open on it. `select` also selects the tab and shows its task.
    struct OpenMarkdown: Codable, Equatable, Sendable {
        var path: String
        var taskID: UUID?
        var tabID: UUID?
        var select: Bool
    }

    /// Opens `url`, an http(s) URL, in a web tab of the task `taskID` names,
    /// or of the task holding `tabID`, beside that tab, or selects the tab
    /// already showing it. `select` also selects the tab and shows its task.
    struct OpenWeb: Codable, Equatable, Sendable {
        var url: String
        var taskID: UUID?
        var tabID: UUID?
        var select: Bool
    }

    /// A task for the worktree at `worktreePath`, beside the caller's task
    /// (`taskID`, else the task holding `tabID`). The app reads the
    /// repository and branch from the worktree itself.
    struct NewTask: Codable, Equatable, Sendable {
        var worktreePath: String
        var taskID: UUID?
        var tabID: UUID?
        var select: Bool
        /// Whether `wt` created the worktree, and its branch. The task owns
        /// only what was created; an older client sends neither, so it owns
        /// nothing.
        var createdWorktree: Bool? = nil
        var createdBranch: Bool? = nil
    }

    /// Shows the Settings window, on `section` when given (`projects`, say).
    struct OpenSettings: Codable, Equatable, Sendable {
        var section: String?
    }

    /// Shows a leased device in a device tab of the task holding `tabID`, the
    /// lease's owner. An emulator is named by `avdID`, a physical device by
    /// `serial`, a remote one by `reservationID` and a simulator by `udid`.
    struct ShowDevice: Codable, Equatable, Sendable {
        var tabID: UUID
        var kind: ShownDeviceKind
        var serial: String?
        var avdID: String?
        var reservationID: String?
        var displayName: String?
        var udid: String?
    }

    /// `DeviceKind` plus simulators, which `registry.json` never holds.
    enum ShownDeviceKind: String, Codable, Sendable {
        case emulator
        case physical
        case remote
        case simulator

        init(_ kind: DeviceKind) {
            switch kind {
            case .emulator: self = .emulator
            case .physical: self = .physical
            case .remote: self = .remote
            }
        }
    }

    /// Reserves a remote device for `tabID` in a device tab of its task. The app answers once the
    /// claim is recorded, not once the device connects; the claimant then waits on the registry.
    /// `model` and `projectID` default to what the device picker last used. With no `model`,
    /// `form` picks one of that form from the catalog.
    struct ReserveDevice: Codable, Equatable, Sendable {
        var tabID: UUID
        var model: String?
        var form: DeviceForm?
        var projectID: String?
        var ttl: TimeInterval?
        var worktree: String?
        var branch: String?
    }

    /// Drops the lease keyed `key`, which this app must own, and ends its reservation.
    struct ReleaseDevice: Codable, Equatable, Sendable {
        var key: String
    }

    /// Extends the reservation behind the remote lease keyed `key`, which this app must own, so it
    /// lasts at least `ttl` seconds from now. The app answers once Device Streaming has.
    struct ExtendDevice: Codable, Equatable, Sendable {
        var key: String
        var ttl: TimeInterval
    }

    /// Turns a booted simulator, named by `udid`, or a running emulator, named by `serial`, a
    /// quarter turn. The claimant has checked the lease. No tab need show the device.
    struct RotateDevice: Codable, Equatable, Sendable {
        var udid: String?
        var serial: String?
        var clockwise: Bool
    }

    /// Folds or unfolds a booted simulator. The claimant has checked the lease. No tab need show it.
    struct FoldDevice: Codable, Equatable, Sendable {
        var udid: String
        var folded: Bool
    }

    /// Links `issue`, an identifier or issue URL, to a task named as `NewTab` names one, or
    /// unlinks it. The app validates `issue`.
    struct LinkIssue: Codable, Equatable, Sendable {
        var issue: String
        var taskID: UUID?
        var tabID: UUID?
    }

    /// Leases a VM slot for `owner`, booting it in the background. The app answers with the slot at
    /// once; the claimant polls `vms.status` until it is ready. `worktree` is shared read-only into
    /// the guest, and is fixed for as long as the VM runs.
    struct ClaimVM: Codable, Equatable, Sendable {
        var owner: DeviceLeaseOwner
        var worktree: String?
        var branch: String?
        var ttl: TimeInterval?
        /// A `vm:<n>` key to claim that slot and no other.
        var slot: String? = nil
    }

    struct VMKey: Codable, Equatable, Sendable {
        var key: String
    }

    /// Another owner's lease needs `force`.
    struct ReleaseVM: Codable, Equatable, Sendable {
        var key: String
        var owner: DeviceLeaseOwner
        var force: Bool = false
    }

    struct RenewVM: Codable, Equatable, Sendable {
        var key: String
        var owner: DeviceLeaseOwner
        var ttl: TimeInterval
    }

    struct VMInstalled: Codable, Equatable, Sendable {
        var key: String
        var branch: String
        var worktree: String?
    }
}

nonisolated extension CLIRequest: Codable {
    private enum CodingKeys: String, CodingKey {
        case command, params
    }

    private enum Command: String, Codable {
        case ping, notify, quota
        case newTab = "tab.new"
        case openMarkdown = "markdown.open"
        case openWeb = "web.open"
        case newTask = "task.new"
        case openSettings = "settings.open"
        case showDevice = "devices.show"
        case closeClaimedDeviceTab = "devices.closeClaimedTab"
        case reserveDevice = "devices.reserve"
        case releaseDevice = "devices.release"
        case extendDevice = "devices.extend"
        case rotateDevice = "devices.rotate"
        case foldDevice = "devices.fold"
        case linkIssue = "issue.link"
        case unlinkIssue = "issue.unlink"
        case claimVM = "vms.claim"
        case vmStatus = "vms.status"
        case releaseVM = "vms.release"
        case evictIdleVM = "vms.evictIdle"
        case renewVM = "vms.renew"
        case listVMs = "vms.list"
        case resetVM = "vms.reset"
        case vmInstalled = "vms.installed"
        case listAgents = "agent.list"
        case messageAgent = "agent.message"
        case watchQuota = "quota.watch"
        case unwatchQuota = "quota.unwatch"
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decode(String.self, forKey: .command)
        guard let command = Command(rawValue: name) else {
            throw DecodingError.dataCorruptedError(
                forKey: .command, in: container, debugDescription: "unknown command \(name)"
            )
        }
        switch command {
        case .ping: self = .ping
        case .quota: self = .quota
        case .notify: self = .notify(try container.decode(Notify.self, forKey: .params))
        case .newTab: self = .newTab(try container.decode(NewTab.self, forKey: .params))
        case .openMarkdown: self = .openMarkdown(try container.decode(OpenMarkdown.self, forKey: .params))
        case .openWeb: self = .openWeb(try container.decode(OpenWeb.self, forKey: .params))
        case .newTask: self = .newTask(try container.decode(NewTask.self, forKey: .params))
        case .openSettings: self = .openSettings(try container.decode(OpenSettings.self, forKey: .params))
        case .showDevice: self = .showDevice(try container.decode(ShowDevice.self, forKey: .params))
        case .closeClaimedDeviceTab: self = .closeClaimedDeviceTab(try container.decode(ShowDevice.self, forKey: .params))
        case .reserveDevice: self = .reserveDevice(try container.decode(ReserveDevice.self, forKey: .params))
        case .releaseDevice: self = .releaseDevice(try container.decode(ReleaseDevice.self, forKey: .params))
        case .extendDevice: self = .extendDevice(try container.decode(ExtendDevice.self, forKey: .params))
        case .rotateDevice: self = .rotateDevice(try container.decode(RotateDevice.self, forKey: .params))
        case .foldDevice: self = .foldDevice(try container.decode(FoldDevice.self, forKey: .params))
        case .linkIssue: self = .linkIssue(try container.decode(LinkIssue.self, forKey: .params))
        case .unlinkIssue: self = .unlinkIssue(try container.decode(LinkIssue.self, forKey: .params))
        case .claimVM: self = .claimVM(try container.decode(ClaimVM.self, forKey: .params))
        case .vmStatus: self = .vmStatus(try container.decode(VMKey.self, forKey: .params))
        case .releaseVM: self = .releaseVM(try container.decode(ReleaseVM.self, forKey: .params))
        case .evictIdleVM: self = .evictIdleVM(try container.decode(VMKey.self, forKey: .params))
        case .renewVM: self = .renewVM(try container.decode(RenewVM.self, forKey: .params))
        case .listVMs: self = .listVMs
        case .resetVM: self = .resetVM(try container.decode(VMKey.self, forKey: .params))
        case .vmInstalled: self = .vmInstalled(try container.decode(VMInstalled.self, forKey: .params))
        case .listAgents: self = .listAgents(try container.decode(ListAgents.self, forKey: .params))
        case .messageAgent: self = .messageAgent(try container.decode(MessageAgent.self, forKey: .params))
        case .watchQuota: self = .watchQuota(try container.decode(WatchQuota.self, forKey: .params))
        case .unwatchQuota: self = .unwatchQuota(try container.decode(UnwatchQuota.self, forKey: .params))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ping:
            try container.encode(Command.ping, forKey: .command)
        case .quota:
            try container.encode(Command.quota, forKey: .command)
        case .notify(let params):
            try container.encode(Command.notify, forKey: .command)
            try container.encode(params, forKey: .params)
        case .newTab(let params):
            try container.encode(Command.newTab, forKey: .command)
            try container.encode(params, forKey: .params)
        case .openMarkdown(let params):
            try container.encode(Command.openMarkdown, forKey: .command)
            try container.encode(params, forKey: .params)
        case .openWeb(let params):
            try container.encode(Command.openWeb, forKey: .command)
            try container.encode(params, forKey: .params)
        case .newTask(let params):
            try container.encode(Command.newTask, forKey: .command)
            try container.encode(params, forKey: .params)
        case .openSettings(let params):
            try container.encode(Command.openSettings, forKey: .command)
            try container.encode(params, forKey: .params)
        case .showDevice(let params):
            try container.encode(Command.showDevice, forKey: .command)
            try container.encode(params, forKey: .params)
        case .closeClaimedDeviceTab(let params):
            try container.encode(Command.closeClaimedDeviceTab, forKey: .command)
            try container.encode(params, forKey: .params)
        case .reserveDevice(let params):
            try container.encode(Command.reserveDevice, forKey: .command)
            try container.encode(params, forKey: .params)
        case .releaseDevice(let params):
            try container.encode(Command.releaseDevice, forKey: .command)
            try container.encode(params, forKey: .params)
        case .extendDevice(let params):
            try container.encode(Command.extendDevice, forKey: .command)
            try container.encode(params, forKey: .params)
        case .rotateDevice(let params):
            try container.encode(Command.rotateDevice, forKey: .command)
            try container.encode(params, forKey: .params)
        case .foldDevice(let params):
            try container.encode(Command.foldDevice, forKey: .command)
            try container.encode(params, forKey: .params)
        case .linkIssue(let params):
            try container.encode(Command.linkIssue, forKey: .command)
            try container.encode(params, forKey: .params)
        case .unlinkIssue(let params):
            try container.encode(Command.unlinkIssue, forKey: .command)
            try container.encode(params, forKey: .params)
        case .claimVM(let params):
            try container.encode(Command.claimVM, forKey: .command)
            try container.encode(params, forKey: .params)
        case .vmStatus(let params):
            try container.encode(Command.vmStatus, forKey: .command)
            try container.encode(params, forKey: .params)
        case .releaseVM(let params):
            try container.encode(Command.releaseVM, forKey: .command)
            try container.encode(params, forKey: .params)
        case .evictIdleVM(let params):
            try container.encode(Command.evictIdleVM, forKey: .command)
            try container.encode(params, forKey: .params)
        case .renewVM(let params):
            try container.encode(Command.renewVM, forKey: .command)
            try container.encode(params, forKey: .params)
        case .listVMs:
            try container.encode(Command.listVMs, forKey: .command)
        case .resetVM(let params):
            try container.encode(Command.resetVM, forKey: .command)
            try container.encode(params, forKey: .params)
        case .vmInstalled(let params):
            try container.encode(Command.vmInstalled, forKey: .command)
            try container.encode(params, forKey: .params)
        case .listAgents(let params):
            try container.encode(Command.listAgents, forKey: .command)
            try container.encode(params, forKey: .params)
        case .messageAgent(let params):
            try container.encode(Command.messageAgent, forKey: .command)
            try container.encode(params, forKey: .params)
        case .watchQuota(let params):
            try container.encode(Command.watchQuota, forKey: .command)
            try container.encode(params, forKey: .params)
        case .unwatchQuota(let params):
            try container.encode(Command.unwatchQuota, forKey: .command)
            try container.encode(params, forKey: .params)
        }
    }
}

/// The app's one-line answer. Fields a command has no use for stay nil and
/// are left out of the JSON.
nonisolated struct CLIResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var error: String?
    var tabID: UUID?
    var taskID: UUID?
    var version: String?
    /// Cached provider readings, with Claude at the top level for older tools.
    var quota: QuotaReport?
    /// Whether the request made the tab it names, as `devices.show` reports.
    var created: Bool?
    /// The pending claim `devices.reserve` recorded, which names the lease once it connects.
    var claimID: UUID?
    /// The Linear identifier `issue.link` or `issue.unlink` acted on, uppercased.
    var issue: String?
    /// The slot a `vms.*` command acted on.
    var vm: VMLeaseInfo?
    /// Every slot, from `vms.list`, and with a pool-full refusal.
    var vms: [VMLeaseInfo]?
    /// A `vms.claim` refused because every slot is in use.
    var poolFull: Bool?
    /// A `vms.*` command refused because another owner holds the lease.
    var conflict: Bool?
    /// Every open agent tab, from `agent.list`.
    var agents: [AgentListing]?
    /// Whom `agent.message` reached, and how.
    var agentReceipt: AgentMessageReceipt?
    /// The calling tab's watch, from `quota.watch`.
    var quotaWatch: QuotaWatchReport?
    /// Whether `quota.unwatch` had a watch to end.
    var endedQuotaWatch: Bool?

    /// The way `devices.rotate` left the device held, such as `landscape`.
    var orientation: String?

    static let success = CLIResponse(ok: true)

    static func failure(_ message: String) -> CLIResponse {
        CLIResponse(ok: false, error: message)
    }
}

/// Newline-delimited JSON: one compact object per line.
nonisolated enum CLILineCodec {
    static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    static func decode<T: Decodable>(_ type: T.Type, from line: Data) throws -> T {
        try JSONDecoder().decode(type, from: line)
    }

    /// Accumulates reads and hands back each complete line, without its
    /// terminator.
    struct Buffer {
        private var pending = Data()

        /// Bytes held that aren't yet part of a complete line handed back.
        var count: Int { pending.count }

        mutating func append(_ data: Data) {
            pending.append(data)
        }

        mutating func nextLine() -> Data? {
            guard let newline = pending.firstIndex(of: 0x0A) else { return nil }
            let line = Data(pending[pending.startIndex..<newline])
            pending.removeSubrange(pending.startIndex...newline)
            return line
        }

        /// What's left once the peer has finished: a final line it sent
        /// without a trailing newline.
        mutating func takeRemainder() -> Data? {
            guard !pending.isEmpty else { return nil }
            defer { pending.removeAll() }
            return pending
        }
    }
}
