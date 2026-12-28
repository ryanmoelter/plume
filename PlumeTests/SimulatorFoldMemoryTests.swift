import AppKit
import IOSurface
import Synchronization
import Testing
import XPC

@testable import Plume

/// Covers what Plume keeps about a foldable between streams and folds, and folding one at a time.
struct SimulatorFoldMemoryTests {
    private let udid = "6C1D7F0E-0000-4000-8000-000000000001"
    private let boot = Date(timeIntervalSince1970: 1)

    @Test func theLastScreenOutlivesAStreamButNotABoot() {
        let folds = SimulatorFoldMemory()
        #expect(folds.isFolded(udid: udid, boot: boot) == nil)
        folds.record(false, udid: udid, boot: boot)
        #expect(folds.isFolded(udid: udid.lowercased(), boot: boot) == false)
        #expect(folds.isFolded(udid: udid, boot: boot + 1) == nil)
        #expect(folds.isFolded(udid: udid, boot: nil) == nil)
    }

    @Test func theLastHingeAngleOutlivesAFoldButNotABoot() {
        let folds = SimulatorFoldMemory()
        folds.recordHinge(72, udid: udid, boot: boot)
        #expect(folds.hinge(udid: udid.lowercased(), boot: boot) == 72)
        #expect(folds.hinge(udid: udid, boot: boot + 1) == nil)
        #expect(folds.isFolded(udid: udid, boot: boot) == nil)
        folds.recordHinge(0, udid: udid, boot: nil)
        #expect(folds.hinge(udid: udid, boot: boot) == 72)
    }

    @Test func anOutsideFoldForgetsAPartialAngle() {
        let folds = SimulatorFoldMemory()
        folds.record(false, udid: udid, boot: boot)
        folds.whileSwinging(udid: udid) { folds.recordHinge(120, udid: udid, boot: boot) }
        folds.record(false, udid: udid, boot: boot)
        #expect(folds.hinge(udid: udid, boot: boot) == 120)
        folds.record(true, udid: udid, boot: boot)
        #expect(folds.hinge(udid: udid, boot: boot) == nil)
    }

    @Test func plumesOwnSwingKeepsItsAngleAsTheScreensSwap() {
        let folds = SimulatorFoldMemory()
        folds.record(false, udid: udid, boot: boot)
        folds.whileSwinging(udid: udid) {
            folds.recordHinge(60, udid: udid, boot: boot)
            folds.record(true, udid: udid, boot: boot)
        }
        #expect(folds.hinge(udid: udid, boot: boot) == 60)
    }

    @Test func foldsOfOneSimulatorNeverOverlap() async {
        let folds = SimulatorFoldMemory()
        let running = Mutex(0)
        let most = Mutex(0)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<4 {
                group.addTask { @concurrent in
                    folds.oneFoldAtATime(udid: udid) {
                        let now = running.withLock { $0 += 1; return $0 }
                        most.withLock { $0 = max($0, now) }
                        usleep(5_000)
                        running.withLock { $0 -= 1 }
                    }
                }
            }
        }
        #expect(most.withLock { $0 } == 1)
    }

    @Test func aFoldOfAnotherSimulatorDoesntWait() {
        let folds = SimulatorFoldMemory()
        let entered = folds.oneFoldAtATime(udid: udid) { folds.oneFoldAtATime(udid: "other") { true } }
        #expect(entered)
    }

    @Test func aStreamHearsOfASwingUntilItEnds() throws {
        let folds = SimulatorFoldMemory()
        let heard = Mutex<[Bool]>([])
        var observation: SimulatorSwingObservation? = folds.observeSwings(udid: udid) { isSwinging in
            heard.withLock { $0.append(isSwinging) }
        }
        #expect(observation != nil)
        folds.whileSwinging(udid: "other") {}
        #expect(throws: CancellationError.self) { try folds.whileSwinging(udid: udid) { throw CancellationError() } }
        #expect(heard.withLock { $0 } == [true, false])
        observation = nil
        folds.whileSwinging(udid: udid) {}
        #expect(heard.withLock { $0 }.count == 2)
    }

    @Test func aStillKeepsItsPictureWhenTheScreenGoesDark() throws {
        let surface = try #require(IOSurfaceCreate([
            kIOSurfaceWidth: 40, kIOSurfaceHeight: 60, kIOSurfaceBytesPerElement: 4,
            kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA,
        ] as [CFString: Any] as CFDictionary))
        func fill(_ byte: Int32) {
            IOSurfaceLock(surface, [], nil)
            memset(IOSurfaceGetBaseAddress(surface), byte, IOSurfaceGetAllocSize(surface))
            IOSurfaceUnlock(surface, [], nil)
        }
        fill(200)
        let still = try #require(simulatorCopy(of: surface))
        fill(0)
        #expect(!SimulatorSurfaceLight.isLit(surface))
        #expect(SimulatorSurfaceLight.isLit(still))
        #expect(IOSurfaceGetWidth(still) == 40 && IOSurfaceGetHeight(still) == 60)
    }
}

