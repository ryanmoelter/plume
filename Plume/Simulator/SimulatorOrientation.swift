import Darwin
import Foundation

/// UIKit's `UIDeviceOrientation` and `UIInterfaceOrientation` raw values, which name the two
/// landscapes in opposite ways.
nonisolated extension DeviceRotation {
    /// Nil for an unknown orientation, and for a device lying face up or face down.
    init?(deviceOrientation: UInt64) {
        switch deviceOrientation {
        case 1: self = .portrait
        case 2: self = .reversePortrait
        case 3: self = .landscape
        case 4: self = .reverseLandscape
        default: return nil
        }
    }

    var deviceOrientation: UInt32 {
        switch self {
        case .portrait: 1
        case .reversePortrait: 2
        case .landscape: 3
        case .reverseLandscape: 4
        }
    }

    init?(interfaceOrientation: UInt32) {
        switch interfaceOrientation {
        case 1: self = .portrait
        case 2: self = .reversePortrait
        case 3: self = .reverseLandscape
        case 4: self = .landscape
        default: return nil
        }
    }
}

/// Ends its observation when released.
nonisolated final class SimulatorObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var token: AnyObject?

    fileprivate func hold(_ token: AnyObject?) {
        lock.withLock { self.token = token }
    }
}

nonisolated extension SimulatorDevice {
    /// The guest publishes the way the device is held here, whoever turned it and whatever the
    /// frontmost app supports.
    private static let orientationNotification = "com.apple.backboardd.rawOrientation"
    private static let confirmTimeout: TimeInterval = 2
    private static let confirmInterval: useconds_t = 10_000

    /// Nil when the device lies flat, or the guest has published no orientation.
    var physicalRotation: DeviceRotation? {
        notificationState(Self.orientationNotification).flatMap(DeviceRotation.init(deviceOrientation:))
    }

    /// The state of one of the guest's Darwin notifications, nil when it can't be read. Takes about
    /// 1 ms, or most of a second while the guest boots.
    func notificationState(_ name: String) -> UInt64? {
        let selector = NSSelectorFromString("darwinNotificationGetState:name:error:")
        guard object.responds(to: selector) else { return nil }
        typealias GetState = @convention(c) (
            AnyObject, Selector, UnsafeMutablePointer<UInt64>, NSString, AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> ObjCBool
        var state: UInt64 = 0
        var error: NSError?
        let read = unsafeBitCast(object.method(for: selector), to: GetState.self)(
            object, selector, &state, name as NSString, &error)
        return read.boolValue ? state : nil
    }

    /// Calls `onChange` on `queue` for each change, until the observation is released.
    func observePhysicalRotation(on queue: DispatchQueue, onChange: @escaping @Sendable () -> Void) -> SimulatorObservation? {
        let selector = NSSelectorFromString("observeDarwinNotification:onQueue:handler:completionHandler:")
        guard object.responds(to: selector) else { return nil }
        let observation = SimulatorObservation()
        let handler: @convention(block) (AnyObject?) -> Void = { _ in onChange() }
        let completion: @convention(block) (AnyObject?) -> Void = { [weak observation] in observation?.hold($0) }
        typealias Observe = @convention(c) (AnyObject, Selector, NSString, DispatchQueue, AnyObject, AnyObject) -> Void
        unsafeBitCast(object.method(for: selector), to: Observe.self)(
            object, selector, Self.orientationNotification as NSString, queue, handler as AnyObject, completion as AnyObject)
        return observation
    }

    /// Turns the device as Simulator.app does, and blocks until the guest reports it turned.
    func rotate(to rotation: DeviceRotation) throws {
        try SimulatorOrientationMessage.send(rotation, to: lookUpPort("PurpleWorkspacePort"))
        let deadline = ProcessInfo.processInfo.systemUptime + Self.confirmTimeout
        while physicalRotation != rotation {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw SimulatorNativeError("\(name) didn't turn to \(rotation.orientationName)")
            }
            usleep(Self.confirmInterval)
        }
    }

    /// Turns a booted simulator that no tab need be showing, from however it is held now. Blocks.
    static func rotate(udid: String, clockwise: Bool, developerDirectory: String) throws -> DeviceRotation {
        let device = try find(udid: udid, developerDirectory: developerDirectory)
        guard device.isBooted else { throw SimulatorNativeError("\(device.name) isn't booted") }
        let next = try SimulatorDisplayConnection.currentRotation(of: device).rotated(clockwise: clockwise)
        try device.rotate(to: next)
        return next
    }

    /// A guest service's port. The caller owns the send right.
    func lookUpPort(_ service: String) throws -> mach_port_t {
        let selector = NSSelectorFromString("lookup:error:")
        guard object.responds(to: selector) else {
            throw SimulatorNativeError("SimDevice can't look up guest services on this Xcode")
        }
        typealias Lookup = @convention(c) (AnyObject, Selector, NSString, AutoreleasingUnsafeMutablePointer<NSError?>) -> mach_port_t
        var error: NSError?
        let port = unsafeBitCast(object.method(for: selector), to: Lookup.self)(object, selector, service as NSString, &error)
        guard port != mach_port_t(MACH_PORT_NULL) else {
            throw SimulatorNativeError("Couldn't reach \(name)'s \(service): \(error?.localizedDescription ?? "no port")")
        }
        return port
    }
}

/// The GraphicsServices event that turns a simulated device. `docs/ios-simulator.md` has its layout.
nonisolated enum SimulatorOrientationMessage {
    static let size = 108
    private static let messageID: mach_msg_id_t = 0x7B
    private static let orientationChanged: UInt32 = 50
    private static let sentByHost: UInt32 = 0x20000
    private static let sendTimeout: mach_msg_timeout_t = 2000

    static func body(_ rotation: DeviceRotation) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: size)
        bytes.withUnsafeMutableBytes {
            $0.storeBytes(of: orientationChanged | sentByHost, toByteOffset: 0x18, as: UInt32.self)
            $0.storeBytes(of: UInt32(MemoryLayout<UInt32>.size), toByteOffset: 0x48, as: UInt32.self)
            $0.storeBytes(of: rotation.deviceOrientation, toByteOffset: 0x4C, as: UInt32.self)
        }
        return bytes
    }

    /// Consumes the send right on `port`.
    static func send(_ rotation: DeviceRotation, to port: mach_port_t) throws {
        defer { mach_port_deallocate(mach_task_self_, port) }
        let message = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: MemoryLayout<mach_msg_header_t>.alignment)
        defer { message.deallocate() }
        message.copyBytes(from: body(rotation))
        let header = message.baseAddress!.assumingMemoryBound(to: mach_msg_header_t.self)
        header.pointee.msgh_bits = mach_msg_bits_t(MACH_MSG_TYPE_COPY_SEND)
        header.pointee.msgh_size = mach_msg_size_t(size)
        header.pointee.msgh_remote_port = port
        header.pointee.msgh_id = messageID
        let result = mach_msg(
            header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, mach_msg_size_t(size), 0, mach_port_name_t(MACH_PORT_NULL),
            sendTimeout, mach_port_name_t(MACH_PORT_NULL))
        // A message that times out comes back with another send right on the port.
        if result == MACH_SEND_TIMED_OUT { mach_msg_destroy(header) }
        guard result == KERN_SUCCESS else {
            throw SimulatorNativeError("Couldn't send the orientation: mach error \(result)")
        }
    }
}
