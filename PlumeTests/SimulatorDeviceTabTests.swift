import AppKit
import Foundation
import os
import Testing

@testable import Plume

struct SimulatorTargetTests {
    @Test func simulatorTargetRoundTripsThroughItsPlatform() {
        let target = DeviceTarget.simulator(udid: "A1B2")
        #expect(target.platform == .iosSimulator)
        #expect(target.identifier == "A1B2")
        #expect(DeviceTarget(platform: target.platform, identifier: target.identifier) == target)
        #expect(DevicePlatform(rawValue: "iosSimulator") == .iosSimulator)
    }

    @Test func aTabWithoutAPlatformStillReadsAsAnEmulator() {
        #expect(DeviceTarget(platform: nil, identifier: "Pixel_8") == .emulator(avdID: "Pixel_8"))
    }

    @Test func aSimulatorIsNeitherPhysicalNorAnEmulator() {
        let simulator = DeviceTarget.simulator(udid: "A1B2")
        #expect(!simulator.isPhysical)
        #expect(!simulator.isEmulator)
        #expect(simulator.isSimulator)
        #expect(DeviceTarget.emulator(avdID: "P").isEmulator)
        #expect(DeviceTarget.physical(serial: "S").isPhysical)
        #expect(DeviceTarget.remote(reservationID: "R").isPhysical)
    }

    @MainActor
    @Test func aSimulatorTabIsNoEmulatorTab() {
        let tab = TaskTab(kind: .device, orderIndex: 0)
        tab.setDevice(.simulator(udid: "A1B2"), displayName: "iPhone 17")
        #expect(tab.devicePlatformRaw == "iosSimulator")
        #expect(tab.deviceTarget == .simulator(udid: "A1B2"))
        #expect(!tab.isEmulatorTab)
    }
}

struct DeviceKeyRouteTests {
    @Test func eachDeviceKindTakesItsOwnKeyPath() {
        #expect(DeviceKeyRoute(isPhysical: false, isSimulator: true) == .simulator)
        #expect(DeviceKeyRoute(isPhysical: true, isSimulator: false) == .android)
        #expect(DeviceKeyRoute(isPhysical: false, isSimulator: false) == .emulator)
    }
}

struct SimulatorPressedKeysTests {
    private let keyA: UInt16 = 0x00
    private let usageA: UInt32 = 0x04
    private let leftShift: UInt16 = 0x38

    @Test func aKeyGoesDownAndUpAsItsUsage() {
        var keys = SimulatorPressedKeys()
        #expect(keys.inputs(type: .keyDown, keyCode: keyA, modifierFlags: [], isRepeat: false) == [.simulatorKey(usage: usageA, phase: .down)])
        #expect(keys.holds(keyCode: keyA))
        #expect(keys.inputs(type: .keyUp, keyCode: keyA, modifierFlags: [], isRepeat: false) == [.simulatorKey(usage: usageA, phase: .up)])
        #expect(!keys.holds(keyCode: keyA))
    }

    @Test func aRepeatIsConsumedWithoutSendingAnything() {
        var keys = SimulatorPressedKeys()
        _ = keys.inputs(type: .keyDown, keyCode: keyA, modifierFlags: [], isRepeat: false)
        #expect(keys.inputs(type: .keyDown, keyCode: keyA, modifierFlags: [], isRepeat: true) == [])
    }

    @Test func commandChordsStayOnTheMac() {
        var keys = SimulatorPressedKeys()
        #expect(keys.inputs(type: .keyDown, keyCode: keyA, modifierFlags: .command, isRepeat: false) == nil)
        #expect(keys.inputs(type: .keyUp, keyCode: keyA, modifierFlags: .command, isRepeat: false) == nil)
        #expect(keys.inputs(type: .flagsChanged, keyCode: 0x37, modifierFlags: .command, isRepeat: false) == nil)
    }

