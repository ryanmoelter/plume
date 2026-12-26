import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import ScrcpyControl

/// The device a tab shows, as persisted on the tab.
nonisolated enum DeviceTarget: Hashable, Sendable {
    case emulator(avdID: String)
    case physical(serial: String)
    /// The adb serial is only known once connected, so it is never persisted.
    case remote(reservationID: String)
    case simulator(udid: String)

    /// Tabs from before physical devices carry an AVD id and may lack a platform.
    init?(platform: DevicePlatform?, identifier: String?) {
        guard let identifier, !identifier.isEmpty else { return nil }
        switch platform {
        case .androidPhysical: self = .physical(serial: identifier)
        case .androidRemote: self = .remote(reservationID: identifier)
        case .iosSimulator: self = .simulator(udid: identifier)
        case .androidEmulator, nil: self = .emulator(avdID: identifier)
        }
    }

    var platform: DevicePlatform {
        switch self {
        case .emulator: .androidEmulator
        case .physical: .androidPhysical
        case .remote: .androidRemote
        case .simulator: .iosSimulator
        }
    }

    var identifier: String {
        switch self {
        case .emulator(let avdID): avdID
        case .physical(let serial): serial
        case .remote(let reservationID): reservationID
        case .simulator(let udid): udid
        }
    }

    /// A remote device is a physical phone too, mirrored the same way.
    var isPhysical: Bool {
        switch self {
        case .physical, .remote: true
        case .emulator, .simulator: false
        }
    }

    var isEmulator: Bool {
        if case .emulator = self { return true }
        return false
    }

    var isSimulator: Bool {
        if case .simulator = self { return true }
        return false
    }

    /// What to call the device when nothing named it, without the `wifi:` prefix.
    var fallbackName: String {
        let name = if case .physical(let identifier) = self { PhysicalDeviceIdentity.hardwareSerial(of: identifier) } else { identifier }
        return name.replacingOccurrences(of: "_", with: " ")
    }
}

/// What a remote tab persists beside its reservation id.
nonisolated struct RemoteDeviceDetails: Hashable, Sendable {
    var projectID: String
    /// `codename/api`.
    var model: String?
    var expiresAt: Date?
}

/// What a session connects to once its target has been found.
nonisolated enum ResolvedDevice: Sendable {
    case emulator(RunningEmulator)
    case physical(serial: String, adbURL: URL, videoLimits: ScrcpyVideoLimits = .none)
    case simulator(udid: String, developerDirectory: String, form: SimulatorForm?)
}

nonisolated struct DeviceFrame: @unchecked Sendable {
    enum Contents {
        case image(CGImage)
        /// The pixel buffer owns the surface and must outlive its use as layer contents.
        case surface(IOSurfaceRef, owner: CVPixelBuffer)
    }

    let contents: Contents
    /// The size on screen, with `contentsRotation` applied.
    let pixelSize: CGSize
    let rotation: DeviceRotation
    /// The natural-orientation size touches are sent in, when the frame defines it.
    let deviceSize: CGSize?
    /// Only a scrcpy stream carries it; it drives `VideoQualityGovernor`.
    var timing: DeviceFrameTiming? = nil
    /// How far the view still has to turn `contents`. Android's frames arrive already turned.
    var contentsRotation: DeviceRotation = .portrait
    /// Nil when frames don't tell, or the device has no hinge.
    var posture: DevicePosture? = nil
    /// The part of `rotation` that is there however the device is held, as a simulated foldable's inner screen has.
    var mounting: DeviceRotation = .portrait
    /// Whether this is a still of the screen a fold is leaving, which the view fades out.
    var isStill = false

    var layerContents: Any {
        switch contents {
        case .image(let image): image
        case .surface(let surface, _): surface
        }
    }

    var surface: IOSurfaceRef? {
        if case .surface(let surface, _) = contents { return surface }
        return nil
    }
}

nonisolated struct DeviceConnectionInfo: Sendable {
    /// Natural-orientation device pixels.
    var deviceSize: CGSize?
    /// Empty for a device without a hinge.
    var postures: [DevicePosture] = []
    /// Nil when only a frame tells.
    var rotation: DeviceRotation? = nil
}

nonisolated enum DevicePosture: Sendable, Hashable, CaseIterable {
    case closed
    case halfOpen
    case open
}

/// A point in device pixels, with the device size it was mapped against.
nonisolated struct DevicePoint: Sendable, Hashable {
    var point: CGPoint
    var deviceSize: CGSize
}

nonisolated enum DeviceTouchPhase: Sendable, Hashable {
    case down
    case move
    case up
}

nonisolated enum DeviceInput: Sendable, Hashable {
    case touch(DeviceTouchPhase, DevicePoint)
    /// Android wheel units, 120 per notch. `at` is where the pointer is, if it is over the screen.
    case scroll(at: DevicePoint?, dx: Int32, dy: Int32)
    case emulatorKey(DeviceKey)
    case androidKey(AndroidKeyInput)
    /// A USB HID keyboard page (0x07) usage.
    case simulatorKey(usage: UInt32, phase: DeviceKeyPhase)
    /// Brings the simulator's Caps Lock to `on`, toggling it only when it differs.
    case simulatorCapsLock(on: Bool)
}

nonisolated enum DeviceButton: Sendable, Hashable {
    case back
    case home
    case overview
    case power
    case volumeUp
    case volumeDown
}

nonisolated struct DeviceConnectionError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// One live link to a device, emulator or physical, so the session and its tests never see a wire protocol.
nonisolated protocol DeviceConnecting: AnyObject, Sendable {
    func connect() async throws -> DeviceConnectionInfo
    func frames(maxPixelSize: CGSize) -> AsyncThrowingStream<DeviceFrame, Error>
    func send(_ input: DeviceInput)
    func press(_ button: DeviceButton, phase: DeviceKeyPhase)
    /// Sets the device's clipboard to `text` and pastes it into the focused field.
    func paste(text: String)
    /// `rotation` is how the device is held, without a frame's `mounting`.
    func rotate(to rotation: DeviceRotation) async throws
    /// Nil when the device has no such setting or it can't be read.
    func autoRotate() async -> Bool?
    func setAutoRotate(_ enabled: Bool) async -> Bool
    func shutDown() async throws
    func close() async
    /// Starts releasing anything that would outlive the app, without waiting, so a quit right after
    /// can wait for it. `close()` still tears down the rest.
    func terminate()
    /// Nil when the device reports none or it can't be read.
    func posture() async -> DevicePosture?
    func setPosture(_ posture: DevicePosture) async throws
}

nonisolated extension DeviceConnecting {
    func posture() async -> DevicePosture? { nil }
    func setPosture(_ posture: DevicePosture) async throws {
        throw DeviceConnectionError(message: "This device has no hinge.")
    }
}

nonisolated extension AsyncThrowingStream where Failure == Error {
    /// Cancelling the result stops iterating `source`, so a consumer leaving releases the source too.
    nonisolated static func mapping<Source: Sendable>(
        _ source: AsyncThrowingStream<Source, Error>,
        mapError: @escaping @Sendable (Error) -> Error = { $0 },
        transform: @escaping @Sendable (Source) -> Element?
    ) -> AsyncThrowingStream<Element, Error> where Element: Sendable {
        let (stream, continuation) = AsyncThrowingStream<Element, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let task = Task.detached {
            do {
                for try await value in source {
                    if let mapped = transform(value) { continuation.yield(mapped) }
                }
                continuation.finish()
            } catch {
                continuation.finish(throwing: mapError(error))
            }
        }
        continuation.onTermination = { _ in task.cancel() }
        return stream
    }
}
