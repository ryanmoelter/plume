import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import os

/// A booted iOS Simulator, captured and driven in-process through `Plume/Simulator`'s private
/// CoreSimulator and SimulatorKit wrappers. Closing it never shuts the simulator down.
///
/// `@unchecked Sendable`: `device`, `hid`, `endStream` and `lastFrame` are only touched under `lock`.
nonisolated final class SimulatorDeviceConnection: DeviceConnecting, @unchecked Sendable {
    /// A watch's Digital Crown turns this much for one wheel notch. Not measured against a real crown.
    static let crownDeltaPerNotch = 0.1

    private let udid: String
    private let developerDirectory: String
    private let form: SimulatorForm?
    private let turns = SimulatorTurnQueue()
    private let lock = NSLock()
    private var device: SimulatorDevice?
    private var hid: SimulatorHIDClient?
    private var lastFrame: (interfaceRotation: DeviceRotation, isFolded: Bool?, display: UInt32?) =
        (.portrait, nil, nil)
    private var endStream: (id: UUID, end: @Sendable (any Error) -> Void)?

    init(udid: String, developerDirectory: String, form: SimulatorForm?) {
        self.udid = udid
        self.developerDirectory = developerDirectory
        self.form = form
    }

    func connect() async throws -> DeviceConnectionInfo {
        let (udid, developerDirectory) = (udid, developerDirectory)
        let finish: @Sendable (any Error) -> Void = { [weak self] in self?.finishStream($0) }
        let (device, hid, size, rotation) = try await Self.offMain {
            let device = try SimulatorDevice.find(udid: udid, developerDirectory: developerDirectory)
            guard device.isBooted else {
                throw DeviceConnectionError(message: "\(device.name) isn't booted (\(device.stateString)).")
            }
            let hid = try SimulatorHIDClient(device: device) {
                finish(SimulatorNativeError("\(device.name) is no longer booted (\(device.stateString))."))
            }
            let native = device.screens.map(\.size)
            let shown = SimulatorFoldMemory.shared.isFolded(udid: udid, boot: device.bootIdentity)
                .flatMap { device.screens.index(in: native, whenFolded: $0) }
            let size = SimulatorSurfaceSelector.select(from: native, nativeSizes: native, last: shown)
                .map { CGSize(width: native[$0.index].width, height: native[$0.index].height) }
            return (device, hid, size, device.physicalRotation)
        }
        lock.withLock {
            self.device = device
            self.hid = hid
        }
        return DeviceConnectionInfo(deviceSize: size, postures: device.screens.isFoldable ? [.closed, .open] : [], rotation: rotation)
    }

    /// Each stream gets its own display connection, so stopping an old stream can never
    /// unregister the callbacks of the one that replaced it.
    func frames(maxPixelSize: CGSize) -> AsyncThrowingStream<DeviceFrame, Error> {
        let (stream, continuation) = AsyncThrowingStream<DeviceFrame, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard let device = lock.withLock({ device }) else {
            continuation.finish(throwing: DeviceConnectionError(message: "The simulator isn't connected."))
            return stream
        }
        let display = SimulatorDisplayConnection(device: device, holdsFolds: true)
        let buffers = PixelBufferCache()
        let ended = OSAllocatedUnfairLock(initialState: false)
        let end: @Sendable (any Error) -> Void = { continuation.finish(throwing: $0) }
        let streamID = UUID()
        lock.withLock { endStream = (streamID, end) }
        continuation.onTermination = { [weak self] _ in
            ended.withLock { $0 = true }
            display.stop()
            self?.forgetStream(streamID)
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                try display.start(
                    onFrame: { [weak self] frame in
                        self?.drew(frame)
                        if let deviceFrame = Self.deviceFrame(frame, cache: buffers) { continuation.yield(deviceFrame) }
                    },
                    onEnded: end
                )
                // A consumer that left while the display started never saw its callbacks registered.
                if ended.withLock({ $0 }) { display.stop() }
            } catch {
                continuation.finish(throwing: error)
            }
        }
        return stream
    }

    /// A failed input that finds the simulator gone ends the stream too, so the tab offers
    /// Reconnect rather than freezing on the last frame.
    private func finishStream(_ error: any Error) {
        lock.withLock { endStream?.end }?(error)
    }

    private func drew(_ frame: SimulatorFrame) {
        lock.withLock { lastFrame = (frame.interfaceRotation, frame.isFolded, frame.display) }
    }

    private func forgetStream(_ id: UUID) {
        lock.withLock { if endStream?.id == id { endStream = nil } }
    }

    /// Wraps one IOSurface, reused while the display keeps handing back the same one. Touched only
    /// from the display queue, which delivers frames one at a time.
    final class PixelBufferCache: @unchecked Sendable {
        var surface: IOSurfaceRef?
        var buffer: CVPixelBuffer?

        func buffer(for surface: IOSurfaceRef) -> CVPixelBuffer? {
            if let buffer, self.surface === surface { return buffer }
            var created: Unmanaged<CVPixelBuffer>?
            guard CVPixelBufferCreateWithIOSurface(nil, surface, nil, &created) == kCVReturnSuccess,
                  let buffer = created?.takeRetainedValue()
            else { return nil }
            (self.surface, self.buffer) = (surface, buffer)
            return buffer
        }
    }

    /// The frame is the simulator's live framebuffer, which the guest keeps drawing into, so every
    /// frame is yielded even when its surface is the last one.
    static func deviceFrame(_ frame: SimulatorFrame, cache: PixelBufferCache) -> DeviceFrame? {
        guard let owner = cache.buffer(for: frame.surface) else { return nil }
        return DeviceFrame(
            contents: .surface(frame.surface, owner: owner),
            pixelSize: frame.rotation.oriented(frame.pixelSize),
            rotation: frame.rotation,
            deviceSize: frame.pixelSize,
            contentsRotation: frame.rotation,
            posture: frame.isFolded.map(DevicePosture.init(isFolded:)),
            mounting: frame.mounting ?? .portrait,
            isStill: frame.isStill
        )
    }

    func send(_ input: DeviceInput) {
        let (current, display) = lock.withLock { (hid, lastFrame.display) }
        guard let hid = current else { return }
        switch input {
        case .touch(let phase, let location):
            guard let point = SimulatorTouchPoint.normalized(location.point, deviceSize: location.deviceSize) else { return }
            hid.touch(phase.simulatorPhase, at: point, display: display)
        case .scroll(_, _, let dy):
            guard form == .watch else { return }
            hid.rotateDigitalCrown(by: Double(dy) / Double(WheelAccumulator.unitsPerNotch) * Self.crownDeltaPerNotch)
        case .simulatorKey(let usage, let phase):
            hid.key(phase == .down ? .down : .up, usage: usage)
        case .simulatorCapsLock(let on):
            hid.setCapsLock(on)
        case .emulatorKey, .androidKey:
            break
        }
    }

    /// The session sends a down and an up back to back, so a press happens on the down, held long
    /// enough for the guest to see it.
    func press(_ button: DeviceButton, phase: DeviceKeyPhase) {
        guard phase == .down, let hid = lock.withLock({ hid }) else { return }
        switch button {
        case .home: home(hid)
        case .power: hid.press(.power)
        case .volumeUp: hid.press(.volumeUp)
        case .volumeDown: hid.press(.volumeDown)
        case .back, .overview: break
        }
    }

    /// The home indicator swipe returns home from an app and from anywhere on the home screen,
    /// where relaunching SpringBoard does nothing. A watch has no such swipe.
    private func home(_ hid: SimulatorHIDClient) {
        switch form {
        case .phone, .tablet:
            let frame = lock.withLock { lastFrame }
            hid.swipeHome(interfaceRotation: frame.interfaceRotation, display: frame.display)
        case .watch, nil: hid.launchSpringBoard()
        }
    }

    /// Typed key by key, so characters without a US-keyboard key are dropped.
    func paste(text: String) {
        lock.withLock { hid }?.type(text)
    }

    func rotate(to rotation: DeviceRotation) async throws {
        guard let device = lock.withLock({ device }) else {
            throw DeviceConnectionError(message: "The simulator isn't connected.")
        }
        try await turns.run { try device.rotate(to: rotation) }
    }

    func posture() async -> DevicePosture? {
        let (device, isFolded) = lock.withLock { (device, lastFrame.isFolded) }
        if let isFolded { return DevicePosture(isFolded: isFolded) }
        guard let device else { return nil }
        let frame = try? await Self.offMain { try SimulatorDisplayConnection.firstFrame(of: device) }
        return frame?.isFolded.map(DevicePosture.init(isFolded:))
    }

    func setPosture(_ posture: DevicePosture) async throws {
        guard let device = lock.withLock({ device }) else {
            throw DeviceConnectionError(message: "The simulator isn't connected.")
        }
        try await turns.run { try device.setFolded(posture == .closed) }
    }

    func autoRotate() async -> Bool? { nil }

    func setAutoRotate(_ enabled: Bool) async -> Bool { false }

    func shutDown() async throws {
        throw DeviceConnectionError(message: "Plume doesn't shut down a simulator from its tab.")
    }

    func close() async {
        terminate()
    }

    func terminate() {
        let hid = lock.withLock {
            defer { self.hid = nil }
            return self.hid
        }
        hid?.close()
    }

    private static func offMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result(catching: work))
            }
        }
    }
}

/// Runs one connection's turns in order, off the main actor. A turn cancelled before it starts is
/// skipped, so a caller that cancels each turn before asking for the next ends on the last one.
nonisolated final class SimulatorTurnQueue: Sendable {
    private let queue = DispatchQueue(label: "com.ryanmoelter.Plume.simulator-turns", qos: .userInitiated)
    private let didQueue: @Sendable () -> Void

    init(didQueue: @escaping @Sendable () -> Void = {}) {
        self.didQueue = didQueue
    }

    func run(_ turn: @escaping @Sendable () throws -> Void) async throws {
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(with: Result {
                        if cancelled.withLock({ $0 }) { throw CancellationError() }
                        try turn()
                    })
                }
                didQueue()
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}

private extension DevicePosture {
    nonisolated init(isFolded: Bool) {
        self = isFolded ? .closed : .open
    }
}

private extension DeviceTouchPhase {
    nonisolated var simulatorPhase: SimulatorTouchPhase {
        switch self {
        case .down: .down
        case .move: .move
        case .up: .up
        }
    }
}
