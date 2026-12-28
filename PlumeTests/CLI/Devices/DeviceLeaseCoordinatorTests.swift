import Foundation
import os
import Testing
@testable import Plume

/// The app's side of the registry: forgetting a tab drops what it owns and ends a remote
/// reservation, launch and expiry clear stale leases, and every change leaves other apps' leases
/// alone.
@MainActor
struct DeviceLeaseCoordinatorTests {
    let store: DeviceRegistryStore
    let me = "/me/cli.sock"
    let otherApp = "/other/cli.sock"
    let now = Date(timeIntervalSince1970: 1_000_000)
    let ownerTab = UUID()
    let deviceTab = UUID()
    private let recorder = Recorder()
    let coordinator: DeviceLeaseCoordinator

    @MainActor private final class Recorder {
        var ended: [String] = []
        var closed: [UUID] = []
        var returnedToPicker: [UUID] = []
        var abandoned: [(tab: UUID, reason: String)] = []
        var extended: [(tab: UUID, until: Date)] = []
        var live: Set<UUID> = []
    }

    init() throws {
        store = try makeDeviceStore()
        let recorder = recorder
        let now = now
        coordinator = DeviceLeaseCoordinator(
            store: store,
            leases: DeviceLeaseStore(),
            effects: .init(
                endReservation: { recorder.ended.append($0.remote?.reservationID ?? "?") },
                closeTab: { recorder.closed.append($0) },
                endTabReservation: { recorder.returnedToPicker.append($0) },
                abandonTabReservation: { recorder.abandoned.append(($0, $1)) },
                extendTabReservation: { recorder.extended.append(($0, $1)) },
                isTabLive: { recorder.live.contains($0) }
            ),
            appSocket: me,
            now: { now }
        )
    }

    func lease(
        _ kind: DeviceKind,
        owner: DeviceLeaseOwner,
        serial: String,
        deviceTab: UUID? = nil,
        createdByClaim: Bool = false,
        expiresIn: TimeInterval = 600
    ) -> DeviceLease {
        DeviceLease(
            kind: kind,
            serial: serial,
            avd: kind == .emulator ? "Pixel_8" : nil,
            owner: owner,
            claimedAt: now,
            expiresAt: now.addingTimeInterval(expiresIn),
            deviceTabID: deviceTab,
            deviceTabCreatedByClaim: createdByClaim,
            remote: kind == .remote ? .init(reservationID: serial, projectID: "p") : nil
        )
    }

    func pending(owner: DeviceLeaseOwner, deviceTab: UUID? = nil, expiresIn: TimeInterval = 600) -> PendingDevice {
        PendingDevice(owner: owner, kind: .remote, deviceTabID: deviceTab, startedAt: now, expiresAt: now.addingTimeInterval(expiresIn))
    }

    func save(_ registry: DeviceRegistry) throws { try store.save(registry) }
    func registry() throws -> DeviceRegistry { try store.load() }

    @Test func forgettingAnOwnerDropsItsLeasesAndEndsItsReservation() async throws {
        let mine = DeviceLeaseOwner.tab(id: ownerTab, app: me)
        let sameTabOtherApp = DeviceLeaseOwner.tab(id: ownerTab, app: otherApp)
        let preexisting = UUID()
        try save(DeviceRegistry(
            devices: [
                "emulator-5554": lease(.emulator, owner: mine, serial: "emulator-5554"),
                "remote:r1": lease(.remote, owner: mine, serial: "r1", deviceTab: deviceTab, createdByClaim: true),
                "remote:r2": lease(.remote, owner: mine, serial: "r2", deviceTab: preexisting),
                "R5": lease(.physical, owner: sameTabOtherApp, serial: "R5"),
            ],
            pending: ["claim:x": pending(owner: mine)]
        ))

        coordinator.tabForgotten(ownerTab)
        await coordinator.settle()

        let after = try registry()
        #expect(Set(after.devices.keys) == ["R5"])
        #expect(after.pending.isEmpty)
        #expect(Set(recorder.ended) == ["r1", "r2"])
        #expect(recorder.closed == [deviceTab])
    }

