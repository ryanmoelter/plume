import CoreGraphics
import EmulatorControl
import Foundation
import Testing

@testable import Plume

private nonisolated final class FoldableConnection: DeviceConnecting, @unchecked Sendable {
    private let lock = NSLock()
    private let postures: [DevicePosture]
    private var _posture: DevicePosture?
    private var _setPostures: [DevicePosture] = []
    private var _postureReads = 0
    var failsToSetPosture = false
    var postureError: any Error = DeviceConnectionError(message: "refused")
    var rotations: [DeviceRotation] { lock.withLock { _rotations } }
    private var _rotations: [DeviceRotation] = []
    /// Called before `rotate` answers.
    var whileRotating: @Sendable () async -> Void = {}
    /// Called before `posture` answers.
    var whileReadingPosture: @Sendable () async -> Void = {}
    /// Called before `setPosture` answers.
    var whileSettingPosture: @Sendable () async -> Void = {}
    private var _frames: AsyncThrowingStream<DeviceFrame, Error>.Continuation?

    init(postures: [DevicePosture], posture: DevicePosture?) {
        self.postures = postures
        _posture = posture
    }

    var setPostures: [DevicePosture] { lock.withLock { _setPostures } }
    var postureReads: Int { lock.withLock { _postureReads } }

    func connect() async throws -> DeviceConnectionInfo {
        DeviceConnectionInfo(deviceSize: CGSize(width: 2076, height: 2152), postures: postures)
    }

    func posture() async -> DevicePosture? {
        let posture = lock.withLock {
            _postureReads += 1
            return _posture
        }
        await whileReadingPosture()
        return posture
    }

    func setPosture(_ posture: DevicePosture) async throws {
        let fails = lock.withLock {
            _setPostures.append(posture)
            return failsToSetPosture
        }
        await whileSettingPosture()
        if fails { throw postureError }
        lock.withLock { _posture = posture }
    }

    func frames(maxPixelSize: CGSize) -> AsyncThrowingStream<DeviceFrame, Error> {
        AsyncThrowingStream { continuation in lock.withLock { _frames = continuation } }
    }

    func show(_ posture: DevicePosture?, rotation: DeviceRotation = .portrait, mounting: DeviceRotation = .portrait) throws {
        var frame = try Self.blankFrame(rotation: rotation)
        frame.posture = posture
        frame.mounting = mounting
        _ = lock.withLock { _frames }?.yield(frame)
    }

    private static func blankFrame(rotation: DeviceRotation) throws -> DeviceFrame {
        let context = try #require(CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        return DeviceFrame(
            contents: .image(try #require(context.makeImage())), pixelSize: CGSize(width: 2, height: 2), rotation: rotation, deviceSize: nil)
    }

    func send(_ input: DeviceInput) {}
    func press(_ button: DeviceButton, phase: DeviceKeyPhase) {}
    func paste(text: String) {}
    func rotate(to rotation: DeviceRotation) async throws {
        lock.withLock { _rotations.append(rotation) }
        await whileRotating()
    }
    func autoRotate() async -> Bool? { nil }
    func setAutoRotate(_ enabled: Bool) async -> Bool { false }
    func shutDown() async throws {}
    func close() async {}
    func terminate() {}
}

@MainActor
private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
    for _ in 0..<10_000 {
        if condition() { return }
        await Task.yield()
    }
    Issue.record("Timed out waiting for a condition", sourceLocation: sourceLocation)
}

@MainActor
private func connectedSession(to connection: FoldableConnection) async -> DeviceSession {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("fold-session-\(UUID().uuidString)", isDirectory: true)
    let session = DeviceSession(
        tabID: UUID(), target: nil, displayName: nil,
        discovery: EmulatorDiscovery(directories: [directory]),
        physicalDiscovery: PhysicalDeviceDiscovery { ADBListing(adbURL: nil, devices: []) },
        makeConnection: { _ in connection },
        idleSleep: { _ in }
    )
    session.attach(RunningEmulator(
        pid: 1, avdID: "Pixel_9_Pro_Fold", avdName: "Pixel 9 Pro Fold", avdDirectory: nil, grpcPort: 8554, grpcToken: "t",
        adbPort: nil, serialPort: nil, version: nil, fileURL: URL(fileURLWithPath: "pid_1.ini")
    ))
    await waitUntil { session.state == .connected }
    return session
}

