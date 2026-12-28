import CoreGraphics
import Foundation
import Synchronization
import XPC

/// Sends touches, keys and buttons to `dtuhidd`. Every call but `stopWaiting()` runs on `queue`.
///
/// The guest gets the rest of a gesture only when it took the start, over the connection that took
/// it: a lost connection's `dtuhidd` is gone, and let go of everything it held.
///
/// `@unchecked Sendable`: all state but `wait`, which locks itself, lives on `queue`.
nonisolated final class SimulatorGuestInput: @unchecked Sendable {
    typealias Connect = (SimulatorGuestService, _ onLost: @escaping @Sendable () -> Void) throws -> xpc_connection_t

    private let queue: DispatchQueue
    private let acceptTimeout: DispatchTimeInterval
    private let drainTimeout: DispatchTimeInterval
    private let retryDelay: DispatchTimeInterval
    private let connect: Connect
    private let onFailure: (any Error) -> Void
    private let wait = SimulatorGuestWait()
    private var connections: [SimulatorGuestService: (id: UUID, connection: xpc_connection_t)] = [:]
    private var retryTime: DispatchTime?
    private var heldTouch: (up: xpc_object_t, display: UInt32, connection: UUID)?
    private var heldUsages: [SimulatorUsage: UUID] = [:]

    init(
        queue: DispatchQueue, acceptTimeout: DispatchTimeInterval = SimulatorGuestService.acceptTimeout,
        drainTimeout: DispatchTimeInterval? = nil, retryDelay: DispatchTimeInterval = .seconds(2),
        connect: @escaping Connect, onFailure: @escaping (any Error) -> Void = { _ in }
    ) {
        self.queue = queue
        self.acceptTimeout = acceptTimeout
        self.drainTimeout = drainTimeout ?? acceptTimeout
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
            func message(_ phase: SimulatorTouchPhase) -> xpc_object_t {
                SimulatorDigitizerMessage.make(phase, at: point, edge: edge, display: display)
            }
            let up = message(.up)
            heldTouch = begin(message(.down), release: up, to: .digitizer).map { (up, display, $0) }
            return heldTouch != nil
        }
        guard let held = heldTouch else { return false }
        func message(_ phase: SimulatorTouchPhase) -> xpc_object_t {
            SimulatorDigitizerMessage.make(phase, at: point, edge: edge, display: held.display)
        }
        heldTouch = phase == .up ? nil : (message(.up), held.display, held.connection)
        return follow(message(phase), to: .digitizer, on: held.connection)
    }

    /// Whether it was sent. With `waitsUntilRead`, an up blocks `queue` until the guest has read it, for
    /// at most `acceptTimeout`: touches go over another connection, and would otherwise overtake it.
    @discardableResult
    func press(_ usage: SimulatorUsage, _ phase: SimulatorKeyPhase, waitsUntilRead: Bool = false) -> Bool {
        let message = SimulatorUsageMessage.make(usage, phase)
        if phase == .down {
            heldUsages[usage] = begin(message, release: SimulatorUsageMessage.make(usage, .up), to: .button)
            return heldUsages[usage] != nil
        }
        guard let connection = heldUsages.removeValue(forKey: usage) else { return false }
        return follow(message, to: .button, on: connection, waitsUntilRead: waitsUntilRead)
    }

    /// Ends the wait for the guest that blocks `queue` now, if any, and lets none start. From any thread.
    func stopWaiting() { wait.end() }

    /// Lets go of everything still held first.
    func close() {
        if let held = heldTouch { follow(held.up, to: .digitizer, on: held.connection) }
        heldTouch = nil
        for usage in heldUsages.keys { press(usage, .up) }
        connections.values.forEach { cancelOnceSent($0.connection) }
        connections = [:]
    }

    /// Cancelling drops messages not yet sent, and a guest that never reads never lets them go.
    private func cancelOnceSent(_ connection: xpc_connection_t) {
        nonisolated(unsafe) let connection = connection
        xpc_connection_send_barrier(connection) { xpc_connection_cancel(connection) }
        DispatchQueue.global().asyncAfter(deadline: .now() + drainTimeout) { xpc_connection_cancel(connection) }
    }

    /// The connection that took `message`, nil when the guest didn't.
    ///
    /// Blocks on a new connection until the guest has read `message`, since anything sent before it
    /// accepts the connection arrives in one burst: a swipe with no speed, or a tap with no length.
    /// A guest that let one wait run out is left alone for `retryDelay`, so what queued behind that
    /// wait is dropped at once. The guest may still read `message` after a wait that ran out or that
    /// `stopWaiting()` cut short, so `release` follows it, which leaves nothing held down.
    private func begin(_ message: xpc_object_t, release: @autoclosure () -> xpc_object_t, to service: SimulatorGuestService) -> UUID? {
        if let (id, connection) = connections[service] {
            xpc_connection_send_message(connection, message)
            return id
        }
        if let retryTime, .now() < retryTime { return nil }
        retryTime = nil
        do {
            let (id, connection) = try open(service)
            switch wait.run(timeout: acceptTimeout, { simulatorSend(message, on: connection, onRead: $0) }) {
            case .taken: return id
            case .ended:
                xpc_connection_send_message(connection, release())
                return nil
            case .lost: break
            case .timedOut:
                retryTime = .now() + retryDelay
                xpc_connection_send_message(connection, release())
            }
            connections[service] = nil
            cancelOnceSent(connection)
            throw SimulatorNativeError("its input service didn't answer")
        } catch {
            onFailure(error)
            return nil
        }
    }

    @discardableResult
    private func follow(_ message: xpc_object_t, to service: SimulatorGuestService, on id: UUID, waitsUntilRead: Bool = false) -> Bool {
        guard let (current, connection) = connections[service], current == id else { return false }
        var isSent = false
        if waitsUntilRead {
            _ = wait.run(timeout: acceptTimeout) {
                simulatorSend(message, on: connection, onRead: $0)
                isSent = true
            }
        }
        // Nothing waits after `stopWaiting()`.
        if !isSent { xpc_connection_send_message(connection, message) }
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
}

/// A wait for the guest to read a message, one at a time, which `end()` cuts short from any thread.
nonisolated final class SimulatorGuestWait: Sendable {
    enum Outcome: Sendable {
        case taken
        case lost
        case timedOut
        case ended
    }

    private let state = Mutex<(isEnded: Bool, finish: (@Sendable (Outcome) -> Void)?)>((false, nil))

    /// Blocks until `send` calls back. After `end()` it is `.lost` without sending.
    func run(timeout: DispatchTimeInterval, _ send: (@escaping @Sendable (_ isTaken: Bool) -> Void) -> Void) -> Outcome {
        let outcome = Mutex<Outcome?>(nil)
        let done = DispatchSemaphore(value: 0)
        let finish: @Sendable (Outcome) -> Void = { result in
            outcome.withLock { $0 = $0 ?? result }
            done.signal()
        }
        let starts = state.withLock { state in
            if !state.isEnded { state.finish = finish }
            return !state.isEnded
        }
        guard starts else { return .lost }
        defer { state.withLock { $0.finish = nil } }
        send { finish($0 ? .taken : .lost) }
        _ = done.wait(timeout: .now() + timeout)
        return outcome.withLock { $0 ?? .timedOut }
    }

    func end() {
        let finish = state.withLock { state in
            state.isEnded = true
            return state.finish
        }
        finish?(.ended)
    }
}