    @Test func shiftIsARealModifierKey() {
        var keys = SimulatorPressedKeys()
        #expect(keys.inputs(type: .flagsChanged, keyCode: leftShift, modifierFlags: .shift, isRepeat: false)
            == [.simulatorKey(usage: SimulatorKeyboardUsage.leftShift, phase: .down)])
        #expect(keys.inputs(type: .flagsChanged, keyCode: leftShift, modifierFlags: [], isRepeat: false)
            == [.simulatorKey(usage: SimulatorKeyboardUsage.leftShift, phase: .up)])
    }

    /// `0x02` and `0x04` are AppKit's left and right Shift device bits.
    private func shift(left: Bool, right: Bool) -> NSEvent.ModifierFlags {
        guard left || right else { return [] }
        return NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.shift.rawValue | (left ? 0x02 : 0) | (right ? 0x04 : 0))
    }

    @Test func aShiftReleasedAfterFocusLeftSendsNothing() {
        var keys = SimulatorPressedKeys()
        _ = keys.inputs(type: .flagsChanged, keyCode: leftShift, modifierFlags: shift(left: true, right: false), isRepeat: false)
        _ = keys.releaseAll()
        #expect(keys.inputs(type: .flagsChanged, keyCode: leftShift, modifierFlags: [], isRepeat: false) == [])
        #expect(!keys.holds(keyCode: leftShift))
    }

    @Test func eachShiftSideFollowsItsOwnDeviceBit() {
        var keys = SimulatorPressedKeys()
        let rightShift: UInt16 = 0x3C
        _ = keys.inputs(type: .flagsChanged, keyCode: leftShift, modifierFlags: shift(left: true, right: false), isRepeat: false)
        #expect(keys.inputs(type: .flagsChanged, keyCode: rightShift, modifierFlags: shift(left: true, right: true), isRepeat: false)
            == [.simulatorKey(usage: 0xE5, phase: .down)])
        #expect(keys.inputs(type: .flagsChanged, keyCode: leftShift, modifierFlags: shift(left: false, right: true), isRepeat: false)
            == [.simulatorKey(usage: SimulatorKeyboardUsage.leftShift, phase: .up)])
        #expect(keys.holds(keyCode: rightShift))
    }

    @Test func capsLockFollowsTheMacRatherThanToggling() {
        var keys = SimulatorPressedKeys()
        let capsLock: UInt16 = 0x39
        #expect(keys.inputs(type: .flagsChanged, keyCode: capsLock, modifierFlags: .capsLock, isRepeat: false) == [.simulatorCapsLock(on: true)])
        #expect(keys.inputs(type: .flagsChanged, keyCode: capsLock, modifierFlags: [], isRepeat: false) == [.simulatorCapsLock(on: false)])
        #expect(!keys.holds(keyCode: capsLock))
        #expect(keys.releaseAll() == [])
    }

    @Test func releasingAllLiftsEveryHeldKey() {
        var keys = SimulatorPressedKeys()
        _ = keys.inputs(type: .flagsChanged, keyCode: leftShift, modifierFlags: .shift, isRepeat: false)
        _ = keys.inputs(type: .keyDown, keyCode: keyA, modifierFlags: .shift, isRepeat: false)
        #expect(keys.releaseAll() == [
            .simulatorKey(usage: usageA, phase: .up),
            .simulatorKey(usage: SimulatorKeyboardUsage.leftShift, phase: .up),
        ])
        #expect(keys.releaseAll() == [])
    }
}

struct SimulatorScrollDragTests {
    private let origin = CGPoint(x: 100, y: 200)

