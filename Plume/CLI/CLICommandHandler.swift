import AppKit
import Foundation
import GhosttyTerminal
import SwiftData

/// Answers the requests `CLIServer` receives.
@MainActor
final class CLICommandHandler {
    static let shared = CLICommandHandler()
    static let webTabsOffMessage = "web tabs are a Labs feature; turn them on in Settings ▸ Labs"

    /// What an open main window offers a request. `MainWindow` registers one
    /// per window, keeping SwiftData queries out of here.
    struct WindowRegistration {
        /// Nil until the view finds its window.
        var window: () -> NSWindow?
        var task: (UUID) -> WorkTask?
        var taskIDForTab: (UUID) -> UUID?
        var context: ModelContext
        /// Shows the task in this window, for `tab new --select`.
        var reveal: (UUID) -> Void
        var selectedTaskID: () -> UUID? = { nil }
        var openSettings: () -> Void = {}
    }

    /// A checkout `task.new` opens: which project it belongs to, and its
    /// branch, nil when detached.
    nonisolated struct Checkout: Sendable {
        var facts: CheckoutFacts
        var branch: String?
        /// Nil unless `wt` created it.
        var origin: WorktreeOrigin?
    }

    /// Most recently registered last.
    private var registrations: [(id: UUID, registration: WindowRegistration)] = []

    var orderedWindows: () -> [NSWindow] = { NSApp.orderedWindows }
    var modelContext: ModelContext?
    var directories: TabDirectoryStore = .shared
    var deviceSessions: DeviceSessionManager = .shared
    var deviceLeases: DeviceLeaseCoordinator = .shared
    var vms: VMManager = .shared
    var physicalDiscovery: PhysicalDeviceDiscovery = .shared
    var remoteDevices = RemoteDeviceDefaults()
    var agentCoordinator: ChildSessionCoordinator = .shared
    var quotaWatches: QuotaWatchCoordinator = .shared
    var webTabsEnabled: () -> Bool = { AppSettings.shared.labsWebTabsEnabled }
    var clock: () -> Date = Date.init
    /// Device tabs a claim opened and the user hasn't changed, with the device each opened on.
    private var claimOpenedDeviceTabs: [UUID: DeviceTarget] = [:]
    var simulatorCatalog: () async -> SimulatorCatalog.Listing = { await SimulatorCatalog.list() }

    var rotateSimulator: (_ udid: String, _ clockwise: Bool) async throws -> DeviceRotation = SimulatorCatalog.rotate
    var foldSimulator: (_ udid: String, _ folded: Bool) async throws -> Void = SimulatorCatalog.setFolded
    var rotateEmulator: (_ serial: String, _ clockwise: Bool) async throws -> String = { serial, clockwise in
        let running = await Task.detached { EmulatorScanner.scanAll(directories: EmulatorScanner.runningDirectories()) }.value
        guard let emulator = running.first(where: { $0.adbSerial == serial }) else {
            throw DeviceConnectionError(message: "no running emulator is \(serial)")
        }
        return try await EmulatorDeviceConnection.rotate(emulator, clockwise: clockwise)
    }

    /// What `devices.reserve` falls back on, and how it starts a reservation, so tests reserve
    /// nothing.
    struct RemoteDeviceDefaults {
        var project: @MainActor () async -> String? = {
            await RemoteDeviceCatalog.shared.loadIfNeeded()
            return RemoteDeviceCatalog.shared.selectedProject
        }
        var recentModel: @MainActor () -> String? = { AppSettings.shared.recentRemoteDeviceModels.first }
        var models: @MainActor () async -> [RemoteDeviceModel] = {
            await RemoteDeviceCatalog.shared.loadModels()
            return RemoteDeviceCatalog.shared.models
        }
        var reserve: @MainActor (_ tab: TaskTab, _ modelID: String, _ displayName: String, _ projectID: String) -> Void = {
            DeviceSessionManager.shared.prepareSession(for: $0).reserve(modelID: $1, displayName: $2, projectID: $3)
        }
    }

    func registerWindow(_ id: UUID, _ registration: WindowRegistration) {
        unregisterWindow(id)
        registrations.append((id, registration))
    }

    func unregisterWindow(_ id: UUID) {
        registrations.removeAll { $0.id == id }
    }

    /// By screen order, then by most recent registration for a window not on
    /// screen yet.
    private var frontmostFirst: [WindowRegistration] {
        let screenOrder = orderedWindows()
        let byRecency = registrations.reversed().map(\.registration)
        return byRecency.enumerated().sorted { lhs, rhs in
            let left = lhs.element.window().flatMap { window in screenOrder.firstIndex { $0 === window } } ?? .max
            let right = rhs.element.window().flatMap { window in screenOrder.firstIndex { $0 === window } } ?? .max
            return (left, lhs.offset) < (right, rhs.offset)
        }.map(\.element)
    }

