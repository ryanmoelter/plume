import AppKit
import SwiftUI
import Testing

@testable import Plume

nonisolated final class FakeConnection: DeviceConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private var _frameRequests: [CGSize] = []
    private var _continuations: [AsyncThrowingStream<DeviceFrame, Error>.Continuation] = []
    private var _inputs: [DeviceInput] = []
    private var _presses: [(DeviceButton, DeviceKeyPhase)] = []
    private var _pastes: [String] = []
    private var _rotations: [DeviceRotation] = []
    var onRotate: (@Sendable (DeviceRotation) async throws -> Void)?
    private var _shutDownCount = 0
    private var _autoRotate: Bool? = true
    private var _closeCount = 0
    private var _connectCount = 0
    private var _terminateCount = 0
    private var _cancelledStreams = 0
    var connectResult: Result<DeviceConnectionInfo, Error> = .success(
        DeviceConnectionInfo(deviceSize: CGSize(width: 1080, height: 2400))
    )

    var frameRequests: [CGSize] { lock.withLock { _frameRequests } }
    var inputs: [DeviceInput] { lock.withLock { _inputs } }
    var presses: [(DeviceButton, DeviceKeyPhase)] { lock.withLock { _presses } }
    var pastes: [String] { lock.withLock { _pastes } }
    var rotations: [DeviceRotation] { lock.withLock { _rotations } }
    var shutDownCount: Int { lock.withLock { _shutDownCount } }
    var closeCount: Int { lock.withLock { _closeCount } }
    var connectCount: Int { lock.withLock { _connectCount } }
    var terminateCount: Int { lock.withLock { _terminateCount } }
    var cancelledStreams: Int { lock.withLock { _cancelledStreams } }

    func connect() async throws -> DeviceConnectionInfo {
        lock.withLock { _connectCount += 1 }
        return try connectResult.get()
    }

    func frames(maxPixelSize: CGSize) -> AsyncThrowingStream<DeviceFrame, Error> {
        let (stream, continuation) = AsyncThrowingStream<DeviceFrame, Error>.makeStream()
        continuation.onTermination = { [weak self] termination in
            guard case .cancelled = termination, let self else { return }
            self.lock.withLock { self._cancelledStreams += 1 }
        }
        lock.withLock {
            _frameRequests.append(maxPixelSize)
            _continuations.append(continuation)
        }
        return stream
    }

    func send(_ input: DeviceInput) { lock.withLock { _inputs.append(input) } }
    func press(_ button: DeviceButton, phase: DeviceKeyPhase) { lock.withLock { _presses.append((button, phase)) } }
    func paste(text: String) { lock.withLock { _pastes.append(text) } }
    func rotate(to rotation: DeviceRotation) async throws {
        lock.withLock { _rotations.append(rotation) }
        try await onRotate?(rotation)
    }
    func autoRotate() async -> Bool? { lock.withLock { _autoRotate } }
    func setAutoRotate(_ enabled: Bool) async -> Bool {
        lock.withLock { _autoRotate = enabled }
        return true
    }
    func shutDown() async throws { lock.withLock { _shutDownCount += 1 } }
    func close() async { lock.withLock { _closeCount += 1 } }
    func terminate() { lock.withLock { _terminateCount += 1 } }

    func push(_ frame: DeviceFrame) {
        let continuation = lock.withLock { _continuations.last }
        continuation?.yield(frame)
    }

    func finishFrames() { lock.withLock { _continuations.last }?.finish() }

    func failFrames(_ error: Error) { lock.withLock { _continuations.last }?.finish(throwing: error) }
}

@MainActor
final class FakeSink: DeviceFrameSink {
    var requestedPixelSize: CGSize
    private(set) var presented: [DeviceFrame] = []
    private(set) var connects = 0
    init(size: CGSize) { requestedPixelSize = size }
    func present(_ frame: DeviceFrame) { presented.append(frame) }
    func deviceDidConnect() { connects += 1 }
}

/// Stands in for the idle-stop clock: every sleep waits until the test fires it. A cancelled sleep
/// leaves `pending` at once, so a test waiting for the next sleep never counts a stale one.
@MainActor
final class ManualSleeper {
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    var pending: Int { waiters.count }

    func sleep(_ duration: Duration) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume() } else { waiters[id] = continuation }
            }
        } onCancel: {
            // The session cancels its idle stop from the main actor.
            MainActor.assumeIsolated { self.waiters.removeValue(forKey: id)?.resume() }
        }
    }

    func fire() {
        let waiters = waiters
        self.waiters = [:]
        waiters.values.forEach { $0.resume() }
    }
}