@MainActor
private func connectedSimulator(
    to connection: FoldableConnection, sink: FakeSink,
    slowFoldSleep: @escaping (Duration) async -> Void = { _ in try? await Task.sleep(for: .seconds(60)) }
) async -> DeviceSession {
    let duo = Simulator(udid: "6C1D7F0E-0000-4000-8000-000000000001", name: "iPhone Duo", runtime: "iOS 27.1", state: "Booted")
    let session = DeviceSession(
        tabID: UUID(), target: .simulator(udid: duo.udid), displayName: duo.name,
        makeConnection: { _ in connection },
        turnFailureSleep: { _ in try? await Task.sleep(for: .seconds(60)) },
        slowFoldSleep: slowFoldSleep,
        simulatorCatalog: { .listed(developerDirectory: "/Xcode", simulators: [duo]) }
    )
    session.addSink(sink)
    session.start()
    await waitUntil { session.state == .connected && session.isStreaming }
    return session
}

/// Covers a tab whose simulator folds, from Plume or from outside it.
@MainActor
struct SimulatorFoldTests {
    private let sink = FakeSink(size: CGSize(width: 100, height: 200))

    @Test func aFoldDoneElsewhereMovesTheTab() async throws {
        let connection = FoldableConnection(postures: [.closed, .open], posture: .closed)
        let session = await connectedSimulator(to: connection, sink: sink)
        await waitUntil { session.posture == .closed }

        try connection.show(.open)
        await waitUntil { session.posture == .open }
        #expect(session.posture == .open)
        #expect(connection.setPostures.isEmpty)
    }

    @Test func framesStillShowingTheOldScreenDontUndoAFold() async throws {
        let connection = FoldableConnection(postures: [.closed, .open], posture: .closed)
        let session = await connectedSimulator(to: connection, sink: sink)
        await waitUntil { session.posture == .closed }
        let (answered, answer) = AsyncStream.makeStream(of: Void.self)
        connection.whileSettingPosture = { for await _ in answered {} }

        session.setPosture(.open)
        try connection.show(.closed)
        await waitUntil { sink.presented.count == 1 }
        #expect(sink.presented.count == 1)
        #expect(session.posture == .open)

        answer.finish()
        try connection.show(.open)
        await waitUntil { sink.presented.count == 2 }
        #expect(session.posture == .open)
    }

    @Test func aFailedFoldSaysWhyUntilAFoldWorks() async throws {
        let connection = FoldableConnection(postures: [.closed, .open], posture: .closed)
        connection.failsToSetPosture = true
        let session = await connectedSimulator(to: connection, sink: sink)
        await waitUntil { session.posture == .closed }

        session.setPosture(.open)
        await waitUntil { session.foldFailure != nil && session.posture == .closed }
        #expect(session.foldFailure?.message == "refused")
        #expect(session.posture == .closed)

        session.rotate(clockwise: true)
        await waitUntil { session.pendingTurn == nil }
        try connection.show(.closed)
        await waitUntil { sink.presented.count == 1 }
        #expect(session.foldFailure != nil)

        connection.failsToSetPosture = false
        session.setPosture(.open)
        await waitUntil { session.foldFailure == nil }
        #expect(session.foldFailure == nil)
    }

    @Test func theFoldThatFailedWorkingLateClearsItsFailure() async throws {
        let connection = FoldableConnection(postures: [.closed, .open], posture: .closed)
        connection.failsToSetPosture = true
        let session = await connectedSimulator(to: connection, sink: sink)
        session.setPosture(.open)
        await waitUntil { session.foldFailure != nil && session.posture == .closed }

        try connection.show(.open)
        await waitUntil { session.foldFailure == nil }
        #expect(session.foldFailure == nil)
        #expect(session.posture == .open)
    }

    @Test func theUserDismissesAFailedFold() async {
        let connection = FoldableConnection(postures: [.closed, .open], posture: .closed)
        connection.failsToSetPosture = true
        let session = await connectedSimulator(to: connection, sink: sink)
        session.setPosture(.open)
        await waitUntil { session.foldFailure != nil }
        session.dismissFoldFailure()
        #expect(session.foldFailure == nil)
    }

    @Test func onlyASlowFoldShowsProgress() async {
        let connection = FoldableConnection(postures: [.closed, .open], posture: .closed)
        let sleeper = ManualSleeper()
        let session = await connectedSimulator(to: connection, sink: sink, slowFoldSleep: { await sleeper.sleep($0) })
        let (answered, answer) = AsyncStream.makeStream(of: Void.self)
        connection.whileSettingPosture = { for await _ in answered {} }

        session.setPosture(.open)
        await waitUntil { sleeper.pending == 1 && connection.setPostures.count == 1 }
        #expect(session.slowFold == nil)
        sleeper.fire()
        await waitUntil { session.slowFold == .open }
        #expect(session.slowFold == .open)
        answer.finish()
        await waitUntil { session.slowFold == nil }
        #expect(session.slowFold == nil)
    }

