import Foundation
@testable import Plume

/// An in-process stand-in for the helper's Mach service.
final class FakeHelperServer: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let listener = NSXPCListener.anonymous()
    private let interface: NSXPCInterface?
    private let exported: AnyObject?

    /// A nil interface rejects every connection.
    init(interface: NSXPCInterface?, exported: AnyObject?) {
        self.interface = interface
        self.exported = exported
        super.init()
        listener.delegate = self
        listener.resume()
    }

    deinit { listener.invalidate() }

    var connect: @Sendable () -> NSXPCConnection {
        let endpoint = listener.endpoint
        return {
            let connection = NSXPCConnection(listenerEndpoint: endpoint)
            connection.remoteObjectInterface = NSXPCInterface(with: SleepHelperProtocol.self)
            return connection
        }
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let interface else { return false }
        connection.exportedInterface = interface
        connection.exportedObject = exported
        connection.resume()
        return true
    }
}
