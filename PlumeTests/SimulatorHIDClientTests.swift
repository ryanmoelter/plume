import CoreGraphics
import Foundation
import os
import Testing
import XPC

@testable import Plume

/// An Indigo message as the fake builders below write it.
private nonisolated struct IndigoMessage: Equatable {
    var isTouch: Bool
    /// A touch's event type, 1 down or moved and 2 up, or a key's or button's direction, 1 down and 2 up.
    var phase: UInt32
    var usage: UInt32 = 0
    var x: CGFloat = 0

    static func touch(_ phase: UInt32, x: CGFloat) -> Self { Self(isTouch: true, phase: phase, x: x) }
    static func key(_ usage: UInt32, _ phase: UInt32) -> Self { Self(isTouch: false, phase: phase, usage: usage) }

    var allocated: UnsafeMutableRawPointer {
        let memory = malloc(MemoryLayout<Self>.size)!
        memory.storeBytes(of: self, as: Self.self)
        return memory
    }

    static let builders = SimulatorHIDClient.Functions(
        mouse: { point, _, _, type, _, _, _ in IndigoMessage.touch(UInt32(type), x: point.pointee.x).allocated },
        hidArbitrary: { _, _, usage, direction in IndigoMessage.key(usage, direction).allocated },
        keyboard: nil, digitalCrown: nil)
}

/// A booted simulator without SimulatorKit. It is its own Indigo client.
private nonisolated final class FakeSimulator: NSObject, SimulatorInputDevice, @unchecked Sendable {
    let guest: FakeGuest
    let isFoldable: Bool
    private let lock = NSLock()
    private var path: SimulatorInputPath
    private var messages: [IndigoMessage] = []
    private var failures = 0
    private var attempts: [SimulatorGuestService] = []
    private var failedConnects = 0

    init(_ path: SimulatorInputPath, isFoldable: Bool = false, guest: FakeGuest = FakeGuest()) {
        self.path = path
        self.isFoldable = isFoldable
        self.guest = guest
    }

    let udid = "FAKE"
    let name = "Fake"
    let isBooted = true
    let bootIdentity: Date? = Date(timeIntervalSince1970: 0)

    var inputPath: SimulatorInputPath {
        get { lock.withLock { path } }
        set { lock.withLock { path = newValue } }
    }

    var indigo: [IndigoMessage] { lock.withLock { messages } }

    func connect(to service: SimulatorGuestService, onLost: @escaping @Sendable () -> Void) throws -> xpc_connection_t {
        try lock.withLock {
            attempts.append(service)
            if failedConnects > 0 {
                failedConnects -= 1
                throw SimulatorNativeError("no service")
            }
        }
        return guest.connect(service, onLost: onLost)
    }

    /// The services asked for, whether or not they were there.
    var connects: [SimulatorGuestService] { lock.withLock { attempts } }

    /// How many times in a row a service can't be reached.
    func failNextConnects(_ count: Int) { lock.withLock { failedConnects = count } }

    /// How many times in a row a client can't be made.
    func failNextClients(_ count: Int) { lock.withLock { failures = count } }

    func makeIndigoClient() throws -> NSObject {
        try lock.withLock {
            if failures > 0 {
                failures -= 1
                throw SimulatorNativeError("no client")
            }
            return self
        }
    }

    func launchSpringBoard() throws {}

    @objc(sendWithMessage:freeWhenDone:completionQueue:completion:)
    func send(_ message: UnsafeMutableRawPointer, freeWhenDone: Bool, queue: AnyObject?, completion: ((NSError?) -> Void)?) {
        let isGone = lock.withLock {
            messages.append(message.load(as: IndigoMessage.self))
            return failures > 0
        }
        free(message)
        // As after the device went away: the next send makes a new client.
        if isGone { completion?(NSError(domain: "test", code: 1)) }
    }
}

/// Covers which way input goes, by Indigo or `dtuhidd`, and what happens to the rest of it when a part fails.
struct SimulatorHIDClientTests {
    private let point = CGPoint(x: 0.5, y: 0.5)
    private let capsLock = SimulatorGuestCapsLock()
    private let a: UInt32 = 0x04
    private let shift: UInt32 = 0xE1
    private let option: UInt32 = 0xE2
    private let caps: UInt32 = 0x39

    private func client(for simulator: FakeSimulator) throws -> SimulatorHIDClient {
        // No wait may run out while a loaded test run keeps a test from resuming.
        try SimulatorHIDClient(device: simulator, functions: IndigoMessage.builders, capsLock: capsLock, acceptTimeout: .seconds(250))
    }