nonisolated final class ListingBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _listing: ADBListing
    private var _listCount = 0
    init(_ listing: ADBListing) { _listing = listing }
    var listCount: Int { lock.withLock { _listCount } }
    func list() -> ADBListing {
        lock.withLock {
            _listCount += 1
            return _listing
        }
    }
    var listing: ADBListing {
        get { lock.withLock { _listing } }
        set { lock.withLock { _listing = newValue } }
    }
}

private struct StreamError: LocalizedError {
    var errorDescription: String? { "stream broke" }
}

@MainActor
private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
    for _ in 0..<10_000 {
        if condition() { return }
        await Task.yield()
    }
    Issue.record("Timed out waiting for a condition", sourceLocation: sourceLocation)
}

/// SwiftUI renders between run loop turns, which yielding alone may not reach.
@MainActor
private func waitUntilRendered(_ condition: () -> Bool) async {
    let deadline = ContinuousClock.now + .seconds(30)
    while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
}

private func makeImage() -> CGImage {
    let context = CGContext(
        data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    return context.makeImage()!
}

private func makeFrame(rotation: DeviceRotation = .portrait, deviceSize: CGSize? = nil) -> DeviceFrame {
    DeviceFrame(contents: .image(makeImage()), pixelSize: CGSize(width: 1, height: 1), rotation: rotation, deviceSize: deviceSize)
}

private func makeRunning(avdID: String = "Pixel_8", name: String = "Pixel 8") -> RunningEmulator {
    RunningEmulator(
        pid: 1, avdID: avdID, avdName: name, avdDirectory: nil, grpcPort: 8554, grpcToken: "t",
        adbPort: nil, serialPort: nil, version: nil, fileURL: URL(fileURLWithPath: "pid_1.ini")
    )
}

private let adbURL = URL(fileURLWithPath: "/sdk/platform-tools/adb")
private let pixel = PhysicalDevice(serial: "S1", state: .ready, model: "Pixel_9")

@MainActor
private struct Harness {
    let session: DeviceSession
    let fake: FakeConnection
    let adb: ListingBox
    let physicalDiscovery: PhysicalDeviceDiscovery
    let sleeper = ManualSleeper()
    let turnFailureSleeper = ManualSleeper()

    init(
        target: DeviceTarget? = .emulator(avdID: "Pixel_8"),
        devices: [PhysicalDevice] = [],
        fake: FakeConnection = FakeConnection(),
        turnFailureSleep: ((Duration) async -> Void)? = nil
    ) {
        self.fake = fake
        let adb = ListingBox(ADBListing(adbURL: adbURL, devices: devices))
        self.adb = adb
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("emulator-session-\(UUID().uuidString)", isDirectory: true)
        let sleeper = sleeper
        let turnFailureSleeper = turnFailureSleeper
        let physicalDiscovery = PhysicalDeviceDiscovery { adb.list() }
        self.physicalDiscovery = physicalDiscovery
        session = DeviceSession(
            tabID: UUID(), target: target, displayName: target?.identifier,
            discovery: EmulatorDiscovery(directories: [directory]),
            physicalDiscovery: physicalDiscovery,
            makeConnection: { _ in fake },
            idleSleep: { await sleeper.sleep($0) },
            turnFailureSleep: turnFailureSleep ?? { await turnFailureSleeper.sleep($0) }
        )
    }

    func connected() async {
        session.attach(makeRunning())
        await waitUntil { session.state == .connected }
    }

    func failATurn(_ message: String = "stuck") async {
        fake.onRotate = { _ in throw DeviceConnectionError(message: message) }
        session.rotate(clockwise: false)
        await waitUntil { session.turnFailure?.message == message && turnFailureSleeper.pending == 1 }
    }

    /// Lists adb first, as the picker does before offering the device.
    func connectedPhysically() async {
        adb.listing.devices = [pixel]
        await physicalDiscovery.refresh()
        session.attach(pixel)
        await waitUntil { session.state == .connected }
    }
}

/// Covers the session's state machine, sink-driven streaming, input gating and teardown against a fake connection.
@MainActor
struct DeviceSessionTests {
    private func view(showing session: DeviceSession) -> (DeviceSurfaceView, NSWindow) {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 100, height: 100), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = DeviceSurfaceView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        window.contentView?.addSubview(view)
        view.session = session
        view.present(makeFrame(deviceSize: CGSize(width: 100, height: 100)))
        return (view, window)
    }

    /// A view in a window, showing a connected device, with the mouse dragged over it and still down.
    private func viewBeingDragged(over harness: Harness) async throws -> (DeviceSurfaceView, NSWindow) {
        await harness.connected()
        let (view, window) = view(showing: harness.session)
        for (type, y) in [(NSEvent.EventType.leftMouseDown, 50.0), (.leftMouseDragged, 25)] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: 50, y: y), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseDragged(with: event) }
        }
        return (view, window)
    }

    @Test(arguments: [true, false])
    func aViewThatGoesAwayMidDragLiftsTheTouchWhereItIs(detaches: Bool) async throws {
        let harness = Harness()
        let (view, window) = try await viewBeingDragged(over: harness)
        defer { window.close() }
        if detaches { view.detach() } else { view.removeFromSuperview() }
        let phases = harness.fake.inputs.compactMap { if case .touch(let phase, let point) = $0 { (phase, point) } else { nil } }
        #expect(phases.map(\.0) == [.down, .move, .up])
        #expect(phases.last?.1 == phases.dropLast().last?.1)
        #expect(phases.first?.1 != phases.last?.1)
        view.detach()
        #expect(harness.fake.inputs.count == 3)
    }

    @Test func aViewThatLeavesItsWindowMidScrollLiftsTheFinger() async throws {
        let fake = FakeConnection()
        let simulator = Simulator(udid: "S", name: "iPhone", runtime: "iOS 27.2", state: "Booted")
        let session = DeviceSession(
            tabID: UUID(), target: .simulator(udid: "S"), displayName: "iPhone", makeConnection: { _ in fake },
            simulatorCatalog: { .listed(developerDirectory: "/Xcode", simulators: [simulator]) })
        session.start()
        await waitUntil { session.state == .connected }
        let (view, window) = view(showing: session)
        defer { window.close() }
        for event in SyntheticScroll.trackpad(dx: 0, dy: -20, steps: 1).dropLast() {
            view.scrollWheel(with: try SyntheticScroll.nsEvent(event, at: CGPoint(x: 50, y: 50), in: window, timestamp: 0))
        }
        view.removeFromSuperview()
        let phases = fake.inputs.compactMap { if case .touch(let phase, _) = $0 { phase } else { nil } }
        #expect(phases == [.down, .move, .up])
    }

    @Test func newSessionWithoutAvdNeedsDevice() {
        #expect(Harness(target: nil).session.state == .needsDevice)
    }

    @Test func startWithUnrunningAvdEndsNotRunning() async {
        let h = Harness()
        #expect(h.session.state == .locating)
        h.session.start()
        await waitUntil { h.session.state == .notRunning }
        #expect(h.session.state == .notRunning)
    }

    @Test func attachConnectsAndReportsDevice() async {
        let h = Harness(target: nil)
        var reported: [(DeviceTarget?, String?)] = []
        h.session.onDeviceChange = { reported.append(($0, $1)) }
        h.session.attach(makeRunning())
        #expect(h.session.state == .connecting)
        await waitUntil { h.session.state == .connected }
        #expect(h.session.state == .connected)
        #expect(h.session.deviceSize == CGSize(width: 1080, height: 2400))
        #expect(reported.count == 1)
        #expect(reported.first?.0 == .emulator(avdID: "Pixel_8"))
        #expect(reported.first?.1 == "Pixel 8")
    }

    @Test func streamFollowsSinkLifecycle() async {
        let h = Harness()
        await h.connected()
        #expect(h.fake.frameRequests.isEmpty)
        #expect(!h.session.isStreaming)

        let empty = FakeSink(size: .zero)
        h.session.addSink(empty)
        #expect(h.fake.frameRequests.isEmpty)
        #expect(!h.session.isStreaming)
        h.session.removeSink(empty)

        let sink = FakeSink(size: CGSize(width: 400, height: 800))
        h.session.addSink(sink)
        #expect(h.fake.frameRequests == [CGSize(width: 400, height: 800)])
        #expect(h.session.isStreaming)

        h.session.removeSink(sink)
        #expect(!h.session.isStreaming)
    }

    @Test func framesReachEverySinkAndUpdateRotation() async {
        let h = Harness()
        await h.connected()
        let a = FakeSink(size: CGSize(width: 100, height: 200))
        let b = FakeSink(size: CGSize(width: 50, height: 100))
        h.session.addSink(a)
        h.session.addSink(b)
        #expect(h.session.rotation == .portrait)

        h.fake.push(makeFrame(rotation: .landscape))
        await waitUntil { a.presented.count == 1 && b.presented.count == 1 }
        #expect(a.presented.count == 1)
        #expect(b.presented.count == 1)
        #expect(h.session.rotation == .landscape)
    }

    @Test func reconnectingKeepsAnEmulatorsRotation() async {
        let h = Harness()
        await h.connected()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        h.fake.push(makeFrame(rotation: .landscape))
        await waitUntil { h.session.rotation == .landscape }

        h.session.attach(makeRunning())
        await waitUntil { h.fake.connectCount == 2 && h.session.state == .connected }
        #expect(h.fake.connectCount == 2)
        #expect(h.session.rotation == .landscape)
    }

    @Test func connectingAPhysicalDeviceResetsRotation() async {
        let h = Harness()
        await h.connected()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        h.fake.push(makeFrame(rotation: .landscape))
        await waitUntil { h.session.rotation == .landscape }

        await h.connectedPhysically()
        await waitUntil { h.fake.connectCount == 2 && h.session.state == .connected }
        #expect(h.fake.connectCount == 2)
        #expect(h.session.rotation == .portrait)
    }

    @Test func sinkSizeChangeRestartsOnlyWhenLargestRequestMoves() async {
        let h = Harness()
        await h.connected()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        #expect(h.fake.frameRequests.count == 1)

        h.session.sinkSizeChanged()
        #expect(h.fake.frameRequests.count == 1)

        sink.requestedPixelSize = CGSize(width: 300, height: 600)
        h.session.sinkSizeChanged()
        #expect(h.fake.frameRequests == [CGSize(width: 100, height: 200), CGSize(width: 300, height: 600)])
    }

    @Test func failingStreamDisconnects() async {
        let h = Harness()
        await h.connected()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        h.fake.failFrames(StreamError())
        await waitUntil { h.session.state != .connected }
        #expect(h.session.state == .disconnected("stream broke"))
        await waitUntil { h.fake.closeCount == 1 }
        #expect(h.fake.closeCount == 1)
        #expect(!h.session.isStreaming)
    }

    @Test func finishingStreamDisconnects() async {
        let h = Harness()
        await h.connected()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        h.fake.finishFrames()
        await waitUntil { h.session.state != .connected }
        guard case .disconnected = h.session.state else {
            Issue.record("expected .disconnected, got \(h.session.state)")
            return
        }
        await waitUntil { h.fake.closeCount == 1 }
        #expect(h.fake.closeCount == 1)
    }

    @Test func closeClosesConnectionWithoutShuttingDown() async {
        let h = Harness()
        await h.connected()
        h.session.close()
        await waitUntil { h.fake.closeCount == 1 }
        #expect(h.fake.closeCount == 1)
        #expect(h.fake.shutDownCount == 0)
    }

    @Test func closeStartsReleasingTheConnectionBeforeReturning() async {
        let h = Harness(target: nil)
        await h.connectedPhysically()
        h.session.close()
        #expect(h.fake.terminateCount == 1)
    }

    @Test func shutDownEmulatorShutsDownAndLeavesNotRunning() async {
        let h = Harness()
        await h.connected()
        h.session.shutDownEmulator()
        #expect(h.session.state == .notRunning)
        await waitUntil { h.fake.shutDownCount == 1 && h.fake.closeCount == 1 }
        #expect(h.fake.shutDownCount == 1)
        #expect(h.fake.closeCount == 1)
        #expect(h.session.state == .notRunning)
    }

    @Test func inputIsDroppedUnlessConnected() async {
        let h = Harness()
        let wheel = DeviceInput.scroll(at: nil, dx: 0, dy: 1)
        h.session.send(wheel)
        h.session.press(.home)
        #expect(h.fake.inputs.isEmpty)
        #expect(h.fake.presses.isEmpty)

        h.session.attach(makeRunning())
        h.session.send(wheel)
        #expect(h.fake.inputs.isEmpty)

        await waitUntil { h.session.state == .connected }
        h.session.send(wheel)
        #expect(h.fake.inputs == [wheel])
    }

    @Test func pasteReachesTheConnectionOnlyWhileConnectedAndNonEmpty() async {
        let h = Harness()
        h.session.paste(text: "early")
        #expect(h.fake.pastes.isEmpty)

        await h.connected()
        h.session.paste(text: "")
        h.session.paste(text: "hello\nworld")
        #expect(h.fake.pastes == ["hello\nworld"])
    }

    @Test func pressSendsDownThenUp() async {
        let h = Harness()
        await h.connected()
        h.session.press(.home)
        #expect(h.fake.presses.map(\.0) == [.home, .home])
        #expect(h.fake.presses.map(\.1) == [.down, .up])
    }

    @Test func changeDeviceReturnsToPicker() async {
        let h = Harness()
        await h.connected()
        var reported: [(DeviceTarget?, String?)] = []
        h.session.onDeviceChange = { reported.append(($0, $1)) }
        h.session.changeDevice()
        #expect(h.session.state == .needsDevice)
        #expect(h.session.target == nil)
        #expect(reported.count == 1)
        #expect(reported.first?.0 == nil)
        #expect(reported.first?.1 == nil)
        await waitUntil { h.fake.closeCount == 1 }
        #expect(h.fake.closeCount == 1)
    }

    @Test func rotateAsksForAdjacentOrientation() async {
        let h = Harness()
        await h.connected()
        h.session.rotate(clockwise: true)
        await waitUntil { h.fake.rotations.count == 1 }
        #expect(h.fake.rotations == [.reverseLandscape])

        h.session.rotate(clockwise: false)
        await waitUntil { h.fake.rotations.count == 2 }
        #expect(h.fake.rotations.last == .portrait)
    }

    @Test func aTurnLeavesOutTheMountingOfTheFrameItWasCountedFrom() async {
        let h = Harness()
        await h.connected()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        var frame = makeFrame(rotation: .landscape)
        frame.mounting = .landscape
        await waitUntil { h.fake.push(frame); return h.session.rotation == .landscape }
        #expect(h.session.rotation == .landscape)

        h.session.rotate(clockwise: true)
        await waitUntil { h.fake.rotations.count == 1 }
        #expect(h.fake.rotations == [.reverseLandscape])
    }

    @Test func aClickDuringATurnTurnsOnFromIt() async {
        let h = Harness()
        await h.connected()
        h.fake.onRotate = { if $0 == .landscape { try await Task.sleep(for: .neverInATest) } }
        h.session.rotate(clockwise: false)
        await waitUntil { h.fake.rotations.count == 1 }
        h.session.rotate(clockwise: false)
        await waitUntil { h.session.rotation == .reversePortrait }
        #expect(h.fake.rotations == [.landscape, .reversePortrait])
    }

    @Test func aReconnectForgetsAPendingTurn() async {
        let h = Harness()
        await h.connected()
        // A connection torn down mid-turn may never answer it.
        let (stuck, release) = AsyncStream.makeStream(of: Void.self)
        h.fake.onRotate = { _ in await Task.detached { for await _ in stuck {} }.value }
        h.session.rotate(clockwise: false)
        await waitUntil { h.fake.rotations.count == 1 }
        #expect(h.session.pendingTurn != nil)

        h.session.attach(makeRunning())
        await waitUntil { h.fake.connectCount == 2 && h.session.state == .connected }
        #expect(h.session.pendingTurn == nil)
        h.session.rotate(clockwise: false)
        await waitUntil { h.fake.rotations.count == 2 }
        #expect(h.fake.rotations == [.landscape, .landscape])
        release.finish()
    }

    @Test func aFailedTurnDropsBackToTheRealRotation() async {
        let h = Harness()
        await h.connected()
        h.fake.onRotate = { _ in throw DeviceConnectionError(message: "stuck") }
        h.session.rotate(clockwise: false)
        await waitUntil { h.session.pendingTurn == nil }
        #expect(h.session.rotation == .portrait)
        #expect(h.session.turnFailure?.message == "stuck")

        h.fake.onRotate = nil
        h.session.rotate(clockwise: false)
        #expect(h.session.turnFailure == nil)
        await waitUntil { h.session.rotation == .landscape }
        #expect(h.fake.rotations == [.landscape, .landscape])
        #expect(h.session.turnFailure == nil)
    }

    @Test func onlyTheLatestTurnReportsAFailure() async {
        let h = Harness()
        await h.connected()
        h.fake.onRotate = {
            guard $0 == .landscape else { return }
            try? await Task.sleep(for: .neverInATest)
            throw DeviceConnectionError(message: "stuck")
        }
        h.session.rotate(clockwise: false)
        await waitUntil { h.fake.rotations.count == 1 }
        h.session.rotate(clockwise: false)
        await waitUntil { h.session.rotation == .reversePortrait }
        for _ in 0..<100 { await Task.yield() }
        #expect(h.session.turnFailure == nil)
    }

    @Test func reconnectingDuringATurnIsNotAFailure() async {
        let h = Harness()
        await h.connected()
        h.fake.onRotate = { _ in try await Task.sleep(for: .neverInATest) }
        h.session.rotate(clockwise: false)
        await waitUntil { h.fake.rotations.count == 1 }
        await h.connected()
        await waitUntil { h.session.pendingTurn == nil }
        #expect(h.session.pendingTurn == nil)
        #expect(h.session.turnFailure == nil)
    }

    @Test func settingAutoRotateLeavesATurnRunning() async {
        let h = Harness()
        await h.connected()
        let (answered, answer) = AsyncStream.makeStream(of: Void.self)
        h.fake.onRotate = { _ in
            for await _ in answered {}
            try Task.checkCancellation()
            throw DeviceConnectionError(message: "stuck")
        }
        h.session.rotate(clockwise: false)
        await waitUntil { h.fake.rotations.count == 1 }
        h.session.setAutoRotate(true)
        answer.finish()
        await waitUntil { h.session.turnFailure != nil }
        #expect(h.session.turnFailure?.message == "stuck")
    }

    @Test func aTurnFailureExpiresWhileTheTabIsHidden() async {
        let h = Harness()
        await h.connected()
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        func notices() -> Int {
            window.contentView?.layoutSubtreeIfNeeded()
            return ControlRegistry.shared.entries(id: AccessibilityID.deviceTurnFailureNotice, windowNumber: window.windowNumber).count
        }
        func mount() { window.contentView = NSHostingView(rootView: AndroidDeviceView(session: h.session)) }
        func toolbarIsShown() -> Bool {
            window.contentView?.layoutSubtreeIfNeeded()
            return !ControlRegistry.shared.entries(id: AccessibilityID.deviceRotateLeftButton, windowNumber: window.windowNumber).isEmpty
        }

        mount()
        await h.failATurn()
        await waitUntilRendered { notices() == 1 }
        #expect(notices() == 1)

        window.contentView = nil
        #expect(h.session.turnFailure != nil)
        h.turnFailureSleeper.fire()
        await waitUntil { h.session.turnFailure == nil }
        #expect(h.session.turnFailure == nil)

        mount()
        await waitUntilRendered { toolbarIsShown() }
        #expect(toolbarIsShown())
        #expect(notices() == 0)
    }

    /// The first turn's timer ignores its cancellation, as one already past its sleep would.
    @Test func anOldExpiryLeavesANewerFailure() async {
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        var expiries = 0
        var firstWoke = false
        let h = Harness(turnFailureSleep: { _ in
            expiries += 1
            guard expiries == 1 else { return (try? await Task.sleep(for: .neverInATest)) ?? () }
            await Task.detached { for await _ in gate {} }.value
            firstWoke = true
        })
        await h.connected()
        for (index, message) in ["first", "second"].enumerated() {
            h.fake.onRotate = { _ in throw DeviceConnectionError(message: message) }
            h.session.rotate(clockwise: false)
            await waitUntil { h.session.turnFailure?.message == message && expiries == index + 1 }
        }
        open.finish()
        await waitUntil { firstWoke }
        for _ in 0..<100 { await Task.yield() }
        #expect(firstWoke)
        #expect(h.session.turnFailure?.message == "second")
        h.session.dismissTurnFailure()
    }

    @Test func leavingTheDeviceClearsATurnFailure() async {
        let changed = Harness()
        await changed.connected()
        await changed.failATurn()
        changed.session.changeDevice()
        #expect(changed.session.turnFailure == nil)

        let lost = Harness()
        await lost.connected()
        lost.session.addSink(FakeSink(size: CGSize(width: 100, height: 100)))
        await lost.failATurn()
        lost.fake.failFrames(StreamError())
        await waitUntil { lost.session.turnFailure == nil }
        #expect(lost.session.turnFailure == nil)

        let replaced = Harness()
        await replaced.connected()
        await replaced.failATurn()
        replaced.session.attach(makeRunning(avdID: "Pixel_9", name: "Pixel 9"))
        #expect(replaced.session.turnFailure == nil)
        await waitUntil { replaced.turnFailureSleeper.pending == 0 }
        #expect(replaced.turnFailureSleeper.pending == 0)
    }

    /// A rebuilt surface would drop the keyboard focus.
    /// Only a physical device swaps the size when it turns, and a frame may carry none.
    @Test(arguments: [CGSize(width: 2400, height: 1080), CGSize(width: 1080, height: 2400), nil])
    func aTurnKeepsTheSurfaceAndTheToolbarPlacement(frameDeviceSize: CGSize?) async throws {
        let h = Harness()
        await h.connected()
        let host = NSHostingView(rootView: AndroidDeviceView(session: h.session))
        host.frame = CGRect(x: 0, y: 0, width: 600, height: 700)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let surface = try #require(Self.surface(in: host))
        let origin = surface.convert(surface.bounds, to: nil)
        #expect(window.makeFirstResponder(surface))

        let sink = FakeSink(size: CGSize(width: 100, height: 100))
        h.session.addSink(sink)
        h.fake.push(makeFrame(rotation: .landscape, deviceSize: frameDeviceSize))
        func shownOrientation() -> String? {
            host.layoutSubtreeIfNeeded()
            return ControlRegistry.shared.entries(id: AccessibilityID.deviceRotateLeftButton, windowNumber: window.windowNumber)
                .first?.entry.currentValue
        }
        await waitUntilRendered { shownOrientation() == "landscape" }
        #expect(shownOrientation() == "landscape")
        #expect(h.session.deviceSize == frameDeviceSize ?? CGSize(width: 1080, height: 2400))
        #expect(Self.surface(in: host) === surface)
        #expect(window.firstResponder === surface)
        #expect(surface.convert(surface.bounds, to: nil) == origin)
    }

    private static func surface(in view: NSView) -> DeviceSurfaceView? {
        (view as? DeviceSurfaceView) ?? view.subviews.lazy.compactMap { surface(in: $0) }.first
    }

    // MARK: Physical devices

    @Test func physicalTargetThatAdbDoesNotListIsNotRunning() async {
        let h = Harness(target: .physical(serial: "S1"))
        h.session.start()
        await waitUntil { h.session.state == .notRunning }
        #expect(h.session.state == .notRunning)
        #expect(h.fake.frameRequests.isEmpty)
    }

    @Test func unauthorizedPhysicalDeviceIsNotRunning() async {
        let h = Harness(target: .physical(serial: "S1"), devices: [PhysicalDevice(serial: "S1", state: .unauthorized, model: nil)])
        h.session.start()
        await waitUntil { h.session.state == .notRunning }
        #expect(h.session.state == .notRunning)
    }

    @Test func retryConnectsOnceTheDeviceAppears() async {
        let h = Harness(target: .physical(serial: "S1"))
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        h.session.start()
        await waitUntil { h.session.state == .notRunning }
        h.adb.listing.devices = [pixel]
        h.session.locate()
        await waitUntil { h.session.state == .connected }
        #expect(h.session.state == .connected)
    }

    @Test func anUnwatchedPhysicalTabWaitsForASinkToConnect() async {
        let h = Harness(target: .physical(serial: "S1"), devices: [pixel])
        h.session.start()
        await waitUntil { h.session.state == .suspended }
        #expect(h.session.state == .suspended)
        #expect(h.fake.connectCount == 0)

        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        await waitUntil { h.session.isStreaming }
        #expect(h.session.state == .connected)
        #expect(h.fake.connectCount == 1)
    }

    @Test func aWatchedPhysicalTabConnectsOnStart() async {
        let h = Harness(target: .physical(serial: "S1"), devices: [pixel])
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        h.session.start()
        await waitUntil { h.session.isStreaming }
        #expect(h.session.state == .connected)
        #expect(h.fake.connectCount == 1)
    }

    @Test func attachingAPhysicalDeviceReportsItsTarget() async {
        let h = Harness(target: nil)
        var reported: [(DeviceTarget?, String?)] = []
        h.session.onDeviceChange = { reported.append(($0, $1)) }
        await h.connectedPhysically()
        #expect(h.session.state == .connected)
        #expect(h.session.isPhysical)
        #expect(reported.first?.0 == .physical(serial: "S1"))
        #expect(reported.first?.1 == "Pixel 9")
    }

    @Test func attachingAPhysicalDeviceConnectsWithoutListingAdbAgain() async {
        let h = Harness(target: nil)
        await h.connectedPhysically()
        #expect(h.adb.listCount == 1)
        #expect(h.fake.connectCount == 1)
    }

    @Test func attachingBeforeAdbWasListedLooksItUp() async {
        let h = Harness(target: nil, devices: [pixel])
        h.session.attach(pixel)
        await waitUntil { h.session.state == .connected }
        #expect(h.session.state == .connected)
        #expect(h.adb.listCount == 1)
    }

    @Test func physicalStreamIgnoresResizes() async {
        let h = Harness(target: nil)
        await h.connectedPhysically()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        sink.requestedPixelSize = CGSize(width: 300, height: 600)
        h.session.sinkSizeChanged()
        #expect(h.fake.frameRequests.count == 1)
    }

    @Test func graceExpiryClosesThePhysicalConnection() async {
        let h = Harness(target: nil)
        await h.connectedPhysically()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        h.session.removeSink(sink)
        #expect(h.session.isStreaming)
        await waitUntil { h.sleeper.pending == 1 }
        #expect(h.fake.closeCount == 0)

        h.sleeper.fire()
        await waitUntil { h.fake.closeCount == 1 }
        #expect(h.fake.closeCount == 1)
        #expect(h.fake.terminateCount == 1)
        #expect(h.session.state == .suspended)
        #expect(!h.session.isStreaming)
    }

    @Test func aHiddenPhysicalConnectionClosesAfterTheGraceEvenUnwatched() async {
        let h = Harness(target: nil)
        await h.connectedPhysically()
        await waitUntil { h.sleeper.pending == 1 }
        h.sleeper.fire()
        await waitUntil { h.session.state == .suspended }
        #expect(h.session.state == .suspended)
        #expect(h.fake.frameRequests.isEmpty)
    }

    @Test func pausingStreamingClosesTheConnectionAndASinkDoesNotReconnect() async {
        let h = Harness(target: nil)
        await h.connectedPhysically()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        await waitUntil { h.session.isStreaming }

        h.session.pauseStreaming()
        await waitUntil { h.fake.closeCount == 1 }
        #expect(h.fake.terminateCount == 1)
        #expect(h.session.state == .streamingPaused)
        #expect(!h.session.isStreaming)

        h.session.removeSink(sink)
        h.session.addSink(sink)
        #expect(h.session.state == .streamingPaused)
        #expect(h.fake.connectCount == 1)
    }

    @Test func resumingStreamingReconnects() async {
        let h = Harness(target: nil)
        await h.connectedPhysically()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        await waitUntil { h.session.isStreaming }
        h.session.pauseStreaming()

        h.session.resumeStreaming()
        await waitUntil { h.session.isStreaming }
        #expect(h.session.state == .connected)
        #expect(h.fake.connectCount == 2)
    }

    @Test func sinkReturningAfterTheGraceReconnects() async {
        let h = Harness(target: nil)
        await h.connectedPhysically()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        h.session.removeSink(sink)
        await waitUntil { h.sleeper.pending == 1 }
        h.sleeper.fire()
        await waitUntil { h.session.state == .suspended }
        #expect(h.fake.connectCount == 1)

        h.session.addSink(sink)
        #expect(h.session.state == .connecting)
        await waitUntil { h.session.isStreaming }
        #expect(h.session.state == .connected)
        #expect(h.fake.connectCount == 2)
        #expect(h.fake.frameRequests.count == 2)
    }

    @Test func sinkReturningWithinTheGraceKeepsTheConnection() async {
        let h = Harness(target: nil)
        await h.connectedPhysically()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        h.fake.push(makeFrame())
        await waitUntil { sink.presented.count == 1 }
        h.session.removeSink(sink)
        await waitUntil { h.sleeper.pending == 1 }

        let returning = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(returning)
        #expect(returning.presented.count == 1)
        h.sleeper.fire()
        for _ in 0..<100 { await Task.yield() }
        #expect(h.session.isStreaming)
        #expect(h.session.state == .connected)
        #expect(h.fake.connectCount == 1)
        #expect(h.fake.closeCount == 0)
        #expect(h.fake.frameRequests.count == 1)
        #expect(h.fake.cancelledStreams == 0)
    }

    @Test func terminateReleasesTheConnectionWithoutWaiting() async {
        let h = Harness(target: nil)
        await h.connectedPhysically()
        h.session.terminate()
        #expect(h.fake.terminateCount == 1)
        for _ in 0..<100 { await Task.yield() }
        #expect(h.fake.closeCount == 0)
    }

    @Test func emulatorStreamStopsAtOnceWhenItsLastSinkLeaves() async {
        let h = Harness()
        await h.connected()
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)
        h.session.removeSink(sink)
        #expect(!h.session.isStreaming)
        #expect(h.sleeper.pending == 0)
    }

    @Test func deviceSizeFollowsTheVideoSize() async {
        let h = Harness(target: nil)
        await h.connectedPhysically()
        #expect(h.session.deviceSize == CGSize(width: 1080, height: 2400))
        let sink = FakeSink(size: CGSize(width: 100, height: 200))
        h.session.addSink(sink)

        h.fake.push(makeFrame(deviceSize: CGSize(width: 2400, height: 1080)))
        await waitUntil { sink.presented.count == 1 }
        #expect(h.session.deviceSize == CGSize(width: 2400, height: 1080))
        #expect(h.session.rotation == .portrait)
    }

    @Test func closingAPhysicalSessionNeverShutsTheDeviceDown() async {
        let h = Harness(target: nil)
        await h.connectedPhysically()
        h.session.shutDownEmulator()
        #expect(h.session.state == .connected)
        #expect(!h.session.canShutDownEmulator)

        h.session.close()
        await waitUntil { h.fake.closeCount == 1 }
        #expect(h.fake.closeCount == 1)
        #expect(h.fake.shutDownCount == 0)
    }
}