    var frontmostWindow: WindowRegistration? { frontmostFirst.first }

    /// The frontmost window showing `taskID`, else the frontmost window.
    func window(showing taskID: UUID?) -> NSWindow? {
        let windows = frontmostFirst
        let showing = windows.first { taskID != nil && $0.selectedTaskID() == taskID }?.window()
        return showing ?? windows.lazy.compactMap { $0.window() }.first
    }

    var quotaSnapshot: @MainActor () -> QuotaReport = {
        QuotaReport(
            sources: QuotaWatchSources(), installed: AgentCLIAvailability.shared.providers,
            readsClaudeUsage: AppSettings.shared.readsClaudeUsage, now: .now
        )
    }

    var notify: (_ tabID: UUID, _ title: String, _ body: String) -> Bool = { tabID, title, body in
        TerminalAlerts.shared.notify(tabID: tabID, title: title, body: body)
    }

    var inspectCheckout: @Sendable (String) async -> Checkout? = { path in
        guard let facts = await GitService.shared.checkoutFacts(containing: path) else { return nil }
        let branch = await GitService.shared.currentBranch(in: path)
        let origin = await Task.detached { WorktreeOrigin.read(at: facts.checkoutRoot) }.value
        return Checkout(facts: facts, branch: branch == "HEAD" ? nil : branch, origin: origin)
    }

    /// Lets an issue on a team the catalog hasn't seen resolve, as linking from the info pane does.
    var refreshLinearTeam: (_ teamKey: String) -> Void = { LinearStore.shared.refreshCatalogIfUnknown(teamKey: $0) }

    /// Where `SettingsView` keeps its selected pane.
    var settingsDefaults: UserDefaults = .standard
    var activateApp: () -> Void = { NSApp.activate() }

    func handle(_ request: CLIRequest) async -> CLIResponse {
        switch request {
        case .ping:
            var response = CLIResponse.success
            response.version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
            return response
        case .quota:
            var response = CLIResponse.success
            response.quota = quotaSnapshot()
            return response
        case .notify(let params):
            guard notify(params.tabID, params.title, params.body) else {
                return .failure("no Plume tab \(params.tabID.uuidString)")
            }
            return .success
        case .newTab(let params):
            return await newTab(params)
        case .openMarkdown(let params):
            return openMarkdown(params)
        case .openWeb(let params):
            return openWeb(params)
        case .newTask(let params):
            return await newTask(params)
        case .openSettings(let params):
            return openSettings(params)
        case .showDevice(let params):
            return await showDevice(params)
        case .closeClaimedDeviceTab(let params):
            return await closeClaimedDeviceTab(params)
        case .reserveDevice(let params):
            return await reserveDevice(params)
        case .releaseDevice(let params):
            return await releaseDevice(params)
        case .extendDevice(let params):
            return await extendDevice(params)
        case .rotateDevice(let params):
            return await rotateDevice(params)
        case .foldDevice(let params):
            return await foldDevice(params)
        case .linkIssue(let params):
            return linkIssue(params, action: .link)
        case .unlinkIssue(let params):
            return linkIssue(params, action: .unlink)
        case .listAgents(let params):
            return listAgents(params)
        case .watchQuota(let params):
            return watchQuota(params)
        case .unwatchQuota(let params):
            return unwatchQuota(params)
        case .messageAgent(let params):
            return messageAgent(params)
        case .claimVM, .vmStatus, .releaseVM, .evictIdleVM, .renewVM, .listVMs, .resetVM, .vmInstalled:
            return await handleVM(request)
        }
    }

