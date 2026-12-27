import AppKit
import EmulatorControl
import IOKit
import IOSurface
import os
import Testing
import XPC

@testable import Plume

struct DeviceRotationTests {
    @Test func aWideDeviceIsNamedForWhatItsScreenShows() {
        let wide = CGSize(width: 2560, height: 1600)
        for rotation in DeviceRotation.allCases {
            let shown = rotation.oriented(wide)
            #expect(rotation.orientationName(naturalSize: wide).hasSuffix("landscape") == (shown.width > shown.height))
            #expect(rotation.orientationName(naturalSize: CGSize(width: 1080, height: 2400)) == rotation.orientationName)
            #expect(rotation.orientationName(naturalSize: nil) == rotation.orientationName)
        }
        #expect(DeviceRotation.portrait.orientationName(naturalSize: wide) == "landscape")
        #expect(DeviceRotation.reverseLandscape.orientationName(naturalSize: wide) == "portrait")
        #expect(Set(DeviceRotation.allCases.map { $0.orientationName(naturalSize: wide) }).count == 4)
    }

    @Test func fourTurnsEitherWayVisitEveryOrientation() {
        #expect(DeviceRotation.portrait.rotated(clockwise: false) == .landscape)
        #expect(DeviceRotation.portrait.rotated(clockwise: true) == .reverseLandscape)
        for clockwise in [true, false] {
            let turns = sequence(first: DeviceRotation.portrait) { $0.rotated(clockwise: clockwise) }.prefix(5)
            #expect(Set(turns.map(\.orientationName)).count == 4)
            #expect(turns.map { $0 }.last == .portrait)
        }
    }

    @Test func onlyAQuarterTurnSwapsTheSides() {
        let phone = CGSize(width: 1206, height: 2622)
        let turned = CGSize(width: 2622, height: 1206)
        #expect(DeviceRotation.portrait.oriented(phone) == phone)
        #expect(DeviceRotation.reversePortrait.oriented(phone) == phone)
        #expect(DeviceRotation.landscape.oriented(phone) == turned)
        #expect(DeviceRotation.reverseLandscape.oriented(phone) == turned)
    }

    @Test func deviceOrientationsRoundTrip() {
        for rotation in DeviceRotation.allCases {
            #expect(DeviceRotation(deviceOrientation: UInt64(rotation.deviceOrientation)) == rotation)
        }
        for unknownOrFlat: UInt64 in [0, 5, 6, 99] {
            #expect(DeviceRotation(deviceOrientation: unknownOrFlat) == nil)
        }
    }

    /// UIKit's `UIInterfaceOrientation.landscapeLeft` is `UIDeviceOrientation.landscapeRight`.
    @Test func interfaceLandscapesAreNamedTheOtherWayRound() {
        #expect(DeviceRotation(interfaceOrientation: 1) == .portrait)
        #expect(DeviceRotation(interfaceOrientation: 2) == .reversePortrait)
        #expect(DeviceRotation(interfaceOrientation: 3) == DeviceRotation(deviceOrientation: 4))
        #expect(DeviceRotation(interfaceOrientation: 4) == DeviceRotation(deviceOrientation: 3))
        #expect(DeviceRotation(interfaceOrientation: 0) == nil)
    }

    /// The Home swipe must start at the natural edge its Indigo edge value names.
    @Test func theInterfaceBottomMatchesItsTouchEdge() {
        for (rotation, edge, start) in [
            (DeviceRotation.portrait, SimulatorTouchEdge.bottom, CGPoint(x: 0.5, y: 1)),
            (.landscape, .left, CGPoint(x: 0, y: 0.5)),
            (.reversePortrait, .top, CGPoint(x: 0.5, y: 0)),
            (.reverseLandscape, .right, CGPoint(x: 1, y: 0.5)),
        ] {
            #expect(SimulatorTouchEdge(bottomOf: rotation) == edge)
            #expect(DeviceCoordinateMapper.naturalPoint(for: CGPoint(x: 0.5, y: 1), rotation: rotation) == start)
        }
        #expect([SimulatorTouchEdge.none, .top, .left, .bottom, .right].map(\.rawValue) == [0, 1, 2, 3, 4])
    }

