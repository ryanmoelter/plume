import CoreGraphics
import Foundation
import os
import Testing
import XPC

@testable import Plume

/// `dtuhidd` in this process: takes each message without answering, or, unless it `reads`, accepts
/// connections and never reads them.
nonisolated final class FakeGuest: @unchecked Sendable {
    private let service = xpc_connection_create(nil, DispatchQueue(label: "fake-dtuhidd"))
    private let lock = NSLock()
    private var peers: [xpc_connection_t] = []
    private var messages: [[String: UInt64]] = []
    private var lostPeers = 0
    private(set) var connects = 0
    private var reads: Bool
    /// How long it takes over each key.
    private let keyTime: useconds_t

    init(reads: Bool = true, keyTime: useconds_t = 0) {
        self.reads = reads
        self.keyTime = keyTime
        xpc_connection_set_event_handler(service) { [weak self] peer in
            guard let self, xpc_get_type(peer) == XPC_TYPE_CONNECTION else { return }
            xpc_connection_set_event_handler(peer) { [weak self] message in self?.take(message) }
            lock.withLock {
                peers.append(peer)
                if self.reads { xpc_connection_activate(peer) }
            }
        }
        xpc_connection_activate(service)
    }

    /// Each message's numbers, in the order they came.
    var taken: [[String: UInt64]] { lock.withLock { messages } }

    func connect(_ service: SimulatorGuestService, onLost: @escaping @Sendable () -> Void) -> xpc_connection_t {
        connects += 1
        let connection = xpc_connection_create_from_endpoint(xpc_endpoint_create(self.service))
        xpc_connection_set_event_handler(connection) { event in
            if xpc_get_type(event) == XPC_TYPE_ERROR { onLost() }
        }
        xpc_connection_activate(connection)
        return connection
    }

    /// Whether a client went away after everything it sent was read.
    var hasLostPeer: Bool { lock.withLock { lostPeers > 0 } }

    var hasPeer: Bool { lock.withLock { !peers.isEmpty } }

    func startReading() {
        lock.withLock {
            if !reads { peers.forEach(xpc_connection_activate) }
            reads = true
        }
    }

    func dropConnections() {
        for peer in lock.withLock({ peers }) { xpc_connection_cancel(peer) }
    }

    func stop() {
        // libxpc traps on releasing a connection that was never activated.
        startReading()
        dropConnections()
        xpc_connection_cancel(service)
    }

    private func take(_ message: xpc_object_t) {
        if xpc_get_type(message) == XPC_TYPE_ERROR { lock.withLock { lostPeers += 1 } }
        guard xpc_get_type(message) == XPC_TYPE_DICTIONARY, let payload = xpc_dictionary_get_value(message, "payload") else { return }
        var numbers: [String: UInt64] = [:]
        for key in ["eventType", "target", "usagePage", "usageCode", "state"] {
            if xpc_dictionary_get_value(payload, key) != nil { numbers[key] = xpc_dictionary_get_uint64(payload, key) }
        }
        if let location = xpc_dictionary_get_value(payload, "pointOne") {
            numbers["x%"] = UInt64((xpc_dictionary_get_double(location, "x") * 100).rounded())
        }
        if numbers["usageCode"] != nil { usleep(keyTime) }
        lock.withLock { messages.append(numbers) }
    }
}

/// Covers what reaches a guest that takes input, one that never reads it, and one that goes away.
struct SimulatorGuestInputTests {
    private let queue = DispatchQueue(label: "guest-input")
    private let point = CGPoint(x: 0.5, y: 0.5)

    // A full test run can keep a test from resuming for a minute, and no wait may run out meanwhile.
    private func input(to guest: FakeGuest, acceptTimeout: DispatchTimeInterval = .seconds(250), retryDelay: DispatchTimeInterval = .seconds(60)) -> SimulatorGuestInput {
        SimulatorGuestInput(queue: queue, acceptTimeout: acceptTimeout, drainTimeout: .seconds(250), retryDelay: retryDelay, connect: guest.connect(_:onLost:))
    }

