import CoreGraphics
import Foundation
import Synchronization
import XPC

/// Sends touches and buttons to `dtuhidd`. Every call runs on `queue`.
///
/// The guest gets the rest of a gesture only when it took the start, over the connection that took
/// it: a lost connection's `dtuhidd` is gone, and let go of everything it held.
///
/// `@unchecked Sendable`: all state lives on `queue`.
nonisolated final class SimulatorGuestInput: @unchecked Sendable {
    typealias Connect = (SimulatorGuestService, _ onLost: @escaping @Sendable () -> Void) throws -> xpc_connection_t

    private let queue: DispatchQueue
    private let acceptTimeout: DispatchTimeInterval
    private let retryDelay: DispatchTimeInterval
    private let connect: Connect
    private let onFailure: (any Error) -> Void
    private var connections: [SimulatorGuestService: (id: UUID, connection: xpc_connection_t)] = [:]
    private var retryTime: DispatchTime?
    private var heldTouch: (display: UInt32, connection: UUID)?
    private var heldButtons: [SimulatorButton: UUID] = [:]

    init(
        queue: DispatchQueue, acceptTimeout: DispatchTimeInterval = SimulatorGuestService.acceptTimeout,
        retryDelay: DispatchTimeInterval = .seconds(2), connect: @escaping Connect, onFailure: @escaping (any Error) -> Void = { _ in }
    ) {
        self.queue = queue
        self.acceptTimeout = acceptTimeout
        self.retryDelay = retryDelay
        self.connect = connect
        self.onFailure = onFailure
    }

    /// `display` is the shown screen's `screenID`. A touch ends on the screen it began on, though a
    /// fold may swap them. Whether it was sent.
    @discardableResult
    func touch(_ phase: SimulatorTouchPhase, at point: CGPoint, edge: SimulatorTouchEdge, display: UInt32?) -> Bool {
        if phase == .down {
            // No frame has told which screen is shown yet.
            guard let display else { return false }
            heldTouch = begin(SimulatorDigitizerMessage.make(.down, at: point, edge: edge, display: display), to: .digitizer)
                .map { (display, $0) }
            return heldTouch != nil
        }
        guard let held = heldTouch else { return false }
        if phase == .up { heldTouch = nil }
        return follow(SimulatorDigitizerMessage.make(phase, at: point, edge: edge, display: held.display), to: .digitizer, on: held.connection)
    }

    /// Whether it was sent.
    @discardableResult
    func button(_ button: SimulatorButton, _ phase: SimulatorKeyPhase) -> Bool {
        let message = SimulatorButtonMessage.make(button, phase)
        if phase == .down {
            heldButtons[button] = begin(message, to: .button)
            return heldButtons[button] != nil
        }
        guard let connection = heldButtons.removeValue(forKey: button) else { return false }
        return follow(message, to: .button, on: connection)
    }

    func close() {
        for (_, connection) in connections.values {
            // Cancelling drops messages not yet sent.
            xpc_connection_send_barrier(connection) { xpc_connection_cancel(connection) }
        }
        connections = [:]
    }

    /// The connection that took `message`, nil when the guest didn't.
    ///
    /// Blocks on a new connection until the guest has read `message`, since anything sent before it
    /// accepts the connection arrives in one burst: a swipe with no speed, or a tap with no length.
    /// A guest that let one wait run out is left alone for `retryDelay`, so what queued behind that
    /// wait is dropped at once.
    private func begin(_ message: xpc_object_t, to service: SimulatorGuestService) -> UUID? {
        if let (id, connection) = connections[service] {
            xpc_connection_send_message(connection, message)
            return id
        }
        if let retryTime, .now() < retryTime { return nil }
        retryTime = nil
        do {
            let (id, connection) = try open(service)
            switch wait(for: message, on: connection) {
            case .taken: return id
            case .lost: break
            case .timedOut: retryTime = .now() + retryDelay
            }
            connections[service] = nil
            xpc_connection_cancel(connection)
            throw SimulatorNativeError("its input service didn't answer")
        } catch {
            onFailure(error)
            return nil
        }
    }

    private func follow(_ message: xpc_object_t, to service: SimulatorGuestService, on id: UUID) -> Bool {
        guard let (current, connection) = connections[service], current == id else { return false }
        xpc_connection_send_message(connection, message)
        return true
    }

    private func open(_ service: SimulatorGuestService) throws -> (UUID, xpc_connection_t) {
        let id = UUID()
        let connection = try connect(service) { [weak self] in
            guard let self else { return }
            queue.async { [self] in
                // A late loss must not drop the connection that replaced it.
                if connections[service]?.id == id { connections[service] = nil }
            }
        }
        connections[service] = (id, connection)
        return (id, connection)
    }

    private enum Answer { case taken, lost, timedOut }

    private func wait(for message: xpc_object_t, on connection: xpc_connection_t) -> Answer {
        let answer = Mutex(Answer.timedOut)
        let read = DispatchSemaphore(value: 0)
        simulatorSend(message, on: connection) { isTaken in
            answer.withLock { $0 = isTaken ? .taken : .lost }
            read.signal()
        }
        guard read.wait(timeout: .now() + acceptTimeout) == .success else { return .timedOut }
        return answer.withLock { $0 }
    }
}