    @Test func forgettingADeviceTabKeepsALocalLeaseButDropsARemoteOne() async throws {
        let mine = DeviceLeaseOwner.tab(id: ownerTab, app: me)
        try save(DeviceRegistry(
            devices: [
                "emulator-5554": lease(.emulator, owner: mine, serial: "emulator-5554", deviceTab: deviceTab, createdByClaim: true),
                "remote:r1": lease(.remote, owner: mine, serial: "r1", deviceTab: deviceTab, createdByClaim: true),
            ],
            pending: ["claim:x": pending(owner: mine, deviceTab: deviceTab)]
        ))

        coordinator.tabForgotten(deviceTab)
        await coordinator.settle()

        let after = try registry()
        #expect(Set(after.devices.keys) == ["emulator-5554"])
        #expect(after.devices["emulator-5554"]?.deviceTabID == nil)
        #expect(after.devices["emulator-5554"]?.deviceTabCreatedByClaim == false)
        #expect(after.pending.isEmpty)
        #expect(recorder.ended.isEmpty)
        #expect(recorder.closed.isEmpty)
    }

    @Test func forgettingAnOwnerKeepsTheAVDItIsBooting() async throws {
        let mine = DeviceLeaseOwner.tab(id: ownerTab, app: me)
        let booting = PendingDevice(owner: mine, kind: .emulator, avd: "Pixel_8", startedAt: now, expiresAt: now.addingTimeInterval(900))
        try save(DeviceRegistry(pending: ["avd:Pixel_8": booting, "claim:x": pending(owner: mine)]))

        coordinator.tabForgotten(ownerTab)
        await coordinator.settle()

        #expect(try registry().pending == ["avd:Pixel_8": booting])
    }

    /// A `plume` that finishes booting after its tab closed writes a lease for that tab anyway.
    @Test func aLeaseThatAppearsForAForgottenTabIsDropped() async throws {
        let restored = UUID()
        coordinator.tabForgotten(ownerTab)
        coordinator.tabForgotten(restored)
        recorder.live = [restored]
        await coordinator.settle()
        try save(DeviceRegistry(devices: [
            "emulator-5554": lease(.emulator, owner: .tab(id: ownerTab, app: me), serial: "emulator-5554"),
            "emulator-5556": lease(.emulator, owner: .tab(id: restored, app: me), serial: "emulator-5556"),
            "R5": lease(.physical, owner: .tab(id: ownerTab, app: otherApp), serial: "R5"),
        ]))

        coordinator.refresh()
        await coordinator.settle()
        await coordinator.settle()

        #expect(Set(try registry().devices.keys) == ["emulator-5556", "R5"])
    }

    /// Archiving a task forgets the claimant and its device tab together. Closing the device
    /// tab's session already ended the reservation, and the archived tab must survive a restore.
    @Test func archivingAClaimantAndItsDeviceTabEndsNothingTwice() async throws {
        try await coordinator.beginClaim(claim(created: true))
        coordinator.reservationEvent(.attached(reservationID: "r1", serial: "localhost:40001"), deviceTab: deviceTab)
        await coordinator.settle()

        coordinator.tabForgotten(ownerTab)
        coordinator.tabForgotten(deviceTab)
        await coordinator.settle()
        await coordinator.settle()

        #expect(try registry().devices.isEmpty)
        #expect(recorder.ended.isEmpty)
        #expect(recorder.closed.isEmpty)
        #expect(recorder.returnedToPicker.isEmpty)
    }

    /// A restored task brings its device tab back, and a reservation claimed into it later must
    /// still end with its lease.
    @Test func aRestoredDeviceTabEndsItsReservationAgain() async throws {
        coordinator.tabForgotten(deviceTab)
        await coordinator.settle()
        recorder.live = [deviceTab]
        try await coordinator.beginClaim(claim(created: false))
        coordinator.reservationEvent(.attached(reservationID: "r1", serial: "localhost:40001"), deviceTab: deviceTab)
        await coordinator.settle()

        #expect(try await coordinator.releaseLease("remote:r1") != nil)

        #expect(recorder.ended == ["r1"])
    }