    private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<2_000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out waiting for a condition", sourceLocation: sourceLocation)
    }

    @Test func aTouchEndsOnTheScreenItBeganOn() async {
        let guest = FakeGuest()
        defer { guest.stop() }
        let input = input(to: guest)
        queue.sync {
            #expect(input.touch(.down, at: point, edge: .none, display: 1))
            #expect(input.touch(.move, at: point, edge: .none, display: 3))
            #expect(input.touch(.up, at: point, edge: .none, display: 3))
            #expect(input.touch(.down, at: point, edge: .none, display: 3))
        }
        await waitUntil { guest.taken.count == 4 }
        #expect(guest.taken.map { $0["target"] } == [1, 1, 1, 3])
        #expect(guest.taken.map { $0["eventType"] } == [0, 1, 2, 0])
        #expect(guest.connects == 1)
    }

    @Test func aTouchBeforeAnyScreenIsKnownIsDropped() {
        let guest = FakeGuest()
        defer { guest.stop() }
        let input = input(to: guest)
        queue.sync {
            #expect(!input.touch(.down, at: point, edge: .none, display: nil))
            #expect(!input.touch(.up, at: point, edge: .none, display: 1))
        }
        #expect(guest.connects == 0)
    }

    @Test func aGuestThatNeverReadsHoldsUpOneEventOnly() {
        let guest = FakeGuest(reads: false)
        defer { guest.stop() }
        let input = input(to: guest, acceptTimeout: .milliseconds(100))
        queue.sync {
            #expect(!input.touch(.down, at: point, edge: .none, display: 1))
            for _ in 0..<60 { #expect(!input.touch(.move, at: point, edge: .none, display: 1)) }
            #expect(!input.touch(.up, at: point, edge: .none, display: 1))
            #expect(!input.touch(.down, at: point, edge: .none, display: 1))
            #expect(!input.press(SimulatorButton.volumeUp.usage, .down))
            #expect(!input.press(SimulatorButton.volumeUp.usage, .up))
        }
        #expect(guest.connects == 1)
    }

    /// The guest reads the down it was sent whenever it gets to it, even once Plume gave up on it.
    @Test func aGuestThatReadsTooLateIsLeftHoldingNothing() async {
        let guest = FakeGuest(reads: false)
        defer { guest.stop() }
        let input = input(to: guest, acceptTimeout: .milliseconds(20))
        queue.sync {
            #expect(!input.press(SimulatorButton.power.usage, .down))
            guest.startReading()
        }
        await waitUntil { guest.taken.count == 2 }
        #expect(guest.taken.map { $0["state"] } == [1, 2])
    }

    @Test func closingLiftsEverythingHeld() async {
        let guest = FakeGuest()
        defer { guest.stop() }
        let input = input(to: guest)
        let key = SimulatorUsage(page: SimulatorUsage.keyboardPage, code: 0x04)
        queue.sync {
            input.touch(.down, at: point, edge: .none, display: 3)
            input.touch(.move, at: CGPoint(x: 0.7, y: 0.5), edge: .none, display: 3)
            input.press(key, .down)
            input.press(SimulatorButton.volumeUp.usage, .down)
            input.press(SimulatorButton.volumeUp.usage, .up)
            input.close()
        }
        await waitUntil { guest.taken.count == 7 }
        #expect(guest.taken.filter { $0["eventType"] != nil } == [
            ["eventType": 0, "target": 3, "x%": 50], ["eventType": 1, "target": 3, "x%": 70], ["eventType": 2, "target": 3, "x%": 70],
        ])
        #expect(guest.taken.filter { $0["usageCode"] == 0x04 }.map { $0["state"] } == [1, 2])
        #expect(guest.taken.count == 7)
    }

    @Test func aKeyCanWaitUntilTheGuestHasReadIt() {
        let guest = FakeGuest(keyTime: 10_000)
        defer { guest.stop() }
        let input = input(to: guest)
        let key = SimulatorUsage(page: SimulatorUsage.keyboardPage, code: 0x04)
        queue.sync {
            for index in 0..<10 {
                input.press(key, .down)
                input.press(key, .up, waitsUntilRead: index == 9)
            }
            #expect(guest.taken.count == 20)
        }
    }

    @Test func aKeyThatWouldWaitIsStillSentAfterClosing() async {
        let guest = FakeGuest()
        defer { guest.stop() }
        let input = input(to: guest)
        let key = SimulatorUsage(page: SimulatorUsage.keyboardPage, code: 0x04)
        queue.sync { #expect(input.press(key, .down)) }
        input.stopWaiting()
        queue.sync { #expect(input.press(key, .up, waitsUntilRead: true)) }
        await waitUntil { guest.taken.count == 2 }
        #expect(guest.taken.map { $0["state"] } == [1, 2])
    }

    @Test func aChordKeepsItsKeysInOrder() async {
        let guest = FakeGuest()
        defer { guest.stop() }
        let input = input(to: guest)
        let shift = SimulatorUsage(page: SimulatorUsage.keyboardPage, code: 0xE1)
        let letter = SimulatorUsage(page: SimulatorUsage.keyboardPage, code: 0x04)
        queue.sync {
            for (usage, phase) in [(shift, SimulatorKeyPhase.down), (letter, .down), (letter, .up), (shift, .up)] {
                #expect(input.press(usage, phase))
            }
        }
        await waitUntil { guest.taken.count == 4 }
        #expect(guest.taken.map { $0["usageCode"] } == [0xE1, 0x04, 0x04, 0xE1])
        #expect(guest.taken.map { $0["state"] } == [1, 1, 2, 2])
        #expect(guest.taken.allSatisfy { $0["usagePage"] == 0x07 })
    }

    @Test func closingEndsAWaitAndLiftsTheTouch() async {
        let guest = FakeGuest(reads: false)
        let input = input(to: guest)
        let sent = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        queue.async {
            let isSent = input.touch(.down, at: point, edge: .none, display: 1)
            sent.withLock { $0 = isSent }
        }
        await waitUntil { guest.hasPeer }
        #expect(sent.withLock { $0 } == nil)
        input.stopWaiting()
        queue.sync {
            #expect(sent.withLock { $0 } == false)
            #expect(!input.touch(.move, at: point, edge: .none, display: 1))
            input.close()
        }
        guest.startReading()
        await waitUntil { guest.taken.count == 2 }
        #expect(guest.taken.map { $0["eventType"] } == [0, 2])
        guest.stop()
    }

    @Test func noWaitStartsAfterClosing() {
        let guest = FakeGuest(reads: false)
        defer { guest.stop() }
        let input = input(to: guest)
        input.stopWaiting()
        queue.sync { #expect(!input.press(SimulatorButton.power.usage, .down)) }
        #expect(guest.taken.isEmpty)
    }

    @Test(arguments: [(true, SimulatorGuestWait.Outcome.taken), (false, .lost)])
    func aWaitReportsWhatTheGuestDid(isTaken: Bool, outcome: SimulatorGuestWait.Outcome) {
        let wait = SimulatorGuestWait()
        #expect(wait.run(timeout: .seconds(20)) { $0(isTaken) } == outcome)
        #expect(wait.run(timeout: .milliseconds(1)) { _ in } == .timedOut)
    }

    @Test func aGuestIsTriedAgainAfterAWhile() {
        let guest = FakeGuest(reads: false)
        defer { guest.stop() }
        let input = input(to: guest, acceptTimeout: .milliseconds(20), retryDelay: .milliseconds(20))
        queue.sync {
            #expect(!input.touch(.down, at: point, edge: .none, display: 1))
            usleep(40_000)
            #expect(!input.touch(.down, at: point, edge: .none, display: 1))
        }
        #expect(guest.connects == 2)
    }

    @Test func aLostConnectionTakesNoMovesWithoutTheirDown() async {
        let guest = FakeGuest()
        defer { guest.stop() }
        let input = input(to: guest)
        queue.sync { #expect(input.touch(.down, at: point, edge: .none, display: 1)) }
        guest.dropConnections()
        await waitUntil { queue.sync { !input.touch(.move, at: point, edge: .none, display: 1) } }
        let taken = guest.taken.count
        queue.sync {
            #expect(!input.touch(.up, at: point, edge: .none, display: 1))
            #expect(input.touch(.down, at: point, edge: .none, display: 1))
        }
        #expect(guest.connects == 2)
        await waitUntil { guest.taken.count == taken + 1 }
        #expect(guest.taken.last?["eventType"] == 0)
    }

    @Test func aButtonGoesDownAndUp() async {
        let guest = FakeGuest()
        defer { guest.stop() }
        let input = input(to: guest)
        queue.sync {
            #expect(!input.press(SimulatorButton.power.usage, .up))
            #expect(input.press(SimulatorButton.power.usage, .down))
            #expect(input.press(SimulatorButton.power.usage, .up))
        }
        await waitUntil { guest.taken.count == 2 }
        #expect(guest.taken == [
            ["usagePage": 0x0C, "usageCode": 0x30, "state": 1], ["usagePage": 0x0C, "usageCode": 0x30, "state": 2],
        ])
    }
}