    @Test func aScrollBecomesADragThatStartsWhereThePointerIs() {
        var drag = SimulatorScrollDrag()
        #expect(drag.handle(phase: .began, momentumPhase: [], location: origin, deltaX: 0, deltaY: 0) == [])
        #expect(drag.handle(phase: .changed, momentumPhase: [], location: origin, deltaX: 0, deltaY: -30) == [
            .init(phase: .down, point: origin),
            .init(phase: .move, point: CGPoint(x: 100, y: 170)),
        ])
        #expect(drag.handle(phase: .changed, momentumPhase: [], location: origin, deltaX: 5, deltaY: -10) == [
            .init(phase: .move, point: CGPoint(x: 105, y: 160)),
        ])
        #expect(drag.handle(phase: .ended, momentumPhase: [], location: origin, deltaX: 0, deltaY: 0) == [
            .init(phase: .up, point: CGPoint(x: 105, y: 160)),
        ])
    }

    @Test func resettingMidDragLiftsTheFinger() {
        var drag = SimulatorScrollDrag()
        _ = drag.handle(phase: .began, momentumPhase: [], location: origin, deltaX: 0, deltaY: -10)
        #expect(drag.reset() == [.init(phase: .up, point: CGPoint(x: 100, y: 190))])
        #expect(drag.reset() == [])
    }

    @Test func fingersThatRestWithoutMovingNeverTap() {
        var drag = SimulatorScrollDrag()
        _ = drag.handle(phase: .began, momentumPhase: [], location: origin, deltaX: 0, deltaY: 0)
        #expect(drag.handle(phase: .ended, momentumPhase: [], location: origin, deltaX: 0, deltaY: 0) == [])
    }

    @Test func aScrollThatBeginsOutsideTheImageNeverTouches() {
        var drag = SimulatorScrollDrag()
        let outside: (CGPoint) -> Bool = { _ in false }
        #expect(drag.handle(phase: .began, momentumPhase: [], location: origin, deltaX: 0, deltaY: 0, isInsideImage: outside) == [])
        #expect(drag.handle(phase: .changed, momentumPhase: [], location: origin, deltaX: 0, deltaY: -30) == [])
        #expect(drag.handle(phase: .ended, momentumPhase: [], location: origin, deltaX: 0, deltaY: 0) == [])
        #expect(drag.handle(phase: .began, momentumPhase: [], location: origin, deltaX: 0, deltaY: -10, isInsideImage: outside) == [])
        #expect(drag.reset() == [])
    }

    @Test func resettingAnArmedDragDropsIt() {
        var drag = SimulatorScrollDrag()
        _ = drag.handle(phase: .began, momentumPhase: [], location: origin, deltaX: 0, deltaY: 0)
        #expect(drag.reset() == [])
        #expect(drag.handle(phase: .changed, momentumPhase: [], location: origin, deltaX: 0, deltaY: -30) == [])
    }

    @Test func momentumAndWheelNotchesAreIgnored() {
        var drag = SimulatorScrollDrag()
        #expect(drag.handle(phase: [], momentumPhase: .changed, location: origin, deltaX: 0, deltaY: -40) == [])
        #expect(drag.handle(phase: [], momentumPhase: [], location: origin, deltaX: 0, deltaY: -40) == [])
    }
}

struct SimulatorLetterboxClickTests {
    private let deviceSize = CGSize(width: 1206, height: 2622)

    @Test func aLetterboxClickMidScrollLiftsTheFingerWithoutTouching() {
        var drag = SimulatorScrollDrag()
        _ = drag.handle(phase: .began, momentumPhase: [], location: CGPoint(x: 100, y: 200), deltaX: 0, deltaY: 0)
        _ = drag.handle(phase: .changed, momentumPhase: [], location: CGPoint(x: 100, y: 200), deltaX: 0, deltaY: -30)
        let lift = drag.reset().map { DeviceInput.touch($0.phase, DevicePoint(point: $0.point, deviceSize: deviceSize)) }

        let inputs = DeviceSurfaceView.mouseDownInputs(liftingScroll: lift, at: nil)

        #expect(inputs == [.touch(.up, DevicePoint(point: CGPoint(x: 100, y: 170), deviceSize: deviceSize))])
    }

    @Test func aClickOnTheImageTouchesDownAfterTheLift() {
        let point = DevicePoint(point: CGPoint(x: 10, y: 20), deviceSize: deviceSize)
        let lift = [DeviceInput.touch(.up, DevicePoint(point: CGPoint(x: 5, y: 5), deviceSize: deviceSize))]
        #expect(DeviceSurfaceView.mouseDownInputs(liftingScroll: lift, at: point) == lift + [.touch(.down, point)])
    }
}