    @Test func theLaunchSweepLeavesOtherAppsLeasesAlone() async throws {
        let live = DeviceLeaseOwner.tab(id: ownerTab, app: me)
        let gone = DeviceLeaseOwner.tab(id: UUID(), app: me)
        let other = DeviceLeaseOwner.tab(id: UUID(), app: otherApp)
        try save(DeviceRegistry(
            devices: [
                "emulator-5554": lease(.emulator, owner: live, serial: "emulator-5554", deviceTab: deviceTab),
                "emulator-5556": lease(.emulator, owner: gone, serial: "emulator-5556"),
                "remote:r1": lease(.remote, owner: live, serial: "r1"),
                "remote:r2": lease(.remote, owner: other, serial: "r2"),
                "R5": lease(.physical, owner: other, serial: "R5"),
                "R6": lease(.physical, owner: .label("/repo"), serial: "R6"),
            ],
            pending: ["claim:a": pending(owner: live), "avd:B": pending(owner: gone), "claim:c": pending(owner: other)]
        ))

        coordinator.sweepAtLaunch(liveTabIDs: [ownerTab])
        await coordinator.settle()

        let after = try registry()
        #expect(Set(after.devices.keys) == ["emulator-5554", "remote:r2", "R5", "R6"])
        #expect(after.devices["emulator-5554"]?.deviceTabID == nil)
        #expect(Set(after.pending.keys) == ["claim:c"])
        #expect(recorder.ended.isEmpty)
    }

    @Test func theReapDropsOnlyThisAppsExpiredLeases() async throws {
        let mine = DeviceLeaseOwner.tab(id: ownerTab, app: me)
        let other = DeviceLeaseOwner.tab(id: ownerTab, app: otherApp)
        try save(DeviceRegistry(
            devices: [
                "emulator-5554": lease(.emulator, owner: mine, serial: "emulator-5554", expiresIn: -1),
                "emulator-5556": lease(.emulator, owner: mine, serial: "emulator-5556"),
                "remote:r1": lease(.remote, owner: mine, serial: "r1", deviceTab: deviceTab, createdByClaim: true, expiresIn: -1),
                "R5": lease(.physical, owner: other, serial: "R5", expiresIn: -1),
            ],
            pending: ["claim:a": pending(owner: mine, expiresIn: -1)]
        ))

        coordinator.reapExpired()
        await coordinator.settle()

        let after = try registry()
        #expect(Set(after.devices.keys) == ["emulator-5556", "R5"])
        #expect(after.pending.isEmpty)
        #expect(recorder.ended == ["r1"])
        #expect(recorder.closed == [deviceTab])
    }

    @Test func quittingDropsThisAppsRemoteLeases() throws {
        let mine = DeviceLeaseOwner.tab(id: ownerTab, app: me)
        let other = DeviceLeaseOwner.tab(id: ownerTab, app: otherApp)
        try save(DeviceRegistry(
            devices: [
                "emulator-5554": lease(.emulator, owner: mine, serial: "emulator-5554"),
                "remote:r1": lease(.remote, owner: mine, serial: "r1"),
                "remote:r2": lease(.remote, owner: other, serial: "r2"),
            ],
            pending: ["claim:a": pending(owner: mine)]
        ))

        coordinator.dropRemoteLeasesForTermination()

        let after = try registry()
        #expect(Set(after.devices.keys) == ["emulator-5554", "remote:r2"])
        #expect(after.pending.isEmpty)
    }

    @Test func theStoreHoldsThisAppsLeasesByOwnerTab() async throws {
        let mine = DeviceLeaseOwner.tab(id: ownerTab, app: me)
        try save(DeviceRegistry(devices: [
            "emulator-5554": lease(.emulator, owner: mine, serial: "emulator-5554"),
            "R5": lease(.physical, owner: .tab(id: ownerTab, app: otherApp), serial: "R5"),
        ]))

        coordinator.refresh()
        await coordinator.settle()

        let held = coordinator.leases.leases(ownedBy: [ownerTab, UUID()])
        #expect(held.map(\.serial) == ["emulator-5554"])
        #expect(DeviceLeaseStore.summary(held) == "emulator-5554 (Pixel_8)")
    }

    // MARK: Remote claims

    func claim(created: Bool = true) -> RemoteClaim {
        RemoteClaim(
            owner: .tab(id: ownerTab, app: me), deviceTabID: deviceTab, deviceTabCreated: created,
            model: "akita/34", projectID: "p", ttl: 600, worktree: "/w", branch: "b"
        )
    }

