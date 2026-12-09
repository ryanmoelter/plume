import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import os

/// A booted iOS Simulator, captured and driven in-process through `Plume/Simulator`'s private
/// CoreSimulator and SimulatorKit wrappers. Closing it never shuts the simulator down.
///
/// `@unchecked Sendable`: `device` and `hid` are written once, in `connect()`, under `lock`.
nonisolated final class SimulatorDeviceConnection: DeviceConnecting, @unchecked Sendable {
    /// A watch's Digital Crown turns this much for one wheel notch. Not measured against a real crown.
    static let crownDeltaPerNotch = 0.1

    private let udid: String
    private let developerDirectory: String
    private let form: SimulatorForm?
    private let lock = NSLock()
    private var device: SimulatorDevice?
    private var hid: SimulatorHIDClient?

    init(udid: String, developerDirectory: String, form: SimulatorForm?) {
        self.udid = udid
        self.developerDirectory = developerDirectory
        self.form = form
    }

    func connect() async throws -> DeviceConnectionInfo {
        let (udid, developerDirectory) = (udid, developerDirectory)
        let (device, hid, size) = try await Self.offMain {
            let device = try SimulatorDevice.find(udid: udid, developerDirectory: developerDirectory)
            guard device.isBooted else {
                throw DeviceConnectionError(message: "\(device.name) isn't booted (\(device.stateString)).")
            }
            let hid = try SimulatorHIDClient(device: device)
            let size = device.nativeScreenSizes.first.map { CGSize(width: $0.width, height: $0.height) }
            return (device, hid, size)
        }
        lock.withLock {
            self.device = device
            self.hid = hid
        }
        return DeviceConnectionInfo(deviceSize: size)
    }

    /// Each stream gets its own display connection, so stopping an old stream can never
    /// unregister the callbacks of the one that replaced it.
    func frames(maxPixelSize: CGSize) -> AsyncThrowingStream<DeviceFrame, Error> {
        let (stream, continuation) = AsyncThrowingStream<DeviceFrame, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        guard let device = lock.withLock({ device }) else {
            continuation.finish(throwing: DeviceConnectionError(message: "The simulator isn't connected."))
            return stream
        }
        let display = SimulatorDisplayConnection(device: device)
        let ended = OSAllocatedUnfairLock(initialState: false)
        continuation.onTermination = { _ in
            ended.withLock { $0 = true }
            display.stop()
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try display.start { frame in
                    if let deviceFrame = Self.deviceFrame(frame) { continuation.yield(deviceFrame) }
                }
                // A consumer that left while the display started never saw its callbacks registered.
                if ended.withLock({ $0 }) { display.stop() }
            } catch {
                continuation.finish(throwing: error)
            }
        }
        return stream
    }

    /// The frame is the simulator's live framebuffer, which the guest keeps drawing into.
    static func deviceFrame(_ frame: SimulatorFrame) -> DeviceFrame? {
        var buffer: Unmanaged<CVPixelBuffer>?
        guard CVPixelBufferCreateWithIOSurface(nil, frame.surface, nil, &buffer) == kCVReturnSuccess,
              let owner = buffer?.takeRetainedValue()
        else { return nil }
        return DeviceFrame(
            contents: .surface(frame.surface, owner: owner),
            pixelSize: frame.pixelSize,
            rotation: .portrait,
            deviceSize: frame.pixelSize
        )
    }

    func send(_ input: DeviceInput) {
        guard let hid = lock.withLock({ hid }) else { return }
        switch input {
        case .touch(let phase, let location):
            guard let point = SimulatorTouchPoint.normalized(location.point, deviceSize: location.deviceSize) else { return }
            hid.touch(phase.simulatorPhase, at: point)
        case .scroll(_, _, let dy):
            guard form == .watch else { return }
            hid.rotateDigitalCrown(by: Double(dy) / Double(WheelAccumulator.unitsPerNotch) * Self.crownDeltaPerNotch)
        case .simulatorKey(let usage, let phase):
            hid.key(phase == .down ? .down : .up, usage: usage)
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
        case .phone, .tablet: hid.swipeHome()
        case .watch, nil: hid.press(.home)
        }
    }

    /// Typed key by key, so characters without a US-keyboard key are dropped.
    func paste(text: String) {
        lock.withLock { hid }?.type(text)
    }

    func rotate(to rotation: DeviceRotation) async throws {
        throw DeviceConnectionError(message: "Rotating a simulator isn't supported yet.")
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

private extension DeviceTouchPhase {
    nonisolated var simulatorPhase: SimulatorTouchPhase {
        switch self {
        case .down: .down
        case .move: .move
        case .up: .up
        }
    }
}