    /// The `vms.*` commands. A refusal names its reason; a full pool also lists every slot.
    private func handleVM(_ request: CLIRequest) async -> CLIResponse {
        if vms.refusesCommands { return .failure(VMManager.labsDisabledMessage) }
        do {
            var response = CLIResponse.success
            switch request {
            case .claimVM(let params):
                let preferred = try params.slot.map { key in
                    guard let number = VMPaths.slot(fromKey: key) else { throw VMManager.Failure.unknownKey(key) }
                    return number
                }
                let claimed = try await vms.claim(
                    owner: params.owner, worktree: params.worktree, branch: params.branch, ttl: params.ttl, preferred: preferred
                )
                if !claimed.reused, let callerTabID = params.owner.tabID { showVMTab(slot: claimed.slot, besideTab: callerTabID) }
                response.vm = vms.info(claimed.slot)
                response.created = !claimed.reused
            case .vmStatus(let params):
                await vms.refreshHeldElsewhere()
                response.vm = try vms.info(forKey: params.key)
            case .releaseVM(let params):
                try vms.release(params.key, owner: params.owner, force: params.force)
                response.vm = try vms.info(forKey: params.key)
            case .evictIdleVM(let params):
                try await vms.evictIdle(params.key)
                response.vm = try vms.info(forKey: params.key)
            case .renewVM(let params):
                _ = try vms.renew(params.key, owner: params.owner, ttl: params.ttl)
                response.vm = try vms.info(forKey: params.key)
            case .listVMs:
                await vms.refreshHeldElsewhere()
                response.vms = vms.allInfo
            case .resetVM(let params):
                try await vms.reset(params.key)
                response.vm = try vms.info(forKey: params.key)
            case .vmInstalled(let params):
                try vms.noteInstalled(params.key, branch: params.branch, worktree: params.worktree)
                response.vm = try vms.info(forKey: params.key)
            default:
                return .failure("not a vms command")
            }
            return response
        } catch VMManager.Failure.poolFull {
            var response = CLIResponse.failure(VMManager.Failure.poolFull.localizedDescription)
            response.poolFull = true
            response.vms = vms.allInfo
            return response
        } catch let failure as VMManager.Failure {
            var response = CLIResponse.failure(failure.localizedDescription)
            if case .notOwner = failure { response.conflict = true }
            if case .capReached = failure {
                response.poolFull = true
                response.vms = vms.allInfo
            }
            return response
        } catch {
            return .failure(error.localizedDescription)
        }
    }

    /// Best effort: a claim from a tab Plume doesn't show opens nothing. A VM tab that claimed
    /// shows the slot itself; any other caller gets a VM tab opposite its pane, behind the
    /// selection. Only a new lease opens one, so a tab the user closed stays closed while the
    /// lease is renewed.
    private func showVMTab(slot: Int, besideTab callerTabID: UUID) {
        guard let (task, context) = currentTask(ofTab: callerTabID) else { return }
        if let caller = task.tabs.first(where: { $0.id == callerTabID }), caller.kind == .vm {
            caller.vmSlot = slot
            return
        }
        let candidates = task.orderedTabs.filter { $0.kind == .vm }.map { tab in
            let shown = tab.vmSlot == 0 ? nil : vms.slot(tab.vmSlot)
            return VMTabChoice.Candidate(
                id: tab.id,
                vmSlot: tab.vmSlot,
                showsLiveSlot: shown.map { $0.lease != nil || $0.state != .idle } ?? false
            )
        }
        let tab = VMTabChoice.tab(for: slot, among: candidates).flatMap { id in task.tabs.first { $0.id == id } }
            ?? TaskStore.addDeviceTab(to: task, kind: .vm, besideTab: callerTabID, in: context)
        tab.vmSlot = slot
    }

    /// The task the tab is in now, which a moved tab changes.
    func currentTask(ofTab tabID: UUID) -> (task: WorkTask, context: ModelContext)? {
        let windows = frontmostFirst
        guard let taskID = windows.lazy.compactMap({ $0.taskIDForTab(tabID) }).first else { return nil }
        return windows.lazy.compactMap { window in window.task(taskID).map { (task: $0, context: window.context) } }.first
    }

    /// Prefers a device tab already on the device, then one with no device, then a new tab
    /// opposite the caller's pane, behind the selection. A tab on another device is never repointed.
    private func showDevice(_ params: CLIRequest.ShowDevice) async -> CLIResponse {
        guard let target = await deviceTarget(params) else {
            return .failure("devices.show needs an avdID for an emulator, a serial for a physical device, a reservationID for a remote one, or a udid for a simulator")
        }
        guard let (task, context) = currentTask(ofTab: params.tabID) else {
            return .failure("no Plume tab \(params.tabID.uuidString)")
        }
        // A simulator simctl can't list is left to the tab, which reports why.
        if case .simulator(let udid) = target, case .listed(_, let simulators) = await simulatorCatalog(),
           let simulator = simulators.first(where: { $0.udid == udid }), !simulator.isDrivableInTab {
            return .failure("a device tab can't show \(simulator.name) (\(simulator.runtime)), so none was opened")
        }
        let deviceTabs = task.orderedTabs.filter { $0.kind == .device }
        let tab: TaskTab
        var created = false
        if let showing = deviceTabs.first(where: { $0.deviceTarget.map { physicalDiscovery.namesSameDevice($0, target) } ?? false }) {
            tab = showing
        } else if case .remote(let reservationID) = target {
            return .failure("no device tab holds reservation \(reservationID)")
        } else {
            let empty = emptyDeviceTab(in: task, besideTab: params.tabID, context: context)
            tab = empty.tab
            created = empty.created
        }
        let displayName = params.displayName ?? target.fallbackName
        if tab.deviceTarget == nil { tab.setDevice(target, displayName: displayName) }
        deviceSessions.existingSession(for: tab.id)?.point(at: tab.deviceTarget ?? target, displayName: displayName)
        if created, let opened = tab.deviceTarget { claimOpenedDeviceTabs[tab.id] = opened }
        var response = CLIResponse.success
        response.tabID = tab.id
        response.created = created
        return response
    }