    @Test func theOrientationMessageCarriesTheDeviceOrientation() {
        let body = SimulatorOrientationMessage.body(.reverseLandscape)
        func word(_ offset: Int) -> UInt32 { body.withUnsafeBytes { $0.load(fromByteOffset: offset, as: UInt32.self) } }
        #expect(body.count == 108)
        #expect(word(0x18) == 0x20032)
        #expect(word(0x48) == 4)
        #expect(word(0x4C) == 4)
    }
}

/// An iPhone Duo's screens, as its `capabilities.plist` lists them.
struct SimulatorFoldableScreenTests {
    private let cover = SimulatorSurfaceSize(width: 1398, height: 2034)
    private let inner = SimulatorSurfaceSize(width: 2007, height: 2853)
    private var duo: [SimulatorScreen] { [SimulatorScreen(size: cover), SimulatorScreen(size: inner, nativeOrientation: 270)] }

    @Test func theSmallerScreenIsTheFoldedOne() {
        #expect(duo.isFoldable)
        #expect(duo.isFolded(showing: cover) == true)
        #expect(duo.isFolded(showing: inner) == false)
    }

    @Test func theInnerScreenIsMountedAQuarterTurnFromTheCover() {
        #expect(duo.mounting(ofSize: cover) == .portrait)
        #expect(duo.mounting(ofSize: inner) == .reverseLandscape)
    }

    /// An iPad lists 270 for its only screen and still draws upright.
    @Test func aDeviceWithOneScreenNeitherFoldsNorHasAMounting() {
        let pad = [SimulatorScreen(size: inner, nativeOrientation: 270)]
        #expect(!pad.isFoldable)
        #expect(pad.isFolded(showing: inner) == nil)
        #expect(pad.mounting(ofSize: inner) == nil)
    }

    @Test func turnsAddUpAndUndo() {
        #expect(DeviceRotation.landscape.turned(by: .landscape) == .reversePortrait)
        #expect(DeviceRotation.landscape.turned(by: .reverseLandscape) == .portrait)
        for rotation in DeviceRotation.allCases {
            #expect(rotation.turned(by: .portrait) == rotation)
            #expect(rotation.turned(by: rotation.inverse) == .portrait)
        }
    }

    /// The Duo reports a landscape interface on its inner screen however it is held.
    @Test func aFoldableTurnsByItsMountingAndNotItsInterface() {
        var orientation = SimulatorDisplayOrientation()
        orientation.mounting = .reverseLandscape
        orientation.update(interface: .landscape)
        #expect(orientation.rotation == .reverseLandscape)
        orientation.update(physical: .landscape)
        #expect(orientation.rotation == .portrait)
        orientation.mounting = .portrait
        #expect(orientation.rotation == .landscape)
    }

    @Test func aFrameTellsTheFoldAndTheWayTheDeviceIsHeld() throws {
        let surface = try #require(IOSurfaceCreate([
            kIOSurfaceWidth: 60, kIOSurfaceHeight: 80, kIOSurfaceBytesPerElement: 4, kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA,
        ] as CFDictionary))
        for (isFolded, posture) in [(true, DevicePosture.closed), (false, .open), (nil, nil)] as [(Bool?, DevicePosture?)] {
            let frame = SimulatorFrame(
                surface: surface, pixelSize: CGSize(width: 60, height: 80), rotation: .portrait, interfaceRotation: .landscape,
                mounting: .reverseLandscape, isFolded: isFolded)
            #expect(frame.heldRotation == .landscape)
            #expect(try #require(SimulatorDeviceConnection.deviceFrame(frame, cache: .init())).posture == posture)
        }
    }

    @Test func aBlackScreenIsDarkUntilSomethingDraws() throws {
        let surface = try #require(IOSurfaceCreate([
            kIOSurfaceWidth: 64, kIOSurfaceHeight: 64, kIOSurfaceBytesPerElement: 4, kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA,
        ] as CFDictionary))
        func fill(_ bytes: [UInt8]) {
            IOSurfaceLock(surface, [], nil)
            defer { IOSurfaceUnlock(surface, [], nil) }
            let base = IOSurfaceGetBaseAddress(surface).assumingMemoryBound(to: UInt8.self)
            for offset in 0..<IOSurfaceGetAllocSize(surface) { base[offset] = bytes[offset % 4] }
        }
        fill([0, 0, 0, 255])
        #expect(!SimulatorSurfaceLight.isLit(surface))
        fill([0, 40, 0, 255])
        #expect(SimulatorSurfaceLight.isLit(surface))
    }
}