struct SimulatorPickerGroupTests {
    private func simulator(_ name: String, runtime: String = "iOS 27.0", state: String = "Shutdown") -> Simulator {
        Simulator(udid: name, name: name, runtime: runtime, state: state)
    }

    @Test func bootedComeFirstThenTheRestByForm() {
        let groups = SimulatorCatalog.pickerGroups([
            simulator("Apple Watch Ultra"),
            simulator("iPad Pro"),
            simulator("iPhone 17", runtime: "iOS 26.2"),
            simulator("iPhone 17"),
            simulator("iPad Air", state: "Booted"),
            simulator("iPhone 16e", state: "Booting"),
            simulator("Prototype"),
        ])
        #expect(groups.booted.map(\.name) == ["iPhone 16e", "iPad Air"])
        #expect(groups.available.map(\.form) == [.phone, .tablet, .watch, nil])
        #expect(groups.available[0].simulators.map(\.runtime) == ["iOS 27.0", "iOS 26.2"])
    }

    @Test func onlySimulatorsATabCanDriveAreListed() {
        let groups = SimulatorCatalog.pickerGroups([
            simulator("iPhone 17"),
            simulator("iPad Pro"),
            simulator("Apple Watch Ultra", runtime: "watchOS 26.2"),
            simulator("Apple TV 4K", runtime: "tvOS 26.0"),
            simulator("Apple Vision Pro", runtime: "xrOS 26.0", state: "Booted"),
        ])
        #expect(groups.booted.isEmpty)
        #expect(groups.available.flatMap(\.simulators).map(\.name) == ["iPhone 17", "iPad Pro", "Apple Watch Ultra"])
    }
}

@MainActor
struct SimulatorSessionTests {
    private let udid = "6C1D7F0E-0000-4000-8000-000000000001"

    private func session(
        listing: SimulatorCatalog.Listing,
        connection: FakeConnection = FakeConnection(),
        resolved: ResolvedDeviceBox = ResolvedDeviceBox()
    ) -> DeviceSession {
        DeviceSession(
            tabID: UUID(),
            target: .simulator(udid: udid),
            displayName: "iPhone 17",
            makeConnection: { device in
                resolved.device = device
                return connection
            },
            simulatorCatalog: { listing }
        )
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
    }

    @Test func aShutDownSimulatorOffersBootRatherThanAnError() async {
        let simulator = Simulator(udid: udid, name: "iPhone 17", runtime: "iOS 27.0", state: "Shutdown")
        let session = session(listing: .listed(developerDirectory: "/Xcode", simulators: [simulator]))
        session.start()
        await waitUntil { session.state == .notRunning }
        #expect(session.state == .notRunning)
        #expect(session.simulatorForm == .phone)
    }

    @Test func aBootedSimulatorConnectsWithItsDeveloperDirectory() async {
        let simulator = Simulator(udid: udid, name: "iPhone 17", runtime: "iOS 27.0", state: "Booted")
        let resolved = ResolvedDeviceBox()
        let session = session(listing: .listed(developerDirectory: "/Xcode", simulators: [simulator]), resolved: resolved)
        session.start()
        await waitUntil { session.state == .connected }
        #expect(session.state == .connected)
        guard case .simulator(let connectedUDID, let developerDirectory, let form) = resolved.device else {
            Issue.record("connected to \(String(describing: resolved.device))")
            return
        }
        #expect(connectedUDID == udid)
        #expect(developerDirectory == "/Xcode")
        #expect(form == .phone)
        #expect(!session.canShutDownEmulator)
    }

    @Test func itStartsTheWayTheDeviceIsHeldAndTurnsFromThere() async {
        let simulator = Simulator(udid: udid, name: "iPhone 17", runtime: "iOS 27.0", state: "Booted")
        let connection = FakeConnection()
        connection.connectResult = .success(DeviceConnectionInfo(deviceSize: CGSize(width: 1206, height: 2622), rotation: .landscape))
        let session = session(listing: .listed(developerDirectory: "/Xcode", simulators: [simulator]), connection: connection)
        session.start()
        await waitUntil { session.state == .connected }
        #expect(session.rotation == .landscape)
        #expect(session.rotatesBothWays)

        // No frame arrives between the two turns.
        session.rotate(clockwise: false)
        await waitUntil { session.rotation == .reversePortrait }
        session.rotate(clockwise: false)
        await waitUntil { connection.rotations.count == 2 }
        #expect(connection.rotations == [.reversePortrait, .reverseLandscape])
    }