    @Test func reconnectingDuringASlowFoldEndsItsProgress() async throws {
        let connection = FoldableConnection(postures: [.closed, .open], posture: .closed)
        let sleeper = ManualSleeper()
        let session = await connectedSimulator(to: connection, sink: sink, slowFoldSleep: { await sleeper.sleep($0) })
        let (answered, answer) = AsyncStream.makeStream(of: Void.self)
        // The guest still folds on after the tab lets go of it.
        connection.whileSettingPosture = { await Task.detached { for await _ in answered {} }.value }
        session.setPosture(.open)
        await waitUntil { sleeper.pending == 1 && connection.setPostures.count == 1 }
        sleeper.fire()
        await waitUntil { session.slowFold == .open }
        #expect(session.slowFold == .open)

        session.locate()
        await waitUntil { session.state == .connected && session.isStreaming && session.posture == .closed }
        #expect(session.state == .connected)
        #expect(session.slowFold == nil)
        #expect(session.posture == .closed)
        // A fold still pending would ignore the frame's posture.
        try connection.show(.open)
        await waitUntil { sink.presented.count == 1 }
        #expect(session.posture == .open)
        answer.finish()
        for _ in 0..<100 { await Task.yield() }
        #expect(session.slowFold == nil)
        #expect(session.posture == .open)
    }

    @Test func aLatePostureReadThatCantTellKeepsTheFramesPosture() async throws {
        let connection = FoldableConnection(postures: [.closed, .open], posture: nil)
        let (answered, answer) = AsyncStream.makeStream(of: Void.self)
        connection.whileReadingPosture = { for await _ in answered {} }
        let session = await connectedSimulator(to: connection, sink: sink)
        await waitUntil { connection.postureReads == 1 }
        try connection.show(.open)
        await waitUntil { session.posture == .open }
        #expect(session.posture == .open)

        answer.finish()
        for _ in 0..<100 { await Task.yield() }
        #expect(session.posture == .open)
    }

    @Test func aTurnAndAFoldInQuickSuccessionBothReachTheDevice() async {
        let connection = FoldableConnection(postures: [.closed, .open], posture: .open)
        connection.failsToSetPosture = true
        let session = await connectedSimulator(to: connection, sink: sink)
        await waitUntil { session.posture == .open }
        let (answered, answer) = AsyncStream.makeStream(of: Void.self)
        connection.whileSettingPosture = { for await _ in answered {} }

        session.setPosture(.closed)
        session.rotate(clockwise: true)
        await waitUntil { connection.rotations.count == 1 && connection.setPostures.count == 1 }
        #expect(connection.rotations == [.reverseLandscape])
        answer.finish()
        await waitUntil { session.foldFailure != nil }
        #expect(session.foldFailure?.message == "refused")
    }

    @Test func aTurnThatEndsOnTheOtherScreenLeavesTheRotationToItsFrames() async throws {
        let connection = FoldableConnection(postures: [.closed, .open], posture: .closed)
        let session = await connectedSimulator(to: connection, sink: sink)
        try connection.show(.closed)
        await waitUntil { sink.presented.count == 1 }
        let (answered, answer) = AsyncStream.makeStream(of: Void.self)
        connection.whileRotating = { for await _ in answered {} }

        session.rotate(clockwise: true)
        await waitUntil { connection.rotations.count == 1 }
        try connection.show(.open, rotation: .landscape)
        await waitUntil { session.rotation == .landscape }
        answer.finish()
        await waitUntil { session.pendingTurn == nil }
        #expect(session.pendingTurn == nil)
        #expect(session.rotation == .landscape)
    }

    @Test func twoTurnsAroundAFoldTurnTheDeviceTwice() async throws {
        let connection = FoldableConnection(postures: [.closed, .open], posture: .closed)
        let session = await connectedSimulator(to: connection, sink: sink)
        try connection.show(.closed)
        await waitUntil { sink.presented.count == 1 }
        let (answered, answer) = AsyncStream.makeStream(of: Void.self)
        connection.whileRotating = { for await _ in answered {} }

        session.rotate(clockwise: true)
        await waitUntil { connection.rotations.count == 1 }
        try connection.show(.open, rotation: .landscape, mounting: .landscape)
        await waitUntil { sink.presented.count == 2 }
        session.rotate(clockwise: true)
        await waitUntil { connection.rotations.count == 2 }
        #expect(connection.rotations == [.reverseLandscape, .reversePortrait])
        answer.finish()
    }