struct SimulatorHingeTests {
    @Test func aFoldSwingsInSmallStepsToTheEnd() {
        let folding = SimulatorHinge.swing(from: SimulatorHinge.open, to: SimulatorHinge.closed)
        let unfolding = SimulatorHinge.swing(from: SimulatorHinge.closed, to: SimulatorHinge.open)
        #expect(folding.first == SimulatorHinge.open)
        #expect(unfolding.first == SimulatorHinge.closed)
        #expect(folding.last == SimulatorHinge.closed)
        #expect(unfolding.last == SimulatorHinge.open)
        #expect(folding == folding.sorted(by: >))
        #expect(unfolding == unfolding.sorted())
        #expect(zip(unfolding, unfolding.dropFirst()).allSatisfy { $1 - $0 < 10 })
        #expect(SimulatorHinge.swing(from: 72, to: 60) == [72, 66, 60])
        #expect(SimulatorHinge.swing(from: 0, to: 0) == [0])
    }

    @Test func aSwingStartsAtTheLastAngleTheGuestTook() {
        for isLit in [true, false] {
            #expect(SimulatorHinge.start(last: nil, showsFolded: true, isLit: isLit) == 0)
            #expect(SimulatorHinge.start(last: nil, showsFolded: false, isLit: isLit) == 180)
            #expect(SimulatorHinge.start(last: 120, showsFolded: false, isLit: isLit) == 120)
        }
        #expect(SimulatorHinge.start(last: 0, showsFolded: false, isLit: false) == 0)
    }

    @Test func aLitScreenOverrulesAnAngleAtTheOtherEnd() {
        #expect(SimulatorHinge.start(last: 0, showsFolded: false, isLit: true) == 180)
        #expect(SimulatorHinge.start(last: 180, showsFolded: true, isLit: true) == 0)
    }

    @Test func onlyALitOldScreenFailsAFold() {
        #expect(SimulatorFoldOutcome.after(swapped: { true }, isLit: { Issue.record("asked"); return true }) == .folded)
        #expect(SimulatorFoldOutcome.after(swapped: { false }, isLit: { false }) == .assumed)
        #expect(SimulatorFoldOutcome.after(swapped: { false }, isLit: { true }) == .stuck)
    }

    @Test func theHingeMessageIsDeviceHubsSliderEvent() throws {
        let message = try SimulatorHingeMessage.make(degrees: 90)
        #expect(xpc_dictionary_get_string(message, "featureIdentifier").map { String(cString: $0) } == SimulatorGuestService.vendorDefined.rawValue)
        #expect(xpc_dictionary_get_string(message, "messageType").map { String(cString: $0) } == "IndigoVendorDefinedEvent")
        let payload = try #require(xpc_dictionary_get_value(message, "payload"))
        #expect(xpc_dictionary_get_uint64(payload, "usagePage") == 0xFF61)
        #expect(xpc_dictionary_get_uint64(payload, "usage") == 0x5B)
        var length = 0
        let bytes = try #require(xpc_dictionary_get_data(payload, "data", &length))
        let event = IOCFUnserializeWithSize(bytes, length, kCFAllocatorDefault, 0, nil) as? [String: Any]
        #expect(event?["source"] as? String == "hinge-slider-control")
        #expect(event?["type"] as? String == "range")
        #expect(event?["value"] as? Double == 90)
    }
}

struct EmulatorTurnTests {
    /// Reads the next of `angles` each time, then keeps the last.
    private actor Emulator {
        private(set) var target: EmulatorRotation?
        private var angles: [Float]
        private(set) var reads = 0
        init(_ angles: [Float]) { self.angles = angles }
        func turn(to rotation: EmulatorRotation) { target = rotation }
        func read() -> Float {
            reads += 1
            return angles.count > 1 ? angles.removeFirst() : angles[0]
        }
    }