    @Test(arguments: ["Apple Watch Series 11 (46mm)", "Something new"])
    func onlyAPhoneOrTabletRotates(name: String) async {
        let simulator = Simulator(udid: udid, name: name, runtime: "iOS 27.0", state: "Booted")
        let session = session(listing: .listed(developerDirectory: "/Xcode", simulators: [simulator]))
        session.start()
        await waitUntil { session.state == .connected }
        #expect(!session.rotatesBothWays)
    }

    @Test func aBootingSimulatorIsWaitedOnThenConnects() async {
        let states = ["Booting", "Booting", "Booted"]
        var reads = 0
        let session = DeviceSession(
            tabID: UUID(),
            target: .simulator(udid: udid),
            displayName: "iPhone 17",
            makeConnection: { _ in FakeConnection() },
            simulatorCatalog: { [udid] in
                defer { reads += 1 }
                let state = states[min(reads, states.count - 1)]
                return .listed(developerDirectory: "/Xcode", simulators: [Simulator(udid: udid, name: "iPhone 17", runtime: "iOS 27.0", state: state)])
            },
            simulatorBootSleep: { _ in await Task.yield() }
        )
        session.start()
        await waitUntil { session.state == .connected }
        #expect(session.state == .connected)
        #expect(reads == 3)
    }

    /// A session whose catalog reports `states` in turn, then the last one forever.
    private func session(states: [String], reads: ReadCounter, sleep: @escaping (Duration) async -> Void = { _ in await Task.yield() }) -> DeviceSession {
        DeviceSession(
            tabID: UUID(),
            target: .simulator(udid: udid),
            displayName: "iPhone 17",
            makeConnection: { _ in FakeConnection() },
            simulatorCatalog: { [udid] in
                defer { reads.count += 1 }
                let state = states[min(reads.count, states.count - 1)]
                return .listed(developerDirectory: "/Xcode", simulators: [Simulator(udid: udid, name: "iPhone 17", runtime: "iOS 27.0", state: state)])
            },
            simulatorBootSleep: sleep
        )
    }

    @Test func aSimulatorShuttingDownIsWaitedOnThenOffersBoot() async {
        let reads = ReadCounter()
        var seen: [DeviceSessionState] = []
        let session = session(states: ["Shutting Down", "Shutting Down", "Shutdown"], reads: reads)
        session.start()
        await waitUntil {
            if seen.last != session.state { seen.append(session.state) }
            return session.state == .notRunning
        }
        #expect(session.state == .notRunning)
        #expect(seen.contains(.shuttingDown))
        #expect(reads.count == 3)
    }

    @Test func aSimulatorThatNeverFinishesShuttingDownFails() async {
        let reads = ReadCounter()
        let session = session(states: ["Shutting Down"], reads: reads)
        session.start()
        await waitUntil { if case .failed = session.state { true } else { false } }
        #expect(session.state == .failed("The simulator did not finish shutting down within a minute."))
        #expect(reads.count == DeviceSession.simulatorShutdownPolls + 1)
    }

    @Test func closingTheTabStopsTheShutdownWait() async {
        let reads = ReadCounter()
        let gate = SleepGate()
        let session = session(states: ["Shutting Down"], reads: reads, sleep: { _ in await gate.wait() })
        session.start()
        await waitUntil { session.state == .shuttingDown }
        session.close()
        gate.open()
        for _ in 0..<100 { await Task.yield() }
        #expect(reads.count == 1)
        #expect(session.state == .shuttingDown)
    }