    private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<2_000 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Timed out waiting for a condition", sourceLocation: sourceLocation)
    }

    /// Each key's usage, positive as it goes down and negative as it comes up.
    private func keys(_ guest: FakeGuest) -> [Int] {
        guest.taken.compactMap { message in
            message["usageCode"].map { message["state"] == 1 ? Int($0) : -Int($0) }
        }
    }

    private func tapKey(_ usage: UInt32, on client: SimulatorHIDClient) {
        client.key(.down, usage: usage)
        client.key(.up, usage: usage)
    }

    @Test func aTouchWhoseDownWasNotSentIsDroppedWhole() async throws {
        let simulator = FakeSimulator(.indigo)
        defer { simulator.guest.stop() }
        let client = try client(for: simulator)
        simulator.failNextClients(1)
        client.key(.down, usage: a)
        client.touch(.down, at: point, display: 1)
        client.touch(.move, at: point, display: 1)
        client.touch(.up, at: point, display: 1)
        client.touch(.down, at: CGPoint(x: 0.7, y: 0.5), display: 1)
        await waitUntil { simulator.indigo.contains(.touch(1, x: 0.7)) }
        #expect(simulator.indigo.filter(\.isTouch) == [.touch(1, x: 0.7)])
    }

    @Test func aButtonWhoseDownWasNotSentSendsNoUp() async throws {
        let simulator = FakeSimulator(.indigo)
        defer { simulator.guest.stop() }
        let client = try client(for: simulator)
        simulator.failNextClients(1)
        client.key(.down, usage: a)
        client.press(.power)
        client.press(.volumeUp)
        await waitUntil { simulator.indigo.count == 3 }
        #expect(simulator.indigo == [.key(a, 1), .key(0xE9, 1), .key(0xE9, 2)])
    }

    @Test(arguments: [(SimulatorInputPath.indigo, false), (.guestDaemon, false), (.indigo, true)])
    func inputGoesTheWayTheGuestListensAndAlwaysToAFoldablesDaemon(path: SimulatorInputPath, isFoldable: Bool) async throws {
        let simulator = FakeSimulator(path, isFoldable: isFoldable)
        defer { simulator.guest.stop() }
        let client = try client(for: simulator)
        client.touch(.down, at: point, display: 1)
        client.touch(.up, at: point, display: 1)
        tapKey(a, on: client)
        client.press(.power)
        client.type("b")
        await waitUntil { simulator.indigo.count + simulator.guest.taken.count == 8 }
        let isIndigo = path == .indigo && !isFoldable
        #expect(simulator.indigo.count == (isIndigo ? 8 : 0))
        #expect(simulator.guest.taken.count == (isIndigo ? 0 : 8))
    }

    @Test func capsLockThroughTheDaemonPutsShiftAroundALetter() async throws {
        let simulator = FakeSimulator(.guestDaemon)
        defer { simulator.guest.stop() }
        let client = try client(for: simulator)
        client.setCapsLock(true)
        tapKey(a, on: client)
        client.key(.down, usage: option)
        tapKey(a, on: client)
        client.key(.up, usage: option)
        client.type("a")
        client.setCapsLock(false)
        tapKey(a, on: client)
        let (a, shift, option) = (Int(a), Int(shift), Int(option))
        await waitUntil { keys(simulator.guest).count == 12 }
        #expect(keys(simulator.guest) == [shift, a, -shift, -a, option, a, -a, -option, a, -a, a, -a])
        #expect(simulator.indigo.isEmpty)
    }

    @Test func capsLockThroughIndigoIsTheGuestsOwn() async throws {
        let simulator = FakeSimulator(.indigo)
        defer { simulator.guest.stop() }
        let client = try client(for: simulator)
        client.setCapsLock(true)
        client.setCapsLock(true)
        tapKey(a, on: client)
        client.type("a")
        await waitUntil { simulator.indigo.count == 10 }
        let toggle: [IndigoMessage] = [.key(caps, 1), .key(caps, 2)]
        let letter: [IndigoMessage] = [.key(a, 1), .key(a, 2)]
        #expect(simulator.indigo == toggle + letter + toggle + letter + toggle)
    }

    /// The guest turns its own Caps Lock off as `dtuhidd` starts.
    @Test func capsLockSurvivesTheGuestSwitchingToTheDaemon() async throws {
        let simulator = FakeSimulator(.indigo)
        defer { simulator.guest.stop() }
        let client = try client(for: simulator)
        client.setCapsLock(true)
        await waitUntil { simulator.indigo.count == 2 }
        simulator.inputPath = .guestDaemon
        tapKey(a, on: client)
        client.setCapsLock(false)
        tapKey(a, on: client)
        let (a, shift) = (Int(a), Int(shift))
        await waitUntil { keys(simulator.guest).count == 6 }
        #expect(keys(simulator.guest) == [shift, a, -shift, -a, a, -a])
        #expect(simulator.indigo.count == 2)
    }

    @Test func aTouchStaysBehindAPaste() async throws {
        let simulator = FakeSimulator(.guestDaemon, guest: FakeGuest(keyTime: 5_000))
        defer { simulator.guest.stop() }
        let client = try client(for: simulator)
        // The digitizer's connection is open before the paste, so only the wait holds the touch back.
        client.touch(.down, at: point, display: 1)
        client.touch(.up, at: point, display: 1)
        client.type("aaaaaaaaaa")
        client.touch(.down, at: point, display: 1)
        await waitUntil { simulator.guest.taken.count == 23 }
        #expect(simulator.guest.taken.last?["eventType"] == 0)
        #expect(keys(simulator.guest).count == 20)
    }

    @Test func typingLeavesCapsLockFreeWhileTheGuestIsWaitedFor() async throws {
        let simulator = FakeSimulator(.guestDaemon, guest: FakeGuest(reads: false))
        defer { simulator.guest.stop() }
        let client = try client(for: simulator)
        client.type("a")
        await waitUntil { simulator.guest.hasPeer }
        let isFree = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue(label: "caps-lock").async {
            capsLock.reset(udid: simulator.udid)
            isFree.withLock { $0 = true }
        }
        await waitUntil { isFree.withLock { $0 } }
        #expect(isFree.withLock { $0 })
        client.close()
    }

    @Test func closingDuringAPastesWaitEndsThePaste() async throws {
        let simulator = FakeSimulator(.guestDaemon, guest: FakeGuest(reads: false))
        defer { simulator.guest.stop() }
        let client = try client(for: simulator)
        client.type("Hello")
        await waitUntil { simulator.guest.hasPeer }
        client.close()
        simulator.guest.startReading()
        await waitUntil { simulator.guest.hasLostPeer }
        #expect(keys(simulator.guest) == [Int(shift), -Int(shift)])
    }

    @Test func aPasteEndsAtAKeyThatIsNotTaken() async throws {
        let simulator = FakeSimulator(.guestDaemon)
        defer { simulator.guest.stop() }
        let client = try client(for: simulator)
        simulator.failNextConnects(1)
        client.type("Hello")
        client.type("A")
        await waitUntil { keys(simulator.guest).count >= 4 }
        #expect(keys(simulator.guest) == [Int(shift), Int(a), -Int(a), -Int(shift)])
        #expect(simulator.connects == [.button, .button])
    }

    @Test func aLetterWhoseCapsLockShiftIsNotTakenIsSkipped() async throws {
        let simulator = FakeSimulator(.guestDaemon)
        defer { simulator.guest.stop() }
        let client = try client(for: simulator)
        client.setCapsLock(true)
        simulator.failNextConnects(1)
        tapKey(0x05, on: client)
        tapKey(a, on: client)
        await waitUntil { keys(simulator.guest).count >= 4 }
        #expect(keys(simulator.guest) == [Int(shift), Int(a), -Int(shift), -Int(a)])
    }

    @Test func anIndigoPasteThatEndsEarlyTurnsCapsLockBackOn() async throws {
        let simulator = FakeSimulator(.indigo)
        defer { simulator.guest.stop() }
        let client = try client(for: simulator)
        client.setCapsLock(true)
        await waitUntil { simulator.indigo.count == 2 }
        // Caps Lock's own up and the first letter.
        simulator.failNextClients(2)
        client.type("ab")
        client.setCapsLock(true)
        tapKey(a, on: client)
        await waitUntil { simulator.indigo.count >= 7 }
        #expect(simulator.indigo.dropFirst(2) == [.key(caps, 1), .key(caps, 1), .key(caps, 2), .key(a, 1), .key(a, 2)])
    }

    @Test func closingLiftsWhatAnUnsentUpLeftHeld() async throws {
        let simulator = FakeSimulator(.indigo)
        defer { simulator.guest.stop() }
        let client = try client(for: simulator)
        client.touch(.down, at: point, display: 1)
        client.key(.down, usage: shift)
        await waitUntil { simulator.indigo.count == 2 }
        // The ups of the button, the touch and the key.
        simulator.failNextClients(3)
        client.press(.power)
        await waitUntil { simulator.indigo.count == 3 }
        simulator.inputPath = .guestDaemon
        client.touch(.up, at: point, display: 1)
        client.key(.up, usage: shift)
        client.close()
        await waitUntil { simulator.indigo.count == 6 }
        #expect(simulator.indigo.dropFirst(2) == [.key(0x30, 1), .touch(2, x: 0.5), .key(shift, 2), .key(0x30, 2)])
    }

    @Test(arguments: [SimulatorInputPath.indigo, .guestDaemon])
    func closingLiftsWhatIsHeld(path: SimulatorInputPath) async throws {
        let simulator = FakeSimulator(path)
        defer { simulator.guest.stop() }
        let client = try client(for: simulator)
        client.key(.down, usage: shift)
        client.key(.down, usage: a)
        client.touch(.down, at: point, display: 1)
        client.touch(.move, at: CGPoint(x: 0.7, y: 0.5), display: 1)
        await waitUntil { simulator.indigo.count + simulator.guest.taken.count == 4 }
        client.close()
        client.key(.down, usage: option)
        await waitUntil { simulator.indigo.count + simulator.guest.taken.count == 7 }
        if path == .indigo {
            #expect(simulator.indigo.suffix(3) == [.touch(2, x: 0.7), .key(a, 2), .key(shift, 2)])
        } else {
            #expect(Set(keys(simulator.guest)) == [Int(a), -Int(a), Int(shift), -Int(shift)])
            #expect(simulator.guest.taken.compactMap { $0["eventType"] } == [0, 1, 2])
        }
    }
}