    @Test func aClaimIsPendingUntilItsDeviceConnectsAndThenLeased() async throws {
        var claim = claim()
        claim.form = .tablet
        try await coordinator.beginClaim(claim)
        let pending = try #require(try registry().pending[DeviceRegistry.pendingKey(claim: claim.id)])
        #expect(pending.owner == claim.owner)
        #expect(pending.deviceTabID == deviceTab)

        coordinator.reservationEvent(.attached(reservationID: "r1", serial: "localhost:40001"), deviceTab: deviceTab)
        await coordinator.settle()

        let after = try registry()
        #expect(after.pending.isEmpty)
        #expect(after.devices["remote:r1"] == DeviceLease(
            kind: .remote, serial: "localhost:40001", form: .tablet, model: "akita/34", owner: claim.owner, worktree: "/w", branch: "b",
            claimedAt: now, expiresAt: now.addingTimeInterval(600), deviceTabID: deviceTab, deviceTabCreatedByClaim: true,
            remote: .init(reservationID: "r1", projectID: "p", claimID: claim.id)
        ))
        #expect(coordinator.leases.leases(ownedBy: [ownerTab]).map(\.serial) == ["localhost:40001"])
    }

    @Test func aReconnectMovesTheLeaseToItsNewPort() async throws {
        try await coordinator.beginClaim(claim())
        coordinator.reservationEvent(.attached(reservationID: "r1", serial: "localhost:40001"), deviceTab: deviceTab)
        coordinator.reservationEvent(.attached(reservationID: "r1", serial: "localhost:40002"), deviceTab: deviceTab)
        await coordinator.settle()

        #expect(try registry().devices["remote:r1"]?.serial == "localhost:40002")
    }

    @Test func aFailedReservationMarksItsClaim() async throws {
        let claim = claim()
        try await coordinator.beginClaim(claim)
        coordinator.reservationEvent(.failed("quota exceeded"), deviceTab: deviceTab)
        await coordinator.settle()

        #expect(try registry().pending[DeviceRegistry.pendingKey(claim: claim.id)]?.error == "quota exceeded")
        #expect(recorder.closed.isEmpty)
        #expect(recorder.abandoned.map(\.tab) == [deviceTab])
        #expect(recorder.abandoned.first?.reason == "quota exceeded")
    }

    @Test func aReconnectThatFailsLeavesTheReservationRunning() async throws {
        try await coordinator.beginClaim(claim())
        coordinator.reservationEvent(.attached(reservationID: "r1", serial: "localhost:40001"), deviceTab: deviceTab)
        coordinator.reservationEvent(.failed("adb connect failed"), deviceTab: deviceTab)
        await coordinator.settle()

        #expect(recorder.abandoned.isEmpty)
        #expect(try registry().devices["remote:r1"] != nil)
    }

    @Test func aClaimsDeviceConnectingExtendsItsReservationToTheTTL() async throws {
        try await coordinator.beginClaim(claim())
        coordinator.reservationEvent(.attached(reservationID: "r1", serial: "localhost:40001"), deviceTab: deviceTab)
        while recorder.extended.isEmpty { await Task.yield() }
        coordinator.reservationEvent(.attached(reservationID: "r1", serial: "localhost:40002"), deviceTab: deviceTab)
        await coordinator.settle()

        #expect(recorder.extended.map(\.tab) == [deviceTab])
        #expect(recorder.extended.first?.until == now.addingTimeInterval(600))
    }

    @Test func extendingALeaseGoesToItsDeviceTab() async throws {
        try await coordinator.beginClaim(claim())
        coordinator.reservationEvent(.attached(reservationID: "r1", serial: "localhost:40001"), deviceTab: deviceTab)
        await coordinator.settle()
        while recorder.extended.isEmpty { await Task.yield() }

        try await coordinator.extendLease("remote:r1", ttl: 7200)
        await #expect(throws: CLIFailure("this Plume holds no remote lease on remote:r2")) {
            try await coordinator.extendLease("remote:r2", ttl: 7200)
        }

        #expect(recorder.extended.last?.tab == deviceTab)
        #expect(recorder.extended.last?.until == now.addingTimeInterval(7200))
    }

    @Test func anEndedReservationTakesItsLeaseOrMarksItsClaim() async throws {
        let first = claim()
        try await coordinator.beginClaim(first)
        coordinator.reservationEvent(.attached(reservationID: "r1", serial: "localhost:40001"), deviceTab: deviceTab)
        coordinator.reservationEvent(.ended(reservationID: "r1"), deviceTab: deviceTab)
        let second = claim()
        try await coordinator.beginClaim(second)
        coordinator.reservationEvent(.ended(reservationID: nil), deviceTab: deviceTab)
        await coordinator.settle()

        let after = try registry()
        #expect(after.devices.isEmpty)
        #expect(after.pending[DeviceRegistry.pendingKey(claim: second.id)]?.error == "the reservation ended before the device connected")
        #expect(recorder.ended.isEmpty)
    }

    @Test func releasingALeaseEndsItsReservationAndClosesTheTabItOpened() async throws {
        try await coordinator.beginClaim(claim())
        coordinator.reservationEvent(.attached(reservationID: "r1", serial: "localhost:40001"), deviceTab: deviceTab)
        await coordinator.settle()

        #expect(try await coordinator.releaseLease("remote:r1") != nil)
        #expect(try await coordinator.releaseLease("remote:r1") == nil)

        #expect(try registry().devices.isEmpty)
        #expect(recorder.ended == ["r1"])
        #expect(recorder.closed == [deviceTab])
    }

    @Test func anotherAppsLeaseIsNotReleased() async throws {
        try save(DeviceRegistry(devices: ["remote:r1": lease(.remote, owner: .tab(id: ownerTab, app: otherApp), serial: "r1")]))

        #expect(try await coordinator.releaseLease("remote:r1") == nil)
        #expect(try registry().devices.count == 1)
    }

    @Test func forgettingTheClaimantStopsAReservationStillStarting() async throws {
        try await coordinator.beginClaim(claim(created: true))
        coordinator.tabForgotten(ownerTab)
        await coordinator.settle()
        #expect(recorder.closed == [deviceTab])
        #expect(try registry().pending.isEmpty)

        try await coordinator.beginClaim(claim(created: false))
        coordinator.tabForgotten(ownerTab)
        await coordinator.settle()
        #expect(recorder.returnedToPicker == [deviceTab])
    }

    @Test func aDeviceTabHoldsOneClaimAtATime() async throws {
        try await coordinator.beginClaim(claim())
        await #expect(throws: CLIFailure.self) { try await coordinator.beginClaim(claim()) }
        #expect(try registry().pending.count == 1)
    }

    @Test func aClaimantForgottenWhileItsClaimIsWrittenStopsTheClaim() async throws {
        let (locked, unlock) = (DispatchSemaphore(value: 0), DispatchSemaphore(value: 0))
        let store = store
        // Threads of their own, since a busy machine may give a global
        // queue's work no thread at all.
        Thread {
            try? store.withLock {
                locked.signal()
                unlock.wait()
            }
        }.start()
        // Waited for on a thread too, so the main actor never blocks on it.
        await withCheckedContinuation { continuation in
            Thread {
                locked.wait()
                continuation.resume()
            }.start()
        }
        let coordinator = coordinator
        let claim = claim()
        let beginning = Task { try await coordinator.beginClaim(claim) }
        while !coordinator.isClaiming(deviceTab: deviceTab) { await Task.yield() }

        coordinator.tabForgotten(ownerTab)
        unlock.signal()

        await #expect(throws: CLIFailure("the claim's tab closed before the reservation started")) { try await beginning.value }
        await coordinator.settle()
        #expect(try registry().pending.isEmpty)
        #expect(recorder.closed == [deviceTab])
    }

    @Test func nothingHappensBeforeStart() async throws {
        let mine = DeviceLeaseOwner.tab(id: ownerTab, app: me)
        try save(DeviceRegistry(devices: ["emulator-5554": lease(.emulator, owner: mine, serial: "emulator-5554")]))
        let idle = DeviceLeaseCoordinator(store: store, leases: DeviceLeaseStore())

        idle.tabForgotten(ownerTab)
        await idle.settle()

        #expect(try registry().devices.count == 1)
    }
}