    /// Closes the tab a claim opened for this device, as its close button would, once its lease is
    /// released. A tab the user opened or has pointed at another device since stays. Closing a tab
    /// never stops the device.
    func closeClaimedDeviceTab(_ params: CLIRequest.ShowDevice) async -> CLIResponse {
        guard let target = await deviceTarget(params) else { return .success }
        for (tabID, opened) in claimOpenedDeviceTabs where physicalDiscovery.namesSameDevice(opened, target) {
            guard let (task, _) = currentTask(ofTab: tabID) else {
                claimOpenedDeviceTabs[tabID] = nil
                continue
            }
            claimOpenedDeviceTabs[tabID] = nil
            guard let tab = task.orderedTabs.first(where: { $0.id == tabID }),
                  let current = tab.deviceTarget, physicalDiscovery.namesSameDevice(current, opened)
            else { continue }
            closeTab(tabID)
        }
        return .success
    }

    /// A device tab with no device and no reservation starting or ending, else a new one in the pane
    /// opposite the caller, behind the selection.
    private func emptyDeviceTab(in task: WorkTask, besideTab callerTabID: UUID, context: ModelContext) -> (tab: TaskTab, created: Bool) {
        let empty = task.orderedTabs.first { tab in
            tab.kind == .device && tab.deviceTarget == nil && !deviceSessions.canEndReservation(for: tab.id)
                && !deviceSessions.isEndingReservation(for: tab.id)
                && !deviceLeases.isClaiming(deviceTab: tab.id)
        }
        if let empty { return (empty, false) }
        return (TaskStore.addDeviceTab(to: task, besideTab: callerTabID, in: context), true)
    }

    /// How long `reserveDevice` may take before it gives up rather than reserve: past
    /// `SocketDeviceAppClient.replyTimeout`, the claimant has stopped waiting for the answer.
    static let reserveDeadline: TimeInterval = 25

    /// Answers once the claim is recorded; `plume devices` waits on the registry for the device.
    private func reserveDevice(_ params: CLIRequest.ReserveDevice) async -> CLIResponse {
        let started = clock()
        guard currentTask(ofTab: params.tabID) != nil else {
            return .failure("no Plume tab \(params.tabID.uuidString)")
        }
        guard let socket = deviceLeases.appSocket else {
            return .failure("this Plume isn't tracking device leases")
        }
        let projectID: String
        if let given = params.projectID {
            projectID = given
        } else if let remembered = await remoteDevices.project() {
            projectID = remembered
        } else {
            return .failure("no Device Streaming project: sign in and pick one in a device tab's Remote section")
        }
        let modelID: String
        var catalog = RemoteDeviceCatalog.shared.models
        if let given = params.model {
            modelID = given
        } else if let form = params.form {
            catalog = await remoteDevices.models()
            guard let chosen = RemoteDeviceModel.choose(form: form, from: catalog, recent: remoteDevices.recentModel()) else {
                let options = catalog.isEmpty ? "" : ", one of: " + catalog.map(\.id).joined(separator: ", ")
                return .failure("Device Streaming offers no \(form.rawValue); pass --model=<codename/api>\(options)")
            }
            modelID = chosen.id
        } else if let recent = remoteDevices.recentModel() {
            modelID = recent
        } else {
            let offered = await remoteDevices.models().map(\.id)
            let options = offered.isEmpty ? "" : ", one of: " + offered.joined(separator: ", ")
            return .failure("no device model given and none reserved before; pass --model=<codename/api> or --form\(options)")
        }
        let model = catalog.first { $0.id == modelID }
        let form = params.form ?? model?.formFactor.deviceForm
        // The awaits above can outlast the caller or move it to another task.
        guard clock().timeIntervalSince(started) < Self.reserveDeadline else {
            return .failure("loading the Device Streaming catalog took too long; try again")
        }
        guard let (task, context) = currentTask(ofTab: params.tabID) else {
            return .failure("no Plume tab \(params.tabID.uuidString)")
        }
        let owner = DeviceLeaseOwner.tab(id: params.tabID, app: socket)
        // A second `plume devices claim` from the same tab, racing the first, waits on its claim.
        if let existing = deviceLeases.claim(ownedBy: owner) {
            if let model = params.model, model != existing.model {
                return .failure("this tab is already reserving \(existing.model); release it before reserving \(model)")
            }
            if let wanted = params.form, let reserving = existing.form, wanted != reserving {
                return .failure(
                    "this tab is already reserving \(existing.model), a \(reserving.rawValue); release it before reserving a \(wanted.rawValue)"
                )
            }
            do {
                try await deviceLeases.rejoin(existing)
            } catch {
                return .failure("couldn't record the claim: \(Devices.describe(error))")
            }
            var response = CLIResponse.success
            response.tabID = existing.deviceTabID
            response.created = false
            response.claimID = existing.id
            return response
        }
        // From here to `beginClaim` holding the claim there is no suspension, so a concurrent
        // request can't pick the same tab.
        let (tab, created) = emptyDeviceTab(in: task, besideTab: params.tabID, context: context)
        let claim = RemoteClaim(
            owner: owner,
            deviceTabID: tab.id,
            deviceTabCreated: created,
            model: modelID,
            form: form,
            projectID: projectID,
            ttl: params.ttl ?? DevicePool.defaultTTL,
            worktree: params.worktree,
            branch: params.branch
        )
        do {
            try await deviceLeases.beginClaim(claim)
        } catch {
            if created { closeTab(tab.id) }
            return .failure("couldn't record the claim: \(Devices.describe(error))")
        }
        let displayName = model?.name ?? modelID
        remoteDevices.reserve(tab, modelID, displayName, projectID)
        var response = CLIResponse.success
        response.tabID = tab.id
        response.created = created
        response.claimID = claim.id
        return response
    }

