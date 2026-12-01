import Foundation

/// The app `plume devices` asks to show and reserve devices. A lease names the socket of the app
/// that owns its tab, so every request names its socket.
nonisolated protocol DeviceAppClient: AnyObject {
    /// Throws when the app can't be reached; a refusal is a reply with `ok` false.
    func send(_ request: CLIRequest, to socket: String) throws -> CLIResponse
}

nonisolated final class SocketDeviceAppClient: DeviceAppClient {
    /// The app answers on its main queue, late when busy.
    static let replyTimeout: TimeInterval = 30
    /// The app answers an extension only once Device Streaming has, which can take 30 seconds.
    static let extendReplyTimeout: TimeInterval = 60

    /// A reset answers once `tart delete` has, which the app allows `VMPaths.tartTimeout`.
    static let resetVMReplyTimeout: TimeInterval = VMPaths.tartTimeout + replyTimeout

    static let evictVMReplyTimeout: TimeInterval = 300
    /// Admission can sweep idle devices before evicting for the cap, and another VM claim may
    /// already be doing that work. The socket must outlast both queues of shutdowns.
    static let claimVMReplyTimeout: TimeInterval =
        2 * Double(DeviceLimits.simulators.range.upperBound + DeviceLimits.emulators.range.upperBound) * 60
            + evictVMReplyTimeout + replyTimeout

    func send(_ request: CLIRequest, to socket: String) throws -> CLIResponse {
        let timeout = switch request {
        case .extendDevice: Self.extendReplyTimeout
        case .resetVM: Self.resetVMReplyTimeout
        case .claimVM: Self.claimVMReplyTimeout
        case .evictIdleVM: Self.evictVMReplyTimeout
        default: Self.replyTimeout
        }
        return try CLISocket.send(request, to: socket, replyTimeout: timeout)
    }
}
