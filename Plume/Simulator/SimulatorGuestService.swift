import Darwin
import Foundation
import XPC

/// Events for `dtuhidd`, the guest daemon Device Hub sends input through. `docs/ios-simulator.md`
/// has their layouts and how they were read.
nonisolated enum SimulatorGuestService: String, Sendable {
    case digitizer = "com.apple.coredevice.feature.remote.hid.digitizer"
    case button = "com.apple.coredevice.feature.remote.hid.button"
    case vendorDefined = "com.apple.coredevice.feature.remote.hid.vendordefined"

    /// The guest takes 0.2 s to accept a connection, or over 1 s just after another closed.
    static let acceptTimeout: DispatchTimeInterval = .seconds(5)

    private var messageType: String {
        switch self {
        case .digitizer: "IndigoDigitizerEvent"
        case .button: "IndigoButtonEvent"
        case .vendorDefined: "IndigoVendorDefinedEvent"
        }
    }

    func message(_ payload: xpc_object_t) -> xpc_object_t {
        let message = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_string(message, "featureIdentifier", rawValue)
        xpc_dictionary_set_string(message, "messageType", messageType)
        xpc_dictionary_set_value(message, "payload", payload)
        return message
    }
}

nonisolated extension SimulatorDevice {
    /// `onLost` runs on a private queue, also after a cancel.
    func connect(to service: SimulatorGuestService, onLost: @escaping @Sendable () -> Void = {}) throws -> xpc_connection_t {
        guard let connection = try simulatorConnection(consuming: lookUpPort(service.rawValue), onLost: onLost) else {
            throw SimulatorNativeError("Couldn't connect to \(name)'s input service")
        }
        return connection
    }
}

/// An activated connection to a guest service by its host-side port, whose send right it takes over.
/// libxpc makes one only through these two private calls, which CoreDevice's simulator plugin also makes.
nonisolated func simulatorConnection(
    consuming port: mach_port_t, onLost: @escaping @Sendable () -> Void = {}
) throws -> xpc_connection_t? {
    typealias MakeEndpoint = @convention(c) (mach_port_t) -> Unmanaged<AnyObject>?
    typealias EnableSimToHost = @convention(c) (AnyObject) -> Void
    let handle = UnsafeMutableRawPointer(bitPattern: -2)
    guard let makeEndpoint = dlsym(handle, "xpc_endpoint_create_mach_port_4sim"),
          let enable = dlsym(handle, "xpc_connection_enable_sim2host_4sim")
    else {
        mach_port_deallocate(mach_task_self_, port)
        throw SimulatorNativeError("This macOS can't reach a simulator's input service")
    }
    // The endpoint keeps the send right it is given and releases it when freed.
    guard let endpoint = unsafeBitCast(makeEndpoint, to: MakeEndpoint.self)(port)?.takeRetainedValue() as? xpc_endpoint_t else {
        mach_port_deallocate(mach_task_self_, port)
        return nil
    }
    let connection = xpc_connection_create_from_endpoint(endpoint)
    unsafeBitCast(enable, to: EnableSimToHost.self)(connection)
    xpc_connection_set_event_handler(connection) { event in
        if xpc_get_type(event) == XPC_TYPE_ERROR { onLost() }
    }
    xpc_connection_activate(connection)
    return connection
}

/// Sends `message` and calls `onRead` on `replies` once the guest has read it, or with false if it
/// never will. `dtuhidd` never replies, so libxpc reports an interrupted error when the guest drops
/// the message, and the connection stays usable.
nonisolated func simulatorSend(
    _ message: xpc_object_t, on connection: xpc_connection_t, replies: DispatchQueue = .global(qos: .userInteractive),
    onRead: @escaping @Sendable (_ isTaken: Bool) -> Void
) {
    xpc_connection_send_message_with_reply(connection, message, replies) { reply in
        onRead(!xpc_equal(reply, XPC_ERROR_CONNECTION_INVALID))
    }
}