    private func releaseDevice(_ params: CLIRequest.ReleaseDevice) async -> CLIResponse {
        do {
            guard try await deviceLeases.releaseLease(params.key) != nil else {
                return .failure("this Plume holds no lease on \(params.key)")
            }
            return .success
        } catch {
            return .failure(Devices.describe(error))
        }
    }

    private func extendDevice(_ params: CLIRequest.ExtendDevice) async -> CLIResponse {
        do {
            try await deviceLeases.extendLease(params.key, ttl: params.ttl)
            return .success
        } catch {
            return .failure(Devices.describe(error))
        }
    }

    private func rotateDevice(_ params: CLIRequest.RotateDevice) async -> CLIResponse {
        do {
            let orientation: String
            switch (params.udid, params.serial) {
            case (let udid?, nil): orientation = try await rotateSimulator(udid, params.clockwise).orientationName
            case (nil, let serial?): orientation = try await rotateEmulator(serial, params.clockwise)
            default: return .failure("devices.rotate needs a udid for a simulator or a serial for an emulator")
            }
            var response = CLIResponse.success
            response.orientation = orientation
            return response
        } catch {
            return .failure(Devices.describe(error))
        }
    }

    private func foldDevice(_ params: CLIRequest.FoldDevice) async -> CLIResponse {
        do {
            try await foldSimulator(params.udid, params.folded)
            return .success
        } catch {
            return .failure(Devices.describe(error))
        }
    }

    /// A Wi-Fi serial becomes the `wifi:` identifier a picked tab persists, so a tab already
    /// showing the phone is found.
    private func deviceTarget(_ params: CLIRequest.ShowDevice) async -> DeviceTarget? {
        switch params.kind {
        case .emulator: return params.avdID.map { .emulator(avdID: $0) }
        case .physical:
            guard let serial = params.serial else { return nil }
            return .physical(serial: await physicalDiscovery.resolvedIdentifier(forSerial: serial))
        case .remote: return params.reservationID.map { .remote(reservationID: $0) }
        case .simulator: return params.udid.map { .simulator(udid: $0) }
        }
    }

