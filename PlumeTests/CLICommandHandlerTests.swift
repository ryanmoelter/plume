import AppKit
import Foundation
import SwiftData
import Testing

@testable import Plume

/// `tab new` adds a terminal tab to the named task, behind the current
/// selection unless asked to select it; `notify` reports a tab nothing owns.
@MainActor
struct CLICommandHandlerTests {
    private let context: ModelContext

    init() throws {
        let container = try ModelContainer(
            for: Schema([TaskGroup.self, WorkTask.self, TaskTab.self]),
            configurations: [ModelConfiguration(isStoredInMemoryOnly: true)]
        )
        context = ModelContext(container)
    }

    private func registration(
        tasks: [WorkTask],
        window: NSWindow? = nil,
        revealed: @escaping (UUID) -> Void = { _ in }
    ) -> CLICommandHandler.WindowRegistration {
        .init(
            window: { window },
            task: { id in tasks.first { $0.id == id } },
            taskIDForTab: { tabID in tasks.first { $0.tabs.contains { $0.id == tabID } }?.id },
            context: context,
            reveal: revealed
        )
    }

    private func makeHandler(task: WorkTask, revealed: @escaping () -> Void = {}) -> CLICommandHandler {
        let handler = CLICommandHandler()
        handler.orderedWindows = { [] }
        handler.directories = TabDirectoryStore()
        handler.registerWindow(UUID(), registration(tasks: [task]) { _ in revealed() })
        return handler
    }

    @Test func aNewTabOpensBehindTheSelectionWithItsDirectory() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let selected = task.selectedTabID
        let handler = makeHandler(task: task)

        let response = await handler.handle(.newTab(.init(taskID: task.id, directory: "/tmp", select: false)))