    @Test func aTurnReturnsOnlyOnceTheEmulatorIsThere() async throws {
        // 80 already rounds to landscape.
        let emulator = Emulator([0, 40, 80, 90])
        try await EmulatorTurn.run(to: .landscape, timeLimit: .seconds(120), set: { await emulator.turn(to: $0) }, zDegrees: { await emulator.read() })
        #expect(await emulator.target == .landscape)
        #expect(await emulator.reads == 4)
    }

    @Test func anEmulatorThatNeverTurnsFails() async {
        let emulator = Emulator([0])
        await #expect(throws: DeviceConnectionError.self) {
            try await EmulatorTurn.run(
                to: .landscape, timeLimit: .milliseconds(60), set: { await emulator.turn(to: $0) }, zDegrees: { await emulator.read() })
        }
    }

    @Test func anUnansweredCallSaysSo() async throws {
        struct RPCFailure: Error, CustomStringConvertible { let description = "unavailable" }
        await #expect(performing: { try await EmulatorTurn.answer { throw RPCFailure() } }, throws: {
            $0.localizedDescription == "The emulator didn't answer: unavailable"
        })
        await #expect(performing: { try await EmulatorTurn.answer { throw DeviceConnectionError(message: "stuck") } }, throws: {
            $0.localizedDescription == "stuck"
        })
        await #expect(throws: CancellationError.self) { try await EmulatorTurn.answer { throw CancellationError() } }
    }

    @Test(arguments: [(EmulatorRotation.reverseLandscape, Float(270)), (.reversePortrait, -180), (.portrait, 359.9)])
    func theSameAngleCountsHoweverItIsWritten(rotation: EmulatorRotation, degrees: Float) async throws {
        try await EmulatorTurn.run(to: rotation, timeLimit: .zero, set: { _ in }, zDegrees: { degrees })
    }

    @Test func anglesReadAsTheNearestQuarterTurn() {
        for (degrees, rotation) in [
            (Float(0), EmulatorRotation.portrait), (44, .portrait), (46, .landscape), (90, .landscape), (180, .reversePortrait),
            (-180, .reversePortrait), (-90, .reverseLandscape), (270, .reverseLandscape), (450, .landscape), (.nan, .portrait),
        ] {
            #expect(EmulatorRotation(zDegrees: degrees) == rotation, "\(degrees)")
        }
    }
}

struct SimulatorFrameRotationTests {
    @Test func aQuarterTurnSwapsTheFramesSidesButNotTheTouchSpace() throws {
        let natural = CGSize(width: 60, height: 120)
        let surface = try #require(IOSurfaceCreate([
            kIOSurfaceWidth: 60, kIOSurfaceHeight: 120, kIOSurfaceBytesPerElement: 4, kIOSurfacePixelFormat: kCVPixelFormatType_32BGRA,
        ] as CFDictionary))
        for (rotation, size) in [(DeviceRotation.portrait, natural), (.landscape, CGSize(width: 120, height: 60))] {
            let frame = SimulatorFrame(surface: surface, pixelSize: natural, rotation: rotation, interfaceRotation: .portrait)
            let shown = try #require(SimulatorDeviceConnection.deviceFrame(frame, cache: .init()))
            #expect(shown.pixelSize == size)
            #expect(shown.deviceSize == natural)
            #expect(shown.rotation == rotation)
            #expect(shown.contentsRotation == rotation)
        }
    }

    @Test func theDeviceCountsFromTheInterfaceUntilItIsFirstTurned() {
        var orientation = SimulatorDisplayOrientation()
        orientation.update(interface: .landscape)
        #expect(orientation.rotation == .landscape)
        orientation.update(physical: .portrait)
        #expect(orientation.rotation == .portrait)
    }

    /// Home swipes from the interface's edge, so a late turn of the interface alone must count.
    @Test func anInterfaceThatTurnsAfterTheDeviceIsAChange() {
        var orientation = SimulatorDisplayOrientation(physical: .portrait)
        let deviceTurned = orientation.update(physical: .landscape, interface: .portrait)
        #expect(deviceTurned)
        let interfaceTurned = orientation.update(physical: .landscape, interface: .landscape)
        #expect(interfaceTurned)
        #expect(orientation.interface == .landscape)
        let again = orientation.update(physical: .landscape, interface: .landscape)
        #expect(!again)
    }

    @Test func anUnreadableOrientationKeepsTheLast() {
        var orientation = SimulatorDisplayOrientation(physical: .landscape)
        orientation.update(interface: .landscape)
        let unread = orientation.update(physical: nil, interface: nil)
        #expect(!unread)
        #expect(orientation.rotation == .landscape)
        #expect(orientation.interface == .landscape)
    }
}