/// The app's side of simulator leases: a lease that appears for a tab already forgotten goes at
/// the next reap, and the app's pool never takes a grace override.
@MainActor
struct DeviceLeaseCoordinatorSimulatorTests {
    let me = "/me/cli.sock"
    let env = FakeSimulatorEnvironment()

    @Test func theReapReleasesASimulatorLeaseWrittenAfterItsTabWasForgotten() async throws {
        let store = try makeDeviceStore()
        let pool = SimulatorPool(store: store, environment: env, limits: DeviceLimits(), warn: { _ in }, log: { _ in })
        let coordinator = DeviceLeaseCoordinator(
            store: store, leases: DeviceLeaseStore(), effects: .init(isTabLive: { _ in false }), appSocket: me, simulators: pool
        )
        let (closed, open) = (UUID(), UUID())
        let first = env.add(1, state: "Booted")
        let second = env.add(2, state: "Booted")
        coordinator.tabForgotten(closed)
        await coordinator.settle()

        _ = try pool.acquire(claimant: DeviceClaimant(owner: .tab(id: closed, app: me)), ttl: 3600, udid: first, filter: .init())
        _ = try pool.acquire(claimant: DeviceClaimant(owner: .tab(id: open, app: me)), ttl: 3600, udid: second, filter: .init())
        coordinator.reapExpired()
        await coordinator.settle()

        #expect(try store.loadSimulators().leases.keys.sorted() == [second])
    }