/// Covers who releases a guest service's port. A port of this process stands in for the guest's.
struct SimulatorGuestConnectionTests {
    @Test func aConnectionConsumesOnlyTheRightItIsGiven() async throws {
        let task = mach_task_self_
        var port = mach_port_t(MACH_PORT_NULL)
        try #require(mach_port_allocate(task, MACH_PORT_RIGHT_RECEIVE, &port) == KERN_SUCCESS)
        try #require(mach_port_insert_right(task, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS)
        // Released rights would otherwise reach zero and hide a second release.
        let spare: mach_port_delta_t = 100
        try #require(mach_port_mod_refs(task, port, MACH_PORT_RIGHT_SEND, spare) == KERN_SUCCESS)
        defer {
            mach_port_mod_refs(task, port, MACH_PORT_RIGHT_SEND, -mach_port_delta_t(Self.sendRights(port)))
            mach_port_mod_refs(task, port, MACH_PORT_RIGHT_RECEIVE, -1)
        }
        let before = Self.sendRights(port)

        for _ in 0..<50 {
            try #require(mach_port_mod_refs(task, port, MACH_PORT_RIGHT_SEND, 1) == KERN_SUCCESS)
            let connection = try #require(try simulatorConnection(consuming: port))
            #expect(Self.sendRights(port) > before)
            xpc_connection_cancel(connection)
        }

        // libxpc tears a cancelled connection down on its own queue.
        for _ in 0..<500 where Self.sendRights(port) != before { try await Task.sleep(for: .milliseconds(10)) }
        #expect(Self.sendRights(port) == before)
    }

    /// A service that drops each message unanswered, as `dtuhidd` does.
    @Test func aMessageCountsAsTakenOnceTheServiceReadsIt() async {
        let service = xpc_connection_create(nil, nil)
        xpc_connection_set_event_handler(service) { peer in
            guard xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            xpc_connection_set_event_handler(peer) { _ in }
            usleep(50_000)
            xpc_connection_activate(peer)
        }
        xpc_connection_activate(service)
        let connection = xpc_connection_create_from_endpoint(xpc_endpoint_create(service))
        xpc_connection_set_event_handler(connection) { _ in }
        xpc_connection_activate(connection)
        #expect(await Self.isTaken(on: connection))
        #expect(await Self.isTaken(on: connection))

        xpc_connection_cancel(connection)
        #expect(await !Self.isTaken(on: connection))
        xpc_connection_cancel(service)
    }

    private static func isTaken(on connection: xpc_connection_t) async -> Bool {
        await withCheckedContinuation { continuation in
            simulatorSend(xpc_dictionary_create(nil, nil, 0), on: connection) { continuation.resume(returning: $0) }
        }
    }

    private static func sendRights(_ port: mach_port_t) -> mach_port_urefs_t {
        var count: mach_port_urefs_t = 0
        mach_port_get_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, &count)
        return count
    }
}

/// Covers the switch between a foldable's screens during a fold.
@MainActor
struct DeviceSurfaceFoldTests {
    private let size = CGSize(width: 40, height: 40)

    @Test func theScreenFoldedAwayFadesOut() throws {
        #expect(try layersAfterAFold(from: (.closed, isStill: true), to: .open) == 2)
    }

    @Test func reducedMotionSwitchesAtOnce() throws {
        #expect(try layersAfterAFold(from: (.closed, isStill: true), to: .open, reducesMotion: true) == 1)
    }

    @Test func onlyAFoldPlumeRunsFades() throws {
        #expect(try layersAfterAFold(from: (.closed, isStill: false), to: .open) == 1)
        #expect(try layersAfterAFold(from: (.closed, isStill: true), to: .closed) == 1)
    }

    private func layersAfterAFold(
        from old: (DevicePosture, isStill: Bool), to new: DevicePosture, reducesMotion: Bool = false
    ) throws -> Int {
        let view = DeviceSurfaceView(frame: CGRect(origin: .zero, size: size))
        view.reducesMotion = { reducesMotion }
        view.present(try frame(old.0, isStill: old.isStill))
        view.present(try frame(new, isStill: false))
        return view.layer?.sublayers?.count ?? 0
    }

    private func frame(_ posture: DevicePosture, isStill: Bool) throws -> DeviceFrame {
        let context = try #require(CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return DeviceFrame(
            contents: .image(try #require(context.makeImage())), pixelSize: size, rotation: .portrait, deviceSize: size,
            posture: posture, isStill: isStill)
    }
}