    @Test func changingDeviceStopsTheShutdownWait() async {
        let reads = ReadCounter()
        let gate = SleepGate()
        let session = session(states: ["Shutting Down", "Shutdown"], reads: reads, sleep: { _ in await gate.wait() })
        session.start()
        await waitUntil { session.state == .shuttingDown }
        session.changeDevice()
        gate.open()
        for _ in 0..<100 { await Task.yield() }
        #expect(session.state == .needsDevice)
    }

    @Test func showingASimulatorShuttingDownWaitsRatherThanBooting() async {
        let reads = ReadCounter()
        let session = session(states: ["Shutting Down", "Shutdown"], reads: reads)
        session.show(Simulator(udid: udid, name: "iPhone 17", runtime: "iOS 27.0", state: "Shutting Down"))
        await waitUntil { session.state == .notRunning }
        #expect(session.state == .notRunning)
        #expect(reads.count == 2)
    }

    /// A cold CoreSimulatorService lists no simulators at all for its first reads.
    @Test func anEmptyListIsReadAgainRatherThanFailing() async {
        let reads = ReadCounter()
        let session = DeviceSession(
            tabID: UUID(),
            target: .simulator(udid: udid),
            displayName: "iPhone 17",
            makeConnection: { _ in FakeConnection() },
            simulatorCatalog: { [udid] in
                defer { reads.count += 1 }
                let listed = reads.count < 2 ? [] : [Simulator(udid: udid, name: "iPhone 17", runtime: "iOS 27.0", state: "Booted")]
                return .listed(developerDirectory: "/Xcode", simulators: listed)
            },
            simulatorBootSleep: { _ in await Task.yield() }
        )
        session.start()
        await waitUntil { session.state == .connected }
        #expect(session.state == .connected)
        #expect(reads.count == 3)
    }

    @Test func showingASimulatorTheStaleListCalledShutDownConnectsToIt() async {
        let reads = ReadCounter()
        let session = session(states: ["Booted"], reads: reads)
        session.show(Simulator(udid: udid, name: "iPhone 17", runtime: "iOS 27.0", state: "Shutdown"))
        await waitUntil { session.state == .connected }
        #expect(session.state == .connected)
        #expect(reads.count == 1)
    }

    /// The test host never starts the lease coordinator, so the boot it reaches refuses.
    @Test func showingASimulatorTheStaleListCalledBootedBootsIt() async {
        let reads = ReadCounter()
        let session = session(states: ["Shutdown"], reads: reads)
        session.show(Simulator(udid: udid, name: "iPhone 17", runtime: "iOS 27.0", state: "Booted"))
        await waitUntil { if case .failed = session.state { true } else { false } }
        #expect(session.state == .failed("Plume's command-line server isn't running, so it can't boot a simulator within the device caps."))
        #expect(reads.count == 1)
    }

    @Test func seeingTheSimulatorDownResetsItsCapsLock() async {
        let capsLock = SimulatorGuestCapsLock()
        capsLock.withState(udid: udid, boot: nil) { $0 = true }
        let simulator = Simulator(udid: udid, name: "iPhone 17", runtime: "iOS 27.0", state: "Shutdown")
        let session = DeviceSession(
            tabID: UUID(),
            target: .simulator(udid: udid),
            displayName: "iPhone 17",
            makeConnection: { _ in FakeConnection() },
            simulatorCatalog: { .listed(developerDirectory: "/Xcode", simulators: [simulator]) },
            simulatorCapsLock: capsLock
        )
        session.start()
        await waitUntil { session.state == .notRunning }
        #expect(!capsLock.withState(udid: udid, boot: nil) { $0 })
    }

    @Test func bootOnASimulatorBootedMeanwhileShowsItInsteadOfBooting() async {
        let reads = ReadCounter()
        let session = session(states: ["Shutdown", "Booted"], reads: reads)
        session.start()
        await waitUntil { session.state == .notRunning }
        session.bootChosenDevice()
        await waitUntil { session.state == .connected }
        #expect(session.state == .connected)
        #expect(reads.count == 2)
    }