    @Test func theLaunchSweepReleasesOnlyThisAppsStaleSimulatorLeases() async throws {
        let store = try makeDeviceStore()
        let pool = SimulatorPool(store: store, environment: env, limits: DeviceLimits(maxSimulators: 5), warn: { _ in }, log: { _ in })
        let live = UUID()
        let owners: [DeviceLeaseOwner] = [
            .tab(id: UUID(), app: me), .tab(id: live, app: me), .tab(id: UUID(), app: "/other/cli.sock"), .label("ci"),
        ]
        let udids = (1...4).map { env.add($0, state: "Booted") }
        for (owner, udid) in zip(owners, udids) {
            _ = try pool.acquire(claimant: DeviceClaimant(owner: owner), ttl: 3600, udid: udid, filter: .init())
        }
        let coordinator = coordinator(store: store)

        coordinator.sweepAtLaunch(liveTabIDs: [live])
        await coordinator.settle()

        #expect(try Set(store.loadSimulators().leases.keys) == Set(udids.dropFirst()))
    }

    func coordinator(
        store: DeviceRegistryStore,
        isTabLive: Bool = true,
        trackers: @escaping @Sendable (DeviceRegistryStore, String) -> [any BootTracker] = { _, _ in [] },
        bootLimits: DeviceLimits? = nil
    ) -> DeviceLeaseCoordinator {
        let pool = SimulatorPool(store: store, environment: env, limits: DeviceLimits(), warn: { _ in }, log: { _ in })
        return DeviceLeaseCoordinator(
            store: store, leases: DeviceLeaseStore(), effects: .init(isTabLive: { _ in isTabLive }), appSocket: me, simulators: pool,
            simulatorBootTrackers: trackers, bootLimits: bootLimits
        )
    }

    /// Starts a boot of `first` whose simctl boot waits on `gate`, then, once it is waiting, Change
    /// Device and a boot of `second` from the same tab. Returns both tasks once the second boot is
    /// queued behind the first.
    private func overlappingBoots(
        _ coordinator: DeviceLeaseCoordinator, tab: UUID, first: String, second: String, gate: DispatchSemaphore
    ) async -> (first: Task<Void, any Error>, second: Task<Void, any Error>) {
        let firstBootStarted = OSAllocatedUnfairLock(initialState: false)
        let env = env
        env.duringBoot = {
            guard env.booted.count == 1 else { return }
            firstBootStarted.withLock { $0 = true }
            gate.wait()
        }
        let firstBoot = Task { try await coordinator.bootSimulator(first, tabID: tab) }
        while !firstBootStarted.withLock({ $0 }) { await Task.yield() }
        coordinator.abandonSimulatorBoot(tabID: tab)
        let secondBoot = Task { try await coordinator.bootSimulator(second, tabID: tab) }
        while !coordinator.isBootingSimulator(tabID: tab) { await Task.yield() }
        return (firstBoot, secondBoot)
    }

    @Test func aTabsNextBootWaitsForItsLastToEndItsLease() async throws {
        let store = try makeDeviceStore()
        let coordinator = coordinator(store: store, bootLimits: DeviceLimits(maxSimulators: 1))
        let tab = UUID()
        let (first, second) = (env.add(1), env.add(2))
        let gate = DispatchSemaphore(value: 0)
        let boots = await overlappingBoots(coordinator, tab: tab, first: first, second: second, gate: gate)
        let atSecondBoot = OSAllocatedUnfairLock<(firstLeased: Bool, shutDown: [String])?>(initialState: nil)
        let env = env
        env.duringBoot = {
            let seen = ((try? store.loadSimulators().leases[first]) != nil, env.shutDown)
            atSecondBoot.withLock { $0 = seen }
        }
        gate.signal()
        try await boots.first.value
        try await boots.second.value

        #expect(atSecondBoot.withLock { $0?.firstLeased } == false)
        #expect(atSecondBoot.withLock { $0?.shutDown } == [first])
        #expect(env.booted == [first, second])
        #expect(try store.loadSimulators().leases.isEmpty)
        #expect(try store.loadBoots()[.simulator, second]?.shownUntil != nil)
    }