struct SimulatorTurnQueueTests {
    @Test func turnsRunInOrderAndSkipTheReplacedOne() async throws {
        let queued = OSAllocatedUnfairLock(initialState: 0)
        let turns = SimulatorTurnQueue(didQueue: { queued.withLock { $0 += 1 } })
        func waitUntilQueued(_ count: Int) async throws {
            while queued.withLock({ $0 }) < count { try await Task.sleep(for: .milliseconds(1)) }
        }
        let ran = OSAllocatedUnfairLock(initialState: [Int]())
        let gate = DispatchSemaphore(value: 0)
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let first = Task {
            try await turns.run {
                start.finish()
                gate.wait()
                ran.withLock { $0.append(1) }
            }
        }
        for await _ in started {}
        let second = Task { try await turns.run { ran.withLock { $0.append(2) } } }
        try await waitUntilQueued(2)
        second.cancel()
        let third = Task { try await turns.run { ran.withLock { $0.append(3) } } }
        try await waitUntilQueued(3)
        // Time for a queue that ran turns side by side to start one.
        try await Task.sleep(for: .milliseconds(100))
        #expect(ran.withLock { $0 }.isEmpty)
        gate.signal()

        try await first.value
        try await third.value
        await #expect(throws: CancellationError.self) { try await second.value }
        #expect(ran.withLock { $0 } == [1, 3])
    }
}

/// Draws a frame whose natural corners are red, green, blue and yellow, clockwise from the top left,
/// and reads the corners the view shows.
@MainActor
struct DeviceSurfaceRotationTests {
    private static let corners = [(1, 0, 0), (0, 1, 0), (0, 0, 1), (1, 1, 0)].map {
        NSColor(srgbRed: $0.0, green: $0.1, blue: $0.2, alpha: 1)
    }

    @Test(arguments: [
        (DeviceRotation.portrait, [0, 1, 2, 3]),
        (.landscape, [1, 2, 3, 0]),
        (.reversePortrait, [2, 3, 0, 1]),
        (.reverseLandscape, [3, 0, 1, 2]),
    ])
    func aTurnedFrameShowsItsCornersTurned(rotation: DeviceRotation, expected: [Int]) throws {
        let natural = CGSize(width: 60, height: 120)
        let view = DeviceSurfaceView(frame: CGRect(origin: .zero, size: rotation.oriented(natural)))
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.present(DeviceFrame(
            contents: .image(try Self.image(natural)), pixelSize: rotation.oriented(natural), rotation: rotation,
            deviceSize: natural, contentsRotation: rotation
        ))
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)

        let (width, height) = (bitmap.pixelsWide, bitmap.pixelsHigh)
        let points = [(5, 5), (width - 6, 5), (width - 6, height - 6), (5, height - 6)]
        let shown = points.map { point in bitmap.colorAt(x: point.0, y: point.1).flatMap(Self.corner) }
        #expect(shown == expected)
    }

    private static func corner(_ color: NSColor) -> Int? {
        func channels(_ color: NSColor) -> [Bool]? {
            color.usingColorSpace(.sRGB).map { [$0.redComponent, $0.greenComponent, $0.blueComponent].map { $0 > 0.6 } }
        }
        return corners.firstIndex { channels($0) == channels(color) }
    }

    private static func image(_ size: CGSize) throws -> CGImage {
        let context = try #require(CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let half = CGSize(width: size.width / 2, height: size.height / 2)
        // Core Graphics puts the origin at the bottom left.
        for (color, origin) in zip(corners, [CGPoint(x: 0, y: half.height), CGPoint(x: half.width, y: half.height), CGPoint(x: half.width, y: 0), .zero]) {
            context.setFillColor(color.cgColor)
            context.fill(CGRect(origin: origin, size: half))
        }
        return try #require(context.makeImage())
    }
}