    /// A session whose catalog fails with "read N" for its first `failures` reads, then lists the
    /// simulator booted.
    private func session(failures: Int, reads: ReadCounter, sleep: @escaping (Duration) async -> Void = { _ in await Task.yield() }) -> DeviceSession {
        DeviceSession(
            tabID: UUID(),
            target: .simulator(udid: udid),
            displayName: "iPhone 17",
            makeConnection: { _ in FakeConnection() },
            simulatorCatalog: { [udid] in
                defer { reads.count += 1 }
                if reads.count < failures { return .failed("read \(reads.count)") }
                return .listed(developerDirectory: "/Xcode", simulators: [Simulator(udid: udid, name: "iPhone 17", runtime: "iOS 27.0", state: "Booted")])
            },
            simulatorBootSleep: sleep
        )
    }

    @Test func aFailedListingIsReadAgain() async {
        let reads = ReadCounter()
        let session = session(failures: DeviceSession.simulatorFailedReads - 1, reads: reads)
        session.start()
        await waitUntil { session.state == .connected }
        #expect(session.state == .connected)
        #expect(reads.count == DeviceSession.simulatorFailedReads)
    }

    @Test func aListingThatKeepsFailingShowsTheLastError() async {
        let reads = ReadCounter()
        let session = session(failures: .max, reads: reads)
        session.start()
        await waitUntil { if case .failed = session.state { true } else { false } }
        #expect(session.state == .failed("read \(DeviceSession.simulatorFailedReads - 1)"))
        #expect(reads.count == DeviceSession.simulatorFailedReads)
    }

    @Test func closingTheTabStopsRetryingAFailedListing() async {
        let reads = ReadCounter()
        let gate = SleepGate()
        let session = session(failures: .max, reads: reads, sleep: { _ in await gate.wait() })
        session.start()
        await waitUntil { reads.count == 1 }
        for _ in 0..<100 { await Task.yield() }
        session.close()
        gate.open()
        for _ in 0..<100 { await Task.yield() }
        #expect(reads.count == 1)
        #expect(session.state == .locating)
    }

    @Test func aSinkAddedBeforeTheConnectionFinishesIsToldItConnected() async {
        let simulator = Simulator(udid: udid, name: "iPhone 17", runtime: "iOS 27.0", state: "Booted")
        let session = session(listing: .listed(developerDirectory: "/Xcode", simulators: [simulator]))
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        session.addSink(sink)
        session.start()
        await waitUntil { session.state == .connected }
        #expect(sink.connects == 1)
    }

    private func capsLockSyncs(_ connection: FakeConnection) -> Int {
        connection.inputs.filter { if case .simulatorCapsLock = $0 { true } else { false } }.count
    }

    /// Caps Lock may change in another app while the surface keeps focus, and the connection may
    /// finish after the surface took focus; both sync the guest again, but only while focused.
    @Test func aFocusedSurfaceSyncsCapsLockOnConnectAndWhenItsWindowBecomesKey() async {
        let simulator = Simulator(udid: udid, name: "iPhone 17", runtime: "iOS 27.0", state: "Booted")
        let connection = FakeConnection()
        let session = session(listing: .listed(developerDirectory: "/Xcode", simulators: [simulator]), connection: connection)
        session.start()
        await waitUntil { session.state == .connected }

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        let surface = DeviceSurfaceView(frame: NSRect(x: 0, y: 0, width: 200, height: 400))
        window.contentView?.addSubview(surface)
        surface.session = session
        defer { surface.detach() }

        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        surface.deviceDidConnect()
        #expect(capsLockSyncs(connection) == 0)

        window.makeFirstResponder(surface)
        #expect(capsLockSyncs(connection) == 1)
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        #expect(capsLockSyncs(connection) == 2)
        surface.deviceDidConnect()
        #expect(capsLockSyncs(connection) == 3)
    }