        let tabID = try #require(response.tabID)
        let tab = try #require(task.tabs.first { $0.id == tabID })
        #expect(response.ok)
        #expect(tab.kind == .terminal)
        #expect(handler.directories.startingDirectory(for: tab, in: task) == "/tmp")
        #expect(task.selectedTabID == selected)
    }

    @Test func aNewTabSavesItsDirectoryForTheNextLaunch() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let directory = FileManager.default.temporaryDirectory.path
        let handler = makeHandler(task: task)

        let response = await handler.handle(.newTab(.init(taskID: task.id, directory: directory, select: false)))

        let tab = try #require(task.tabs.first { $0.id == response.tabID })
        #expect(tab.workingDirectoryPath == directory)
        #expect(TabDirectoryStore().startingDirectory(for: tab, in: task) == directory)
    }

    @Test func selectingTheNewTabRevealsItsTask() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        var revealed = false
        let handler = makeHandler(task: task) { revealed = true }

        let response = await handler.handle(.newTab(.init(taskID: task.id, directory: nil, select: true)))

        #expect(task.selectedTabID == response.tabID)
        #expect(revealed)
    }

    @Test func anUnknownTaskOrDirectoryFails() async {
        let task = TaskStore.createTask(in: context, siblings: [])
        let handler = makeHandler(task: task)

        #expect(await !handler.handle(.newTab(.init(taskID: UUID(), directory: nil, select: false))).ok)
        let missing = "/nonexistent-\(UUID().uuidString)"
        #expect(await !handler.handle(.newTab(.init(taskID: task.id, directory: missing, select: false))).ok)
        #expect(task.tabs.count == 1)
    }

    @Test func aTabIDOpensInThatTabsCurrentTask() async throws {
        let original = TaskStore.createTask(in: context, siblings: [])
        let destination = TaskStore.createTask(in: context, siblings: [original])
        let caller = TaskStore.addTab(to: original, kind: .terminal, in: context)
        TaskStore.moveTab(caller, to: destination)
        let handler = CLICommandHandler()
        handler.orderedWindows = { [] }
        handler.registerWindow(UUID(), registration(tasks: [original, destination]))

        let response = await handler.handle(.newTab(.init(tabID: caller.id, select: false)))

        let tabID = try #require(response.tabID)
        #expect(destination.tabs.contains { $0.id == tabID })
        #expect(!original.tabs.contains { $0.id == tabID })
    }

    @Test func aTaskIDWinsOverATabIDAndAnUnknownTabFails() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let handler = makeHandler(task: task)

        let response = await handler.handle(.newTab(.init(taskID: task.id, tabID: UUID(), select: false)))
        #expect(response.ok)
        #expect(await !handler.handle(.newTab(.init(tabID: UUID(), select: false))).ok)
        #expect(await !handler.handle(.newTab(.init(select: false))).ok)
    }

    @Test func aRelativeDirectoryFails() async {
        let task = TaskStore.createTask(in: context, siblings: [])
        let handler = makeHandler(task: task)

        let response = await handler.handle(.newTab(.init(taskID: task.id, directory: "tmp", select: false)))

        #expect(response.error == "directory must be an absolute path: tmp")
        #expect(task.tabs.count == 1)
    }

    /// Selecting reveals in the frontmost window, though any window can find
    /// the task.
    @Test func selectingRevealsInTheFrontmostWindow() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let back = NSWindow()
        let front = NSWindow()
        var revealedIn: [String] = []
        let handler = CLICommandHandler()
        handler.orderedWindows = { [front, back] }
        handler.registerWindow(UUID(), registration(tasks: [task], window: front) { _ in revealedIn.append("front") })
        handler.registerWindow(UUID(), registration(tasks: [], window: back) { _ in revealedIn.append("back") })

        #expect(await handler.handle(.newTab(.init(taskID: task.id, directory: nil, select: true))).ok)
        #expect(revealedIn == ["front"])
    }

    @Test func aClosedWindowIsNeverRevealed() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        var revealedIn: [String] = []
        let handler = CLICommandHandler()
        handler.orderedWindows = { [] }
        let open = UUID()
        let closed = UUID()
        handler.registerWindow(open, registration(tasks: [task]) { _ in revealedIn.append("open") })
        handler.registerWindow(closed, registration(tasks: [task]) { _ in revealedIn.append("closed") })
        handler.unregisterWindow(closed)

        #expect(await handler.handle(.newTab(.init(taskID: task.id, directory: nil, select: true))).ok)
        #expect(revealedIn == ["open"])
    }

    @Test func notifyReportsATabNothingOwns() async {
        let handler = CLICommandHandler()
        let known = UUID()
        handler.notify = { tabID, _, _ in tabID == known }

        #expect(await handler.handle(.notify(.init(tabID: known, title: "t", body: ""))).ok)
        #expect(await !handler.handle(.notify(.init(tabID: UUID(), title: "t", body: ""))).ok)
    }

    // MARK: issue.link

    @Test func linkingAnIssueFromATerminalLinksItToItsCurrentTasksAgent() async throws {
        let original = TaskStore.createTask(in: context, siblings: [])
        let destination = TaskStore.createTask(in: context, siblings: [original])
        let caller = TaskStore.addTab(to: original, kind: .terminal, in: context)
        TaskStore.moveTab(caller, to: destination)
        let handler = CLICommandHandler()
        handler.orderedWindows = { [] }
        var refreshed: [String] = []
        handler.refreshLinearTeam = { refreshed.append($0) }
        handler.registerWindow(UUID(), registration(tasks: [original, destination]))

        let response = await handler.handle(
            .linkIssue(.init(issue: "https://linear.app/team/issue/plume-287/title", tabID: caller.id))
        )

        #expect(response.ok)
        #expect(response.issue == "PLUME-287")
        let agent = try #require(TaskStore.primaryAgentTab(of: destination))
        #expect(response.taskID == destination.id)
        #expect(response.tabID == agent.id)
        #expect(TaskStore.linearLinks(for: agent).manual.map(\.identifier) == ["PLUME-287"])
        #expect(original.tabs.allSatisfy { TaskStore.linearLinks(for: $0).isEmpty })
        #expect(refreshed == ["PLUME"])
    }

    @Test func linkingAnIssueFromAChildSessionLinksItToTheChild() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let parent = try #require(task.tabs.first)
        let child = TaskStore.addChildTab(to: task, parent: parent, in: context)
        let handler = makeHandler(task: task)
        handler.refreshLinearTeam = { _ in }

        let response = await handler.handle(.linkIssue(.init(issue: "PLUME-288", tabID: child.id)))

        #expect(response.tabID == child.id)
        #expect(TaskStore.linearLinks(for: child).manual.map(\.identifier) == ["PLUME-288"])
        #expect(TaskStore.linearLinks(for: parent).isEmpty)
    }

    @Test func linkingToATaskWithNoAgentTabLinksInItsOwnData() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let agent = try #require(task.tabs.first)
        TaskStore.addTab(to: task, kind: .terminal, in: context)
        TaskStore.closeTab(agent, in: context)
        let handler = makeHandler(task: task)
        handler.refreshLinearTeam = { _ in }

        let response = await handler.handle(.linkIssue(.init(issue: "PLUME-289", taskID: task.id)))

        #expect(response.ok)
        #expect(TaskIntegrations.decode(task.integrationsData).linear?.manual.map(\.identifier) == ["PLUME-289"])
    }

    @Test func unlinkingAnIssueDemotesIt() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let tab = try #require(task.tabs.first)
        TaskStore.linkLinearIssue("PLUME-287", to: tab)
        let handler = makeHandler(task: task)

        let response = await handler.handle(.unlinkIssue(.init(issue: "plume-287", taskID: task.id)))

        #expect(response.ok)
        let links = TaskStore.linearLinks(for: tab)
        #expect(links.manual.isEmpty)
        #expect(links.unlinked == ["PLUME-287"])
    }

    @Test func linkingNeedsAnIdentifierAndAKnownCaller() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let handler = makeHandler(task: task)
        handler.refreshLinearTeam = { _ in }

        #expect(await !handler.handle(.linkIssue(.init(issue: "not an issue", taskID: task.id))).ok)
        #expect(await !handler.handle(.linkIssue(.init(issue: "A-1", taskID: UUID()))).ok)
        #expect(await !handler.handle(.linkIssue(.init(issue: "A-1", tabID: UUID()))).ok)
        #expect(await !handler.handle(.linkIssue(.init(issue: "A-1"))).ok)
        #expect(task.tabs.allSatisfy { TaskStore.linearLinks(for: $0).isEmpty })
    }

    // MARK: devices.show

    private func show(_ handler: CLICommandHandler, caller: TaskTab, avd: String = "Pixel_8") async -> CLIResponse {
        await handler.handle(.showDevice(.init(tabID: caller.id, kind: .emulator, avdID: avd)))
    }

    @Test func showingADeviceOpensATabBehindTheSelection() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let selected = task.selectedTabID
        let handler = makeHandler(task: task)

        let response = await show(handler, caller: caller)

        let tab = try #require(task.tabs.first { $0.id == response.tabID })
        #expect(response.ok)
        #expect(response.created == true)
        #expect(tab.kind == .device)
        #expect(tab.deviceTarget == .emulator(avdID: "Pixel_8"))
        #expect(tab.title == "Pixel 8")
        #expect(task.selectedTabID == selected)
    }

    @Test func showingADeviceOpensItInASplitBesideTheCaller() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let handler = makeHandler(task: task)

        let response = await show(handler, caller: caller)

        #expect(task.panes.map { $0.map(\.id) } == [[caller.id], [try #require(response.tabID)]])
        #expect(task.selectedTabID == caller.id)
    }

    @Test func aReusedDeviceTabStaysInItsPane() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let empty = TaskStore.addTab(to: task, kind: .device, in: context)
        let handler = makeHandler(task: task)

        let response = await show(handler, caller: caller)

        #expect(response.tabID == empty.id)
        #expect(!task.isSplit)
    }

    @Test func aTabAlreadyOnTheDeviceIsReused() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let handler = makeHandler(task: task)
        let first = await show(handler, caller: caller)

        let again = await show(handler, caller: caller)

        #expect(again.tabID == first.tabID)
        #expect(again.created == false)
        #expect(task.tabs.count == 2)
    }

    @Test func aDeviceTabWithNoDeviceIsUsedBeforeANewOne() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let empty = TaskStore.addTab(to: task, kind: .device, in: context)
        let handler = makeHandler(task: task)

        let response = await handler.handle(.showDevice(.init(tabID: caller.id, kind: .physical, serial: "R5", displayName: "Pixel 8")))

        #expect(response.tabID == empty.id)
        #expect(response.created == false)
        #expect(empty.deviceTarget == .physical(serial: "R5"))
        #expect(empty.title == "Pixel 8")
    }

    /// A finished release clears its tab, which would take the shown device with it.
    @Test func aDeviceTabStillEndingAReservationIsNotUsed() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let ending = TaskStore.addTab(to: task, kind: .device, in: context)
        let ledger = RemoteReservationLedger(
            fileURL: FileManager.default.temporaryDirectory.appending(path: "ledger-\(UUID().uuidString).json")
        )
        let cli = FakeAndroidCLI()
        cli.answer("create", AndroidCLIResult(status: 0, stdout: "New reservation created with id r1.\n", stderr: ""))
        cli.hold("create")
        cli.hold("remove")
        let session = DeviceSession(tabID: ending.id, target: nil, displayName: nil, remoteCLI: cli, ledger: ledger)
        let handler = makeHandler(task: task)
        handler.deviceSessions = DeviceSessionManager()
        handler.deviceSessions.register(session)
        session.reserve(RemoteDeviceModel(manufacturer: "Google", name: "Pixel 6", codename: "oriole", api: 31), projectID: "p")
        while ledger.entries.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        session.endReservation()

        let response = await show(handler, caller: caller)

        #expect(session.state == .endingReservation)
        #expect(response.created == true)
        #expect(response.tabID != ending.id)
        #expect(session.target == nil)
        cli.resume("remove")
        await session.releaseFollowUp?.value
        #expect(session.state == .needsDevice)
    }

    @Test func aWifiSerialFindsTheTabShowingThatPhone() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let showing = TaskStore.addTab(to: task, kind: .device, in: context)
        showing.setDevice(.physical(serial: "wifi:2B021FDH200A2K"), displayName: "Pixel 9")
        let handler = makeHandler(task: task)
        let adb = URL(fileURLWithPath: "/sdk/platform-tools/adb")
        handler.physicalDiscovery = PhysicalDeviceDiscovery(
            list: { ADBListing(adbURL: adb, devices: []) },
            serialNumber: { _, _ in "2B021FDH200A2K" }
        )
        await handler.physicalDiscovery.refresh()

        let response = await handler.handle(.showDevice(.init(tabID: caller.id, kind: .physical, serial: "192.168.1.20:41234")))

        #expect(response.tabID == showing.id)
        #expect(response.created == false)
    }

    @Test func aWifiSerialFindsTheUSBTabOfTheSamePhone() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let showing = TaskStore.addTab(to: task, kind: .device, in: context)
        showing.setDevice(.physical(serial: "2B021FDH200A2K"), displayName: "Pixel 9")
        let handler = makeHandler(task: task)
        let adb = URL(fileURLWithPath: "/sdk/platform-tools/adb")
        handler.physicalDiscovery = PhysicalDeviceDiscovery(
            list: { ADBListing(adbURL: adb, devices: []) },
            serialNumber: { _, _ in "2B021FDH200A2K" }
        )
        await handler.physicalDiscovery.refresh()

        let response = await handler.handle(.showDevice(.init(tabID: caller.id, kind: .physical, serial: "192.168.1.20:41234")))

        #expect(response.tabID == showing.id)
    }

    @Test func aTabSavedUnderAWifiAddressMatchesTheSamePhoneAtANewOne() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let showing = TaskStore.addTab(to: task, kind: .device, in: context)
        showing.setDevice(.physical(serial: "192.168.1.20:41234"), displayName: "Pixel 9")
        let handler = makeHandler(task: task)
        let adb = URL(fileURLWithPath: "/sdk/platform-tools/adb")
        let saved = PhysicalDevice(serial: "192.168.1.20:41234", state: .ready, model: nil)
        let listing = ListingBox(ADBListing(adbURL: adb, devices: [saved]))
        handler.physicalDiscovery = PhysicalDeviceDiscovery(
            list: { listing.list() },
            serialNumber: { _, _ in "2B021FDH200A2K" }
        )
        await handler.physicalDiscovery.refresh()
        listing.listing.devices = [PhysicalDevice(serial: "192.168.1.20:39999", state: .ready, model: nil)]
        await handler.physicalDiscovery.refresh()

        let response = await handler.handle(.showDevice(.init(tabID: caller.id, kind: .physical, serial: "192.168.1.20:39999")))

        #expect(response.tabID == showing.id)
    }

    @Test func aTabOnAnotherDeviceIsNeverRepointed() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let other = TaskStore.addTab(to: task, kind: .device, in: context)
        other.setDevice(.emulator(avdID: "Tablet"), displayName: "Tablet")
        let handler = makeHandler(task: task)

        let response = await show(handler, caller: caller)

        #expect(response.created == true)
        #expect(response.tabID != other.id)
        #expect(other.deviceTarget == .emulator(avdID: "Tablet"))
    }

    @Test func aMovedCallerShowsTheDeviceInItsNewTask() async throws {
        let original = TaskStore.createTask(in: context, siblings: [])
        let destination = TaskStore.createTask(in: context, siblings: [original])
        let caller = TaskStore.addTab(to: original, kind: .terminal, in: context)
        TaskStore.moveTab(caller, to: destination)
        let handler = CLICommandHandler()
        handler.orderedWindows = { [] }
        handler.registerWindow(UUID(), registration(tasks: [original, destination]))

        let response = await show(handler, caller: caller)

        #expect(destination.tabs.contains { $0.id == response.tabID })
        #expect(!original.tabs.contains { $0.kind == .device })
    }

    @Test func showingASimulatorATabCantDriveOpensNoTab() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let handler = makeHandler(task: task)
        let tv = Simulator(udid: "TV", name: "Apple TV", runtime: "tvOS 26.0", state: "Booted")
        let phone = Simulator(udid: "PHONE", name: "iPhone 17", runtime: "iOS 27.0", state: "Booted")
        handler.simulatorCatalog = { .listed(developerDirectory: "/Xcode", simulators: [tv, phone]) }

        let refused = await handler.handle(.showDevice(.init(tabID: caller.id, kind: .simulator, udid: "TV")))
        #expect(!refused.ok)
        #expect(task.tabs.count == 1)

        let shown = await handler.handle(.showDevice(.init(tabID: caller.id, kind: .simulator, displayName: "iPhone 17", udid: "PHONE")))
        #expect(shown.ok)
        #expect(task.tabs.contains { $0.deviceTarget == .simulator(udid: "PHONE") })
    }

    // MARK: devices.closeClaimedTab

    private func closeClaimed(_ handler: CLICommandHandler, caller: TaskTab, avd: String = "Pixel_8") async -> CLIResponse {
        await handler.handle(.closeClaimedDeviceTab(.init(tabID: caller.id, kind: .emulator, avdID: avd)))
    }

    @Test func releasingClosesTheTabAClaimOpened() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let handler = makeHandler(task: task)
        let shown = await show(handler, caller: caller)
        let opened = try #require(shown.tabID)

        #expect(await closeClaimed(handler, caller: caller).ok)

        #expect(!task.liveTabs.contains { $0.id == opened })
    }

    @Test func releasingLeavesATabTheUserOpened() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let own = TaskStore.addDeviceTab(to: task, besideTab: caller.id, in: context)
        own.setDevice(.emulator(avdID: "Pixel_8"), displayName: "Pixel 8")
        let handler = makeHandler(task: task)

        _ = await closeClaimed(handler, caller: caller)

        #expect(task.liveTabs.contains { $0.id == own.id })
    }

    @Test func releasingLeavesATabTheUserChanged() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let handler = makeHandler(task: task)
        let opened = try #require(await show(handler, caller: caller).tabID)
        let tab = try #require(task.tabs.first { $0.id == opened })
        tab.setDevice(.emulator(avdID: "Other"), displayName: "Other")

        _ = await closeClaimed(handler, caller: caller)

        #expect(task.liveTabs.contains { $0.id == opened })
    }

    @Test func releasingASimulatorClosesTheTabItsClaimOpened() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let handler = makeHandler(task: task)
        let phone = Simulator(udid: "PHONE", name: "iPhone 17", runtime: "iOS 27.0", state: "Booted")
        handler.simulatorCatalog = { .listed(developerDirectory: "/Xcode", simulators: [phone]) }
        let opened = try #require(await handler.handle(.showDevice(.init(tabID: caller.id, kind: .simulator, udid: "PHONE"))).tabID)

        _ = await handler.handle(.closeClaimedDeviceTab(.init(tabID: caller.id, kind: .simulator, udid: "PHONE")))

        #expect(!task.liveTabs.contains { $0.id == opened })
    }

    @Test func showingNeedsAKnownCallerAndATarget() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let handler = makeHandler(task: task)

        #expect(await !handler.handle(.showDevice(.init(tabID: UUID(), kind: .emulator, avdID: "A"))).ok)
        #expect(await !handler.handle(.showDevice(.init(tabID: caller.id, kind: .emulator))).ok)
        #expect(await !handler.handle(.showDevice(.init(tabID: caller.id, kind: .remote, reservationID: "r"))).ok)
        #expect(task.tabs.count == 1)
    }

    // MARK: devices.rotate

    @Test func rotatingReachesTheNamedKindOfDevice() async {
        let handler = CLICommandHandler()
        var turned: [String] = []
        handler.rotateSimulator = { udid, clockwise in
            turned.append("\(udid) \(clockwise)")
            return .landscape
        }
        handler.rotateEmulator = { serial, clockwise in
            turned.append("\(serial) \(clockwise)")
            throw DeviceConnectionError(message: "no running emulator is \(serial)")
        }

        let simulator = await handler.handle(.rotateDevice(.init(udid: "PHONE", clockwise: false)))
        #expect(simulator.ok)
        #expect(simulator.orientation == "landscape")
        let emulator = await handler.handle(.rotateDevice(.init(serial: "emulator-5554", clockwise: true)))
        #expect(emulator.error == "no running emulator is emulator-5554")
        #expect(await !handler.handle(.rotateDevice(.init(clockwise: true))).ok)
        #expect(turned == ["PHONE false", "emulator-5554 true"])
    }

    // MARK: devices.fold

    @Test func foldingReachesTheSimulator() async {
        let handler = CLICommandHandler()
        var folds: [String] = []
        handler.foldSimulator = { udid, folded in
            folds.append("\(udid) \(folded)")
            if !folded { throw DeviceConnectionError(message: "it didn't unfold") }
        }

        #expect(await handler.handle(.foldDevice(.init(udid: "DUO", folded: true))).ok)
        #expect(await handler.handle(.foldDevice(.init(udid: "DUO", folded: false))).error == "it didn't unfold")
        #expect(folds == ["DUO true", "DUO false"])
    }

    // MARK: devices.reserve and devices.release

    private final class Reservations {
        var started: [(tab: UUID, model: String, displayName: String, project: String)] = []
    }

    private func makeReservingHandler(
        task: WorkTask,
        store: DeviceRegistryStore,
        project: String? = "p",
        recentModel: String? = "akita/34",
        models: [RemoteDeviceModel] = [RemoteDeviceModel(manufacturer: "Google", name: "Pixel 8", codename: "shiba", api: 34)],
        reservations: Reservations
    ) -> CLICommandHandler {
        let handler = makeHandler(task: task)
        handler.deviceLeases = DeviceLeaseCoordinator(store: store, leases: DeviceLeaseStore(), appSocket: "/me.sock")
        handler.remoteDevices = .init(
            project: { project },
            recentModel: { recentModel },
            models: { models },
            reserve: { tab, model, displayName, project in reservations.started.append((tab.id, model, displayName, project)) }
        )
        return handler
    }

    @Test func reservingRecordsAClaimAndStartsTheReservationInANewDeviceTab() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let selected = task.selectedTabID
        let store = try makeDeviceStore()
        let reservations = Reservations()
        let handler = makeReservingHandler(task: task, store: store, reservations: reservations)

        let response = await handler.handle(.reserveDevice(.init(tabID: caller.id, ttl: 600, worktree: "/w", branch: "b")))

        #expect(response.ok)
        #expect(response.created == true)
        let claimID = try #require(response.claimID)
        let tab = try #require(task.tabs.first { $0.id == response.tabID })
        #expect(tab.kind == .device)
        #expect(task.selectedTabID == selected)
        let pending = try #require(try store.load().pending[DeviceRegistry.pendingKey(claim: claimID)])
        #expect(pending.owner == .tab(id: caller.id, app: "/me.sock"))
        #expect(pending.deviceTabID == tab.id)
        #expect(pending.model == "akita/34")
        #expect(reservations.started.map(\.tab) == [tab.id])
        #expect(reservations.started.first?.model == "akita/34")
        #expect(reservations.started.first?.project == "p")
    }

    @Test func reservingUsesAnEmptyDeviceTabFirst() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let empty = TaskStore.addTab(to: task, kind: .device, in: context)
        let reservations = Reservations()
        let handler = makeReservingHandler(task: task, store: try makeDeviceStore(), reservations: reservations)

        let response = await handler.handle(.reserveDevice(.init(tabID: caller.id, model: "shiba/34", projectID: "q")))

        #expect(response.tabID == empty.id)
        #expect(response.created == false)
        #expect(reservations.started.first?.model == "shiba/34")
        #expect(reservations.started.first?.project == "q")
    }

    @Test func concurrentReservationsNeverShareAnEmptyDeviceTab() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let first = try #require(task.tabs.first)
        let second = TaskStore.addTab(to: task, kind: .terminal, in: context)
        let empty = TaskStore.addTab(to: task, kind: .device, in: context)
        let reservations = Reservations()
        let handler = makeReservingHandler(task: task, store: try makeDeviceStore(), reservations: reservations)
        let (firstID, secondID) = (first.id, second.id)

        async let one = handler.handle(.reserveDevice(.init(tabID: firstID)))
        async let two = handler.handle(.reserveDevice(.init(tabID: secondID)))
        let tabs = await [one.tabID, two.tabID]

        #expect(tabs.contains(empty.id))
        #expect(Set(tabs.compactMap { $0 }).count == 2)
        #expect(Set(reservations.started.map(\.tab)).count == 2)
    }

    @Test func aSecondReservationFromOneTabJoinsTheFirst() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let store = try makeDeviceStore()
        let reservations = Reservations()
        let handler = makeReservingHandler(task: task, store: store, reservations: reservations)

        let first = await handler.handle(.reserveDevice(.init(tabID: caller.id)))
        let again = await handler.handle(.reserveDevice(.init(tabID: caller.id)))

        #expect(again.ok)
        #expect(again.claimID == first.claimID)
        #expect(again.tabID == first.tabID)
        #expect(again.created == false)
        #expect(reservations.started.count == 1)
        #expect(try store.load().pending.count == 1)
        #expect(task.tabs.filter { $0.kind == .device }.count == 1)
    }

    @Test func aReservationThatOutlastsTheCallersWaitIsAbandoned() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let store = try makeDeviceStore()
        let reservations = Reservations()
        let handler = makeReservingHandler(task: task, store: store, project: nil, reservations: reservations)
        var clock = Date(timeIntervalSince1970: 1_000)
        handler.clock = { clock }
        handler.remoteDevices.project = {
            clock += CLICommandHandler.reserveDeadline
            return "p"
        }

        let response = await handler.handle(.reserveDevice(.init(tabID: caller.id)))

        #expect(response.error?.contains("took too long") == true)
        #expect(reservations.started.isEmpty)
        #expect(task.tabs.count == 1)
        #expect(try store.load().pending.isEmpty)
    }

    @Test func joiningAClaimForAnotherModelFails() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let store = try makeDeviceStore()
        let reservations = Reservations()
        let handler = makeReservingHandler(task: task, store: store, reservations: reservations)
        _ = await handler.handle(.reserveDevice(.init(tabID: caller.id)))

        let other = await handler.handle(.reserveDevice(.init(tabID: caller.id, model: "shiba/34")))
        let same = await handler.handle(.reserveDevice(.init(tabID: caller.id, model: "akita/34")))

        #expect(other.error == "this tab is already reserving akita/34; release it before reserving shiba/34")
        #expect(same.ok)
        #expect(reservations.started.count == 1)
    }

    private let catalog = [
        RemoteDeviceModel(manufacturer: "Google", name: "Pixel 8", codename: "shiba", api: 34),
        RemoteDeviceModel(manufacturer: "Google", name: "Pixel Tablet", codename: "tangorpro", api: 34),
        RemoteDeviceModel(manufacturer: "Google", name: "Pixel Tablet", codename: "tangorpro", api: 36),
        RemoteDeviceModel(manufacturer: "Samsung", name: "Galaxy Tab S9", codename: "gts9", api: 35),
    ]

    @Test func reservingByFormPicksTheNewestModelOfThatForm() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let reservations = Reservations()
        let handler = makeReservingHandler(task: task, store: try makeDeviceStore(), models: catalog, reservations: reservations)

        let response = await handler.handle(.reserveDevice(.init(tabID: caller.id, form: .tablet)))

        #expect(response.ok)
        #expect(reservations.started.map(\.model) == ["tangorpro/36"])
        #expect(reservations.started.map(\.displayName) == ["Pixel Tablet"])
        #expect(handler.deviceLeases.claim(ownedBy: .tab(id: caller.id, app: "/me.sock"))?.form == .tablet)
    }

    @Test func reservingByFormPrefersTheModelLastReserved() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let reservations = Reservations()
        let handler = makeReservingHandler(
            task: task, store: try makeDeviceStore(), recentModel: "gts9/35", models: catalog, reservations: reservations
        )

        _ = await handler.handle(.reserveDevice(.init(tabID: caller.id, form: .tablet)))

        #expect(reservations.started.map(\.model) == ["gts9/35"])
    }

    @Test func reservingAFormTheCatalogLacksFails() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let reservations = Reservations()
        let store = try makeDeviceStore()
        let handler = makeReservingHandler(task: task, store: store, models: catalog, reservations: reservations)

        let response = await handler.handle(.reserveDevice(.init(tabID: caller.id, form: .foldable)))

        #expect(response.error?.hasPrefix("Device Streaming offers no foldable; pass --model=<codename/api>, one of: shiba/34") == true)
        #expect(reservations.started.isEmpty)
        #expect(try store.load().pending.isEmpty)
    }

    @Test func joiningAClaimForAnotherFormFails() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let reservations = Reservations()
        let handler = makeReservingHandler(task: task, store: try makeDeviceStore(), models: catalog, reservations: reservations)
        _ = await handler.handle(.reserveDevice(.init(tabID: caller.id, form: .tablet)))

        let phone = await handler.handle(.reserveDevice(.init(tabID: caller.id, form: .phone)))
        let tablet = await handler.handle(.reserveDevice(.init(tabID: caller.id, form: .tablet)))

        #expect(phone.error == "this tab is already reserving tangorpro/36, a tablet; release it before reserving a phone")
        #expect(tablet.ok)
        #expect(reservations.started.count == 1)
    }

    @Test func joiningAClaimWritesItsPendingEntryAgain() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let store = try makeDeviceStore()
        let handler = makeReservingHandler(task: task, store: store, reservations: Reservations())
        let first = await handler.handle(.reserveDevice(.init(tabID: caller.id)))
        let claimID = try #require(first.claimID)
        try store.withLock {
            var registry = try store.load()
            registry.pending = [:]
            try store.save(registry)
        }

        let again = await handler.handle(.reserveDevice(.init(tabID: caller.id)))

        #expect(again.claimID == claimID)
        #expect(try store.load().pending[DeviceRegistry.pendingKey(claim: claimID)]?.owner == .tab(id: caller.id, app: "/me.sock"))
    }

    @Test func reservingRefusesWithoutACallerAProjectOrAModel() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let caller = try #require(task.tabs.first)
        let reservations = Reservations()
        let store = try makeDeviceStore()

        let unknown = await makeReservingHandler(task: task, store: store, reservations: reservations)
            .handle(.reserveDevice(.init(tabID: UUID())))
        let noProject = await makeReservingHandler(task: task, store: store, project: nil, reservations: reservations)
            .handle(.reserveDevice(.init(tabID: caller.id)))
        let noModel = await makeReservingHandler(task: task, store: store, recentModel: nil, reservations: reservations)
            .handle(.reserveDevice(.init(tabID: caller.id)))
        let untracked = makeHandler(task: task)
        untracked.deviceLeases = DeviceLeaseCoordinator(store: store, leases: DeviceLeaseStore())
        let notTracking = await untracked.handle(.reserveDevice(.init(tabID: caller.id, model: "a/1", projectID: "p")))

        #expect(unknown.error?.contains("no Plume tab") == true)
        #expect(noProject.error?.contains("no Device Streaming project") == true)
        #expect(noModel.error?.contains("one of: shiba/34") == true)
        #expect(notTracking.error == "this Plume isn't tracking device leases")
        #expect(reservations.started.isEmpty)
        #expect(task.tabs.count == 1)
        #expect(try store.load().pending.isEmpty)
    }

    @Test func releasingNeedsALeaseThisAppHolds() async throws {
        let task = TaskStore.createTask(in: context, siblings: [])
        let handler = makeReservingHandler(task: task, store: try makeDeviceStore(), reservations: Reservations())

        let response = await handler.handle(.releaseDevice(.init(key: "remote:r1")))

        #expect(response.error == "this Plume holds no lease on remote:r1")
    }
}