struct SimulatorDigitizerTests {
    @Test(arguments: [(SimulatorTouchPhase.down, UInt64(0)), (.move, 1), (.up, 2)])
    func aTouchNamesItsScreen(phase: SimulatorTouchPhase, eventType: UInt64) throws {
        let message = SimulatorDigitizerMessage.make(phase, at: CGPoint(x: 0.25, y: 0.5), edge: .bottom, display: 3)
        #expect(xpc_dictionary_get_string(message, "featureIdentifier").map { String(cString: $0) } == SimulatorGuestService.digitizer.rawValue)
        #expect(xpc_dictionary_get_string(message, "messageType").map { String(cString: $0) } == "IndigoDigitizerEvent")
        let payload = try #require(xpc_dictionary_get_value(message, "payload"))
        #expect(xpc_dictionary_get_uint64(payload, "eventType") == eventType)
        #expect(xpc_dictionary_get_uint64(payload, "edge") == 3)
        #expect(xpc_dictionary_get_uint64(payload, "target") == 3)
        let point = try #require(xpc_dictionary_get_value(payload, "pointOne"))
        #expect(xpc_dictionary_get_double(point, "x") == 0.25)
        #expect(xpc_dictionary_get_double(point, "y") == 0.5)
    }

    @Test func aTouchEndsOnThePathItBeganOn() {
        var current = SimulatorInputPath.indigo
        var paths = SimulatorGesturePaths()
        #expect(paths.path(for: .down) { current } == .indigo)
        current = .guestDaemon
        #expect(paths.path(for: .move) { current } == .indigo)
        #expect(paths.path(for: .up) { current } == .indigo)
        #expect(paths.path(for: .down) { current } == .guestDaemon)
        current = .indigo
        #expect(paths.path(for: .up) { current } == .guestDaemon)
    }

    @Test func eachKeyEndsOnThePathItBeganOn() {
        var current = SimulatorInputPath.indigo
        var paths = SimulatorGesturePaths()
        let (shift, letter) = (UInt32(0xE1), UInt32(0x04))
        #expect(paths.path(forKey: shift, .down) { current } == .indigo)
        current = .guestDaemon
        #expect(paths.path(forKey: letter, .down) { current } == .guestDaemon)
        #expect(paths.path(forKey: shift, .up) { current } == .indigo)
        #expect(paths.path(forKey: letter, .up) { current } == .guestDaemon)
        #expect(paths.path(forKey: shift, .up) { current } == .guestDaemon)
    }

    @Test func aTouchKeepsItsPaceAfterWaitingForTheGuest() {
        func time(_ milliseconds: UInt64) -> DispatchTime { DispatchTime(uptimeNanoseconds: milliseconds * 1_000_000) }
        var pace = SimulatorTouchPace()
        pace.began(asked: time(1000), sent: time(1300))
        #expect(pace.due(asked: time(1016)) == time(1316))
        #expect(pace.due(asked: time(1100)) == time(1400))
        pace.began(asked: time(2000), sent: time(2000))
        #expect(pace.due(asked: time(2080)) == time(2080))
    }
}

struct SimulatorButtonTests {
    @Test(arguments: [(SimulatorButton.power, UInt64(0x30)), (.volumeUp, 0xE9), (.volumeDown, 0xEA)])
    func aButtonNamesItsUsage(button: SimulatorButton, usage: UInt64) throws {
        for (phase, state) in [(SimulatorKeyPhase.down, UInt64(1)), (.up, 2)] {
            let message = SimulatorUsageMessage.make(button.usage, phase)
            #expect(xpc_dictionary_get_string(message, "messageType").map { String(cString: $0) } == "IndigoButtonEvent")
            let payload = try #require(xpc_dictionary_get_value(message, "payload"))
            #expect(xpc_dictionary_get_uint64(payload, "usagePage") == 0x0C)
            #expect(xpc_dictionary_get_uint64(payload, "usageCode") == usage)
            #expect(xpc_dictionary_get_uint64(payload, "state") == state)
        }
    }
}