    @Test func aLatePostureReadDoesntUndoAClick() async {
        let connection = FoldableConnection(postures: [.closed, .open], posture: .closed)
        let (answered, answer) = AsyncStream.makeStream(of: Void.self)
        connection.whileReadingPosture = { for await _ in answered {} }
        let session = await connectedSimulator(to: connection, sink: sink)
        await waitUntil { connection.postureReads == 1 }

        session.setPosture(.open)
        await waitUntil { connection.setPostures == [.open] }
        answer.finish()
        for _ in 0..<100 { await Task.yield() }
        #expect(session.posture == .open)
    }
}

/// Covers reading an AVD's hinge from its config and the session's fold posture controls.
@MainActor
struct DeviceFoldTests {
    @Test func aHingeOffersItsListedPostures() {
        let config = ["hw.sensor.hinge": "yes", "hw.sensor.posture_list": "1, 2, 3"]
        #expect(EmulatorConnection.postures(fromConfig: config) == [.closed, .halfOpen, .open])
    }

    @Test func aHingeWithoutAPostureListOffersTheCommonThree() {
        #expect(EmulatorConnection.postures(fromConfig: ["hw.sensor.hinge": "true"]) == [.closed, .halfOpen, .open])
    }

    @Test func noHingeOffersNoPostures() {
        #expect(EmulatorConnection.postures(fromConfig: [:]).isEmpty)
        #expect(EmulatorConnection.postures(fromConfig: ["hw.sensor.hinge": "no", "hw.sensor.posture_list": "1, 2, 3"]).isEmpty)
    }

    @Test func posturesWithoutAControlAreDropped() {
        let postures = EmulatorConnection.postures(fromConfig: ["hw.sensor.hinge": "yes", "hw.sensor.posture_list": "1, 3, 5, 9"])
        #expect(postures == [.closed, .open, .tent])
        #expect(postures.compactMap(DevicePosture.init) == [.closed, .open])
    }

    @Test func connectingReadsTheCurrentPosture() async {
        let connection = FoldableConnection(postures: [.closed, .halfOpen, .open], posture: .halfOpen)
        let session = await connectedSession(to: connection)
        await waitUntil { session.posture != nil }
        #expect(session.postures == [.closed, .halfOpen, .open])
        #expect(session.posture == .halfOpen)
    }

    @Test func aDeviceWithoutAHingeNeverReadsAPosture() async {
        let connection = FoldableConnection(postures: [], posture: .open)
        let session = await connectedSession(to: connection)
        #expect(session.postures.isEmpty)
        #expect(session.posture == nil)
        #expect(connection.postureReads == 0)
    }

    @Test func settingAPostureShowsItAtOnce() async {
        let connection = FoldableConnection(postures: [.closed, .halfOpen, .open], posture: .open)
        let session = await connectedSession(to: connection)
        await waitUntil { session.posture == .open }

        session.setPosture(.closed)
        #expect(session.posture == .closed)
        await waitUntil { connection.setPostures == [.closed] }
        #expect(connection.setPostures == [.closed])
    }

    @Test func aRefusedPostureFallsBackToTheDevicesOwn() async {
        let connection = FoldableConnection(postures: [.closed, .halfOpen, .open], posture: .open)
        connection.failsToSetPosture = true
        let session = await connectedSession(to: connection)
        await waitUntil { session.posture == .open }

        session.setPosture(.closed)
        await waitUntil { connection.postureReads == 2 && session.posture == .open }
        #expect(session.posture == .open)
        #expect(session.foldFailure?.message == "refused")
    }

    @Test(arguments: [(DevicePosture.closed, "Couldn't fold Pixel 9 Pro Fold"), (.open, "Couldn't unfold Pixel 9 Pro Fold")])
    func aFailureNotWrittenForTheUserIsReplaced(posture: DevicePosture, message: String) async {
        struct Status: Error { let code = 14 }
        let connection = FoldableConnection(postures: [.closed, .halfOpen, .open], posture: .halfOpen)
        connection.failsToSetPosture = true
        connection.postureError = Status()
        let session = await connectedSession(to: connection)

        session.setPosture(posture)
        await waitUntil { session.foldFailure != nil }
        #expect(session.foldFailure?.message == message)
    }

    @Test func anUnofferedPostureIsIgnored() async {
        let connection = FoldableConnection(postures: [.closed, .open], posture: .open)
        let session = await connectedSession(to: connection)
        await waitUntil { session.posture == .open }
        session.setPosture(.halfOpen)
        // An offered posture shows here at once.
        #expect(session.posture == .open)
        #expect(connection.setPostures.isEmpty)
    }

    @Test func changingDeviceForgetsTheHinge() async {
        let connection = FoldableConnection(postures: [.closed, .halfOpen, .open], posture: .open)
        let session = await connectedSession(to: connection)
        await waitUntil { session.posture == .open }

        session.changeDevice()
        #expect(session.postures.isEmpty)
        #expect(session.posture == nil)
    }
}