    /// The worktree already exists, since `wt` made it; this only opens a
    /// task on it. An unknown caller puts the task outside any group rather
    /// than failing, because the worktree is there either way.
    private func newTask(_ params: CLIRequest.NewTask) async -> CLIResponse {
        let path = params.worktreePath
        guard path.hasPrefix("/") else {
            return .failure("worktreePath must be an absolute path: \(path)")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure("no such directory: \(path)")
        }
        guard let checkout = await inspectCheckout(path),
              CLIPath.resolved(checkout.facts.checkoutRoot) == CLIPath.resolved(path)
        else { return .failure("not a git worktree: \(path)") }

        let windows = frontmostFirst
        let callerTaskID = params.taskID ?? params.tabID.flatMap { tabID in
            windows.lazy.compactMap { $0.taskIDForTab(tabID) }.first
        }
        let caller = callerTaskID.flatMap { id in
            windows.lazy.compactMap { window in window.task(id).map { (task: $0, context: window.context) } }.first
        }
        guard let context = caller?.context ?? windows.first?.context else {
            return .failure("no Plume window is open")
        }
        let liveTasks = TaskStore.listed(((try? context.fetch(FetchDescriptor<WorkTask>())) ?? []).filter { !$0.isArchived })
        // A client that timed out and retried would otherwise get a second
        // task for the same worktree.
        if let existing = Self.taskAlreadyOn(path, among: liveTasks) {
            if params.select { windows.first?.reveal(existing.id) }
            var response = CLIResponse.success
            response.taskID = existing.id
            return response
        }
        let group = caller?.task.group
        let siblings = liveTasks.filter { $0.group?.id == group?.id }
        let task = TaskStore.createTask(
            in: context, title: (path as NSString).lastPathComponent, group: group, siblings: siblings
        )
        task.tabs.first?.workspace = Self.workspace(at: path, checkout: checkout)
        Self.recordCreatedWorktree(
            at: path, checkout: checkout, in: task, worktree: params.createdWorktree, branch: params.createdBranch
        )
        if params.select { windows.first?.reveal(task.id) }
        var response = CLIResponse.success
        response.taskID = task.id
        return response
    }

    /// The task that owns the worktree at `path`, else one with an agent tab
    /// saved exactly there. A terminal's folder never counts: it follows `cd`.
    static func taskAlreadyOn(_ path: String, among tasks: [WorkTask]) -> WorkTask? {
        let standardized = OwnedWorktree.standardized(path)
        let owner = tasks.first { task in task.ownedWorktrees.contains { $0.path == standardized } }
        return owner ?? tasks.first { task in
            task.liveTabs.contains { tab in
                tab.kind == .agent && tab.workingDirectoryPath.map(OwnedWorktree.standardized) == standardized
            }
        }
    }

    /// Deletes a task through `TaskStore`, which closes its terminals. A no-op when no open
    /// window's store has it, or when it has a markdown tab that needs saving, since nothing
    /// here can ask the user; deleting it from the sidebar asks.
    func deleteTask(_ id: UUID) {
        for registration in frontmostFirst {
            let tasks = (try? registration.context.fetch(FetchDescriptor<WorkTask>())) ?? []
            guard let task = tasks.first(where: { $0.id == id }) else { continue }
            guard !task.isSurface else { return }
            let store = MarkdownDocumentStore.shared
            guard !task.tabs.contains(where: { $0.fileContent == .markdown && store.needsSave(tabID: $0.id) }) else { return }
            TaskStore.delete(task, in: registration.context)
            return
        }
    }