    @Test func bootingTheSameSimulatorAgainShowsItForTheNewerBoot() async throws {
        let store = try makeDeviceStore()
        let coordinator = coordinator(store: store)
        let tab = UUID()
        let udid = env.add(1)
        let gate = DispatchSemaphore(value: 0)
        let boots = await overlappingBoots(coordinator, tab: tab, first: udid, second: udid, gate: gate)
        gate.signal()
        try await boots.first.value
        try await boots.second.value

        #expect(env.booted == [udid])
        #expect(try store.loadSimulators().leases.isEmpty)
        let row = try store.loadBoots()[.simulator, udid]
        #expect(row?.shownUntil != nil)
        #expect(row?.idleSince == nil)
        #expect(!coordinator.isBootingSimulator(tabID: tab))
    }

    @Test func aQueuedBootEndedBeforeItRunsNeverStarts() async throws {
        let store = try makeDeviceStore()
        let coordinator = coordinator(store: store)
        let tab = UUID()
        let (first, second) = (env.add(1), env.add(2))
        let gate = DispatchSemaphore(value: 0)
        let boots = await overlappingBoots(coordinator, tab: tab, first: first, second: second, gate: gate)
        coordinator.abandonSimulatorBoot(tabID: tab)
        gate.signal()
        try await boots.first.value

        await #expect(throws: CancellationError.self) { try await boots.second.value }
        #expect(env.booted == [first])
        #expect(try store.loadSimulators().leases.isEmpty)
        #expect(try store.loadBoots()[.simulator, second] == nil)
    }

    @Test func aTabsBootHandsTheSimulatorToTheShownHoldSoAnAgentCanClaimIt() async throws {
        let store = try makeDeviceStore()
        let coordinator = coordinator(store: store)
        let udid = env.add(1)

        try await coordinator.bootSimulator(udid, tabID: UUID())

        #expect(env.booted == [udid])
        #expect(try store.loadSimulators().leases.isEmpty)
        #expect(try store.loadBoots()[.simulator, udid]?.shownUntil != nil)
        let pool = SimulatorPool(store: store, environment: env, limits: DeviceLimits(), warn: { _ in }, log: { _ in })
        let agent = try pool.acquire(claimant: DeviceClaimant(owner: .label("agent")), ttl: 3600, udid: udid, filter: .init())
        #expect(agent.lease.owner == .label("agent"))
    }

    @Test func aBootThatFinishesAfterChangeDeviceStartsTheGrace() async throws {
        let store = try makeDeviceStore()
        let coordinator = coordinator(store: store)
        let tab = UUID()
        let udid = env.add(1)
        env.duringBoot = {
            DispatchQueue.main.sync { MainActor.assumeIsolated { coordinator.abandonSimulatorBoot(tabID: tab) } }
        }
        try await coordinator.bootSimulator(udid, tabID: tab)

        #expect(try store.loadSimulators().leases.isEmpty)
        let row = try store.loadBoots()[.simulator, udid]
        #expect(row?.shownUntil == nil)
        #expect(row?.idleSince == env.clock)
    }

    @Test func cancellingABootEndsItsLeaseWithoutShowing() async throws {
        let store = try makeDeviceStore()
        let coordinator = coordinator(store: store)
        let udid = env.add(1)
        let boot = TaskBox()
        env.duringBoot = { boot.task?.cancel() }
        boot.task = Task { try await coordinator.bootSimulator(udid, tabID: UUID()) }
        try await boot.task?.value

        #expect(try store.loadSimulators().leases.isEmpty)
        #expect(try store.loadBoots()[.simulator, udid]?.shownUntil == nil)
    }

    @Test func aTabsBootPastTheSimulatorCapIsRefused() async throws {
        let store = try makeDeviceStore()
        let coordinator = coordinator(store: store)
        for index in 1...DeviceLimits.maxSimulatorsRange.upperBound { env.add(index, state: "Booted") }
        let udid = env.add(9)

        await #expect(throws: BootCapReached.self) { try await coordinator.bootSimulator(udid, tabID: UUID()) }
        #expect(env.booted.isEmpty)
        #expect(try store.loadSimulators().leases.isEmpty)
    }

    @Test func aTabsBootOfASimulatorAnotherOwnerLeasesIsRefused() async throws {
        let store = try makeDeviceStore()
        let coordinator = coordinator(store: store)
        let udid = env.add(1)
        let pool = SimulatorPool(store: store, environment: env, limits: DeviceLimits(), warn: { _ in }, log: { _ in })
        _ = try pool.acquire(claimant: DeviceClaimant(owner: .label("agent")), ttl: 3600, udid: udid, filter: .init())
        env.setState(udid, "Shutdown")

        await #expect(throws: SimulatorPoolError.self) { try await coordinator.bootSimulator(udid, tabID: UUID()) }
        #expect(try store.loadSimulators().leases[udid]?.owner == .label("agent"))
    }