    @Test func aMissingSimulatorOrXcodeFails() async {
        let other = Simulator(udid: "other", name: "iPhone 17", runtime: "iOS 27.0", state: "Booted")
        let missing = DeviceSession(
            tabID: UUID(),
            target: .simulator(udid: udid),
            displayName: "iPhone 17",
            makeConnection: { _ in FakeConnection() },
            simulatorCatalog: { .listed(developerDirectory: "/Xcode", simulators: [other]) },
            simulatorBootSleep: { _ in await Task.yield() }
        )
        missing.start()
        await waitUntil { if case .failed = missing.state { true } else { false } }
        guard case .failed = missing.state else { Issue.record("state \(missing.state)"); return }

        let noXcode = session(listing: .unavailable)
        noXcode.start()
        await waitUntil { if case .failed = noXcode.state { true } else { false } }
        guard case .failed = noXcode.state else { Issue.record("state \(noXcode.state)"); return }
    }
}

@MainActor
private final class ReadCounter {
    var count = 0
}

/// Holds every waiter until `open()`.
@MainActor
private final class SleepGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

@MainActor
final class ResolvedDeviceBox {
    var device: ResolvedDevice?
}

struct ShowDeviceWireTests {
    @Test func aSimulatorShowRoundTrips() throws {
        let request = CLIRequest.ShowDevice(tabID: UUID(), kind: .simulator, displayName: "iPhone 17", udid: "A1B2")
        let decoded = try JSONDecoder().decode(CLIRequest.ShowDevice.self, from: JSONEncoder().encode(request))
        #expect(decoded == request)
    }

    @Test func anOlderClientsShowStillDecodes() throws {
        let json = #"{"tabID":"6C1D7F0E-0000-4000-8000-000000000001","kind":"emulator","avdID":"Pixel_8"}"#
        let decoded = try JSONDecoder().decode(CLIRequest.ShowDevice.self, from: Data(json.utf8))
        #expect(decoded.kind == .emulator)
        #expect(decoded.udid == nil)
    }
}

/// The guest keeps its Caps Lock across HID clients (measured on iOS 27.0), so every client of
/// one simulator reads and writes a single state.
struct SimulatorGuestCapsLockTests {
    @Test func aNewClientSeesTheStateAnEarlierOneLeft() {
        let capsLock = SimulatorGuestCapsLock()
        capsLock.withState(udid: "a1b2", boot: nil) { $0 = true }
        #expect(capsLock.withState(udid: "A1B2", boot: nil) { $0 })
        #expect(!capsLock.withState(udid: "C3D4", boot: nil) { $0 })
    }

    @Test func aNewBootDropsTheState() {
        let capsLock = SimulatorGuestCapsLock()
        let first = Date(timeIntervalSince1970: 1_000), second = Date(timeIntervalSince1970: 2_000)
        capsLock.withState(udid: "A1B2", boot: first) { $0 = true }
        #expect(capsLock.withState(udid: "A1B2", boot: first) { $0 })
        #expect(capsLock.withState(udid: "A1B2", boot: nil) { $0 })
        #expect(!capsLock.withState(udid: "A1B2", boot: second) { $0 })
    }

    @Test func aResetTurnsItOff() {
        let capsLock = SimulatorGuestCapsLock()
        capsLock.withState(udid: "A1B2", boot: nil) { $0 = true }
        capsLock.reset(udid: "A1B2")
        #expect(!capsLock.withState(udid: "A1B2", boot: nil) { $0 })
    }

    @Test func aResetInsideAHeldStateDoesNotDeadlock() {
        let capsLock = SimulatorGuestCapsLock()
        capsLock.withState(udid: "A1B2", boot: nil) { isOn in
            isOn = true
            capsLock.reset(udid: "A1B2")
        }
        #expect(!capsLock.withState(udid: "A1B2", boot: nil) { $0 })
    }

    @Test func toggleOperationsNeverInterleave() async {
        let capsLock = SimulatorGuestCapsLock()
        let running = OSAllocatedUnfairLock(initialState: (now: 0, most: 0))
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<200 {
                group.addTask {
                    capsLock.withState(udid: "A1B2", boot: nil) { isOn in
                        running.withLock { $0 = ($0.now + 1, max($0.most, $0.now + 1)) }
                        usleep(50)
                        isOn.toggle()
                        running.withLock { $0.now -= 1 }
                    }
                }
            }
        }
        #expect(running.withLock { $0.most } == 1)
    }
}