    /// Closes a tab through `TaskStore`, as its close button would. A no-op when no open window's
    /// store has it.
    /// Leaves an archived task's tabs alone, since restoring the task brings them back.
    /// Returns whether the tab closed: false for a pinned tab, which `TaskStore` keeps.
    @discardableResult
    func closeTab(_ id: UUID) -> Bool {
        for registration in frontmostFirst {
            let tabs = (try? registration.context.fetch(FetchDescriptor<TaskTab>(predicate: #Predicate { $0.id == id }))) ?? []
            guard let tab = tabs.first else { continue }
            guard !tab.isPinned else { return false }
            if tab.task?.isArchived != true { TaskStore.closeTab(tab, in: registration.context) }
            return true
        }
        return false
    }

    func hasLiveTab(_ id: UUID) -> Bool {
        guard let (task, _) = currentTask(ofTab: id) else { return false }
        return !task.isArchived
    }

    /// The devices that device tabs in tasks that aren't archived show, hidden tabs included.
    func shownDevices() -> ShownDevices {
        let contexts = modelContext.map { [$0] } ?? frontmostFirst.map(\.context)
        var shown = ShownDevices()
        for context in contexts {
            let tasks = (try? context.fetch(FetchDescriptor<WorkTask>())) ?? []
            for task in tasks where !task.isArchived {
                for tab in task.liveTabs where tab.kind == .device {
                    switch tab.deviceTarget {
                    case .emulator(let avd): shown.emulatorAVDs.insert(avd)
                    case .simulator(let udid): shown.simulatorUDIDs.insert(udid)
                    case .physical, .remote, nil: break
                    }
                }
            }
        }
        return shown
    }

    private func openSettings(_ params: CLIRequest.OpenSettings) -> CLIResponse {
        var pane: SettingsPane?
        if let section = params.section {
            guard let named = SettingsPane(rawValue: section) else {
                return .failure("no settings section \(section)")
            }
            pane = named
        }
        guard let window = frontmostFirst.first else {
            return .failure("no Plume window is open")
        }
        if let pane { settingsDefaults.set(pane.rawValue, forKey: SettingsPane.selectionKey) }
        activateApp()
        window.openSettings()
        return .success
    }

    private func linkIssue(_ params: CLIRequest.LinkIssue, action: IssueAction) -> CLIResponse {
        guard let identifier = LinearIdentifier.normalize(params.issue) else {
            return .failure("not a Linear issue identifier or URL: \(params.issue)")
        }
        let windows = frontmostFirst
        let task: WorkTask
        // Nil links at task scope; a tab that is not an agent tab speaks for its task.
        var tab: TaskTab?
        if let taskID = params.taskID {
            guard let found = windows.lazy.compactMap({ $0.task(taskID) }).first else {
                return .failure("no Plume task \(taskID.uuidString)")
            }
            task = found
        } else if let tabID = params.tabID {
            guard let (found, _) = currentTask(ofTab: tabID) else {
                return .failure("no Plume tab \(tabID.uuidString)")
            }
            task = found
            tab = found.liveTabs.first { $0.id == tabID && $0.kind == .agent }
        } else {
            return .failure("issue.\(action.rawValue) needs a taskID or tabID")
        }
        switch action {
        case .link:
            if let target = tab ?? TaskStore.primaryAgentTab(of: task) {
                TaskStore.linkLinearIssue(identifier, to: target)
                tab = target
            } else {
                TaskStore.linkLegacyLinearIssue(identifier, to: task)
            }
            refreshLinearTeam(LinearIdentifier.teamKey(of: identifier))
        case .unlink:
            if let tab {
                TaskStore.unlinkLinearIssue(identifier, from: tab)
            } else {
                TaskStore.unlinkLinearIssue(identifier, from: task)
            }
        }
        var response = CLIResponse.success
        response.taskID = task.id
        response.tabID = tab?.id
        response.issue = identifier
        return response
    }

    /// Unless asked to select it, the tab opens behind the user's selection.
    private func openMarkdown(_ params: CLIRequest.OpenMarkdown) -> CLIResponse {
        guard params.path.hasPrefix("/") else { return .failure("path must be absolute: \(params.path)") }
        guard FileTabContent(path: params.path) != nil else { return .failure(FileTabContent.refusal(of: params.path)) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: params.path, isDirectory: &isDirectory), !isDirectory.boolValue else {
            return .failure("no such file: \(params.path)")
        }
        let found: (task: WorkTask, context: ModelContext)?
        if let taskID = params.taskID {
            found = frontmostFirst.lazy.compactMap { window in window.task(taskID).map { (task: $0, context: window.context) } }.first
        } else if let tabID = params.tabID {
            found = currentTask(ofTab: tabID)
        } else {
            return .failure("markdown.open needs a taskID or tabID")
        }
        guard let (task, context) = found else {
            return .failure("no Plume task for \((params.taskID ?? params.tabID)?.uuidString ?? "")")
        }
        guard TaskStore.canAddTab(.file, to: task) else {
            return .failure("task \(task.id.uuidString) takes no file tabs")
        }
        guard !task.isArchived else {
            return .failure("task \(task.id.uuidString) is archived")
        }
        let existed = TaskStore.fileTab(path: params.path, in: task) != nil
        let tab = TaskStore.openFileTab(path: params.path, in: task, selecting: params.select, context: context)
        if params.select { frontmostFirst.first { $0.context === context }?.reveal(task.id) }
        var response = CLIResponse.success
        response.tabID = tab.id
        response.taskID = task.id
        response.created = !existed
        return response
    }

    /// Opens beside the calling tab, and leaves focus where it was unless
    /// `select` asks for it: an agent's request never pulls the user away.
    private func openWeb(_ params: CLIRequest.OpenWeb) -> CLIResponse {
        guard webTabsEnabled() else { return .failure(Self.webTabsOffMessage) }
        guard let url = URL(string: params.url), ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host() != nil else {
            return .failure("not an http or https URL: \(params.url)")
        }
        guard !WebAddress.hasUserInfo(url) else {
            return .failure("won't open a URL that carries a user name or password")
        }
        let found: (task: WorkTask, context: ModelContext)?
        if let taskID = params.taskID {
            found = frontmostFirst.lazy.compactMap { window in window.task(taskID).map { (task: $0, context: window.context) } }.first
        } else if let tabID = params.tabID {
            found = currentTask(ofTab: tabID)
        } else {
            return .failure("web.open needs a taskID or tabID")
        }
        guard let (task, context) = found else {
            return .failure("no Plume task for \((params.taskID ?? params.tabID)?.uuidString ?? "")")
        }
        guard TaskStore.canAddTab(.web, to: task) else {
            return .failure("task \(task.id.uuidString) takes no web tabs")
        }
        guard !task.isArchived else {
            return .failure("task \(task.id.uuidString) is archived")
        }
        let existed = TaskStore.webTab(showing: url, in: task) != nil
        let tab = TaskStore.openWebTab(url: url, besideTab: params.tabID, focusing: params.select, in: task, context: context)
        if params.select { frontmostFirst.first { $0.context === context }?.reveal(task.id) }
        var response = CLIResponse.success
        response.tabID = tab.id
        response.taskID = task.id
        response.created = !existed
        return response
    }

    private func newTab(_ params: CLIRequest.NewTab) async -> CLIResponse {
        if let directory = params.directory {
            guard directory.hasPrefix("/") else {
                return .failure("directory must be an absolute path: \(directory)")
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDirectory), isDirectory.boolValue else {
                return .failure("no such directory: \(directory)")
            }
        }
        var checkout: Checkout?
        if let directory = params.directory { checkout = await inspectCheckout(directory) }
        let windows = frontmostFirst
        let taskID: UUID
        if let requested = params.taskID {
            taskID = requested
        } else if let tabID = params.tabID {
            guard let owner = windows.lazy.compactMap({ $0.taskIDForTab(tabID) }).first else {
                return .failure("no Plume tab \(tabID.uuidString)")
            }
            taskID = owner
        } else {
            return .failure("tab.new needs a taskID or tabID")
        }
        guard let (task, context) = windows.lazy.compactMap({ window in window.task(taskID).map { ($0, window.context) } }).first else {
            return .failure("no Plume task \(taskID.uuidString)")
        }
        guard TaskStore.canAddTab(.terminal, to: task) else {
            return .failure("task \(taskID.uuidString) takes no terminal tabs")
        }
        let tab = Self.addTerminalTab(
            to: task, directory: params.directory, select: params.select, in: context, directories: directories
        )
        if let directory = params.directory {
            tab.workspace = Self.workspace(at: directory, checkout: checkout)
            if let checkout, CLIPath.resolved(checkout.facts.checkoutRoot) == CLIPath.resolved(directory) {
                Self.recordCreatedWorktree(
                    at: directory, checkout: checkout, in: task,
                    worktree: params.createdWorktree, branch: params.createdBranch
                )
            }
        }
        if params.select { windows.first?.reveal(taskID) }
        var response = CLIResponse.success
        response.tabID = tab.id
        return response
    }

    /// `directory` as git sees it; a folder outside git is a plain directory.
    static func workspace(at directory: String, checkout: Checkout?) -> TabWorkspace {
        guard let checkout else { return .directory(directory) }
        return TabWorkspace(
            kind: checkout.facts.isWorktree ? .worktree : .directory,
            directory: directory,
            repoPath: checkout.facts.repositoryDirectory,
            branchName: checkout.branch
        )
    }

    /// `wt` made the worktree at `path`, the root of `checkout`, for a tab of
    /// `task`, so the task owns it. The request's flags claim that, and the
    /// worktree's own `WorktreeOrigin` has to confirm it. An older `wt` sends
    /// neither flag, and the main checkout is never owned.
    static func recordCreatedWorktree(
        at path: String, checkout: Checkout, in task: WorkTask, worktree: Bool?, branch: Bool?
    ) {
        guard checkout.facts.isWorktree, worktree == true, let origin = checkout.origin else { return }
        task.recordOwnedWorktree(OwnedWorktree(
            path: path,
            repoPath: checkout.facts.repositoryDirectory,
            branch: branch == true && checkout.branch == origin.createdBranch ? checkout.branch : nil
        ))
    }

    /// Unless asked to select it, the new tab opens behind whatever the user
    /// has selected, since a script rarely means to steal focus.
    static func addTerminalTab(
        to task: WorkTask,
        directory: String?,
        select: Bool,
        in context: ModelContext,
        directories: TabDirectoryStore = .shared
    ) -> TaskTab {
        let previous = task.selectedTabID.flatMap { id in task.tabs.first { $0.id == id } }
        let tab = TaskStore.addTab(to: task, kind: .terminal, in: context)
        directories.setDirectory(directory, forTab: tab)
        if !select, let previous {
            TaskStore.selectTab(previous, in: task)
        }
        return tab
    }
}

struct ShownDevices: Equatable {
    var emulatorAVDs: Set<String> = []
    var simulatorUDIDs: Set<String> = []
}