    @Test func aTabsBootCountsTheOtherKindsAgainstTheTotalCap() async throws {
        let store = try makeDeviceStore()
        let coordinator = coordinator(store: store, trackers: { _, _ in [BusyEmulators(count: DeviceLimits.total.range.upperBound)] })
        let udid = env.add(1)

        await #expect(throws: BootCapReached.self) { try await coordinator.bootSimulator(udid, tabID: UUID()) }
        #expect(env.booted.isEmpty)
    }

    @Test func showingNearTheEndOfItsGraceKeepsASimulatorUp() async throws {
        let store = try makeDeviceStore()
        let coordinator = coordinator(store: store)
        let pool = SimulatorPool(store: store, environment: env, limits: DeviceLimits(), warn: { _ in }, log: { _ in })
        let udid = env.add(1)
        _ = try pool.acquire(claimant: DeviceClaimant(owner: .label("agent")), ttl: 3600, udid: udid, filter: .init())
        _ = try pool.release(udid, owner: .label("agent"), force: false)
        env.clock = env.clock.addingTimeInterval(DeviceLimits.defaultSimulatorGrace - 1)

        await coordinator.showSimulator(udid)
        env.clock = env.clock.addingTimeInterval(10)
        coordinator.reapExpired()
        await coordinator.settle()

        #expect(env.shutDown.isEmpty)
    }

    @Test func theLaunchSweepEndsABootLeaseACrashLeft() async throws {
        let store = try makeDeviceStore()
        let coordinator = coordinator(store: store)
        let (deviceTab, agentTab) = (UUID(), UUID())
        let (booting, claimed) = (env.add(1), env.add(2))
        let pool = SimulatorPool(store: store, environment: env, limits: DeviceLimits(), warn: { _ in }, log: { _ in })
        _ = try pool.acquire(claimant: DeviceClaimant(owner: .tab(id: deviceTab, app: me)), ttl: 600, udid: booting, filter: .init())
        _ = try pool.acquire(claimant: DeviceClaimant(owner: .tab(id: agentTab, app: me)), ttl: 3600, udid: claimed, filter: .init())

        coordinator.sweepAtLaunch(liveTabIDs: [deviceTab, agentTab], deviceTabIDs: [deviceTab])
        await coordinator.settle()

        #expect(try store.loadSimulators().leases.keys.sorted() == [claimed])
    }

    @Test func theAppsPoolIgnoresTheGraceOverride() {
        setenv(DeviceLimits.simulatorGraceEnvironmentKey, "5", 1)
        defer { unsetenv(DeviceLimits.simulatorGraceEnvironmentKey) }
        #expect(DeviceLeaseCoordinator.liveSimulatorPool().limits.simulatorGrace == DeviceLimits.defaultSimulatorGrace)
    }
}

/// The parts of the real simctl environment that run no simctl.
struct LiveSimulatorEnvironmentTests {
    @Test func tellsALiveProcessFromADeadOne() throws {
        let environment = LiveSimulatorEnvironment()
        #expect(environment.isProcessAlive(environment.processID))
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try child.run()
        child.waitUntilExit()
        #expect(!environment.isProcessAlive(child.processIdentifier))
    }

    @Test func isSendable() {
        let environment: any Sendable = LiveSimulatorEnvironment()
        #expect(environment is LiveSimulatorEnvironment)
    }
}

private final class TaskBox: @unchecked Sendable {
    var task: Task<Void, any Error>?
}

/// Emulators that are all in use, so a boot past the total cap can evict none of them.
private nonisolated final class BusyEmulators: BootTracker, @unchecked Sendable {
    let kind = DeviceBootKind.emulator
    let count: Int

    init(count: Int) { self.count = count }

    func readLive() {}
    func booted(boots: BootRegistry, now: Date) throws -> [BootedDevice] {
        (0..<count).map { BootedDevice(kind: .emulator, id: "emulator-\(5554 + 2 * $0)", inUse: true, bootedByPlume: false) }
    }
    func markShuttingDown(_ ids: [String], boots: inout BootRegistry, now: Date) throws {}
    func shutDown(_ ids: [String]) -> [String] { ids }
}
