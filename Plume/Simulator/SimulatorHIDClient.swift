// Derived from serve-sim (https://github.com/EvanBacon/serve-sim), Copyright Evan Bacon,
// licensed under the Apache License, Version 2.0 (see serve-sim-LICENSE.txt). Modified for Plume.

import CoreGraphics
import Darwin
import Foundation
import ObjectiveC
import Synchronization
import XPC

nonisolated enum SimulatorTouchPhase: Sendable, Hashable {
    case down
    case move
    case up
}

/// Which screen edge a touch starts a system gesture from, such as the home indicator swipe.
nonisolated enum SimulatorTouchEdge: UInt32, Sendable, Hashable {
    case none = 0
    case top = 1
    case left = 2
    case bottom = 3
    case right = 4

    /// The natural-orientation edge that is at the bottom of an interface turned by `rotation`.
    init(bottomOf rotation: DeviceRotation) {
        switch rotation {
        case .portrait: self = .bottom
        case .landscape: self = .left
        case .reversePortrait: self = .top
        case .reverseLandscape: self = .right
        }
    }
}

nonisolated enum SimulatorKeyPhase: Sendable, Hashable {
    case down
    case up

    fileprivate var indigoDirection: UInt32 { self == .down ? 1 : 2 }
}

nonisolated enum SimulatorButton: Sendable, Hashable, CaseIterable {
    /// Sleep/wake, which a Face ID iPhone calls the side button.
    case power
    case volumeUp
    case volumeDown

    static let usagePage: UInt32 = 0x0C

    /// From DeviceKit's chrome.json.
    var usage: UInt32 {
        switch self {
        case .power: 0x30
        case .volumeUp: 0xE9
        case .volumeDown: 0xEA
        }
    }
}

/// A foldable's hardware button. Its guest ignores the Indigo ones.
nonisolated enum SimulatorButtonMessage {
    static func make(_ button: SimulatorButton, _ phase: SimulatorKeyPhase) -> xpc_object_t {
        let payload = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(payload, "usagePage", UInt64(SimulatorButton.usagePage))
        xpc_dictionary_set_uint64(payload, "usageCode", UInt64(button.usage))
        xpc_dictionary_set_uint64(payload, "state", phase == .down ? 1 : 2)
        return SimulatorGuestService.button.message(payload)
    }
}

/// A touch on one of a foldable's screens. Its cover takes no Indigo touch: the guest either drops one
/// or crashes on it.
nonisolated enum SimulatorDigitizerMessage {
    /// `display` is the screen's `screenID`.
    static func make(_ phase: SimulatorTouchPhase, at point: CGPoint, edge: SimulatorTouchEdge, display: UInt32) -> xpc_object_t {
        let location = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_double(location, "x", point.x)
        xpc_dictionary_set_double(location, "y", point.y)
        let payload = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_value(payload, "pointOne", location)
        xpc_dictionary_set_uint64(payload, "eventType", eventType(of: phase))
        xpc_dictionary_set_uint64(payload, "edge", UInt64(edge.rawValue))
        xpc_dictionary_set_uint64(payload, "target", UInt64(display))
        return SimulatorGuestService.digitizer.message(payload)
    }

    private static func eventType(of phase: SimulatorTouchPhase) -> UInt64 {
        switch phase {
        case .down: 0
        case .move: 1
        case .up: 2
        }
    }
}

/// Which of a foldable's screens a touch goes to: the one it began on, though a fold may swap them.
nonisolated struct SimulatorTouchedDisplay {
    private var began: UInt32?

    mutating func display(for phase: SimulatorTouchPhase, shown: UInt32?) -> UInt32? {
        if phase == .down { began = shown }
        defer { if phase == .up { began = nil } }
        return began ?? shown
    }
}

/// Keeps the time between a touch's events when its first one waited for the guest, since iOS ignores
/// a tap that ends as it begins.
nonisolated struct SimulatorTouchPace {
    private var lag: UInt64 = 0

    mutating func began(asked: DispatchTime, sent: DispatchTime) {
        lag = sent.uptimeNanoseconds - min(asked.uptimeNanoseconds, sent.uptimeNanoseconds)
    }

    /// When to send a later event of the touch.
    func due(asked: DispatchTime) -> DispatchTime {
        DispatchTime(uptimeNanoseconds: asked.uptimeNanoseconds + lag)
    }
}

/// What `SimulatorHIDClient` needs from a simulator, so tests can stand in for one.
nonisolated protocol SimulatorInputDevice: AnyObject, Sendable {
    var udid: String { get }
    var name: String { get }
    var isBooted: Bool { get }
    var bootIdentity: Date? { get }
    var isFoldable: Bool { get }
    func connect(to service: SimulatorGuestService, onLost: @escaping @Sendable () -> Void) throws -> xpc_connection_t
    /// SimulatorKit's `SimDeviceLegacyHIDClient`.
    func makeIndigoClient() throws -> NSObject
    func launchSpringBoard() throws
}

/// Sends touches, keys and hardware buttons to a booted simulator as Indigo HID messages, the way
/// Simulator.app does, through SimulatorKit's `SimDeviceLegacyHIDClient`.
///
/// Every call returns at once and runs in order on a private queue. The client doesn't survive the
/// device shutting down, so a send that fails with a disconnect rebuilds it before the next one.
///
/// `@unchecked Sendable`: all state lives on `queue`.
nonisolated final class SimulatorHIDClient: @unchecked Sendable {
    static let legacyClientClassName = "_TtC12SimulatorKit24SimDeviceLegacyHIDClient"

    /// The digitizer, which also takes arbitrary (page, usage) buttons.
    private static let digitizerTarget: UInt32 = 0x32
    private static let keyboardUsagePage: UInt32 = 0x07
    private static let pressDuration: useconds_t = 50_000

    typealias MouseFunc = @convention(c) (
        UnsafePointer<CGPoint>, UnsafePointer<CGPoint>?, UInt32, Int32, CGFloat, CGFloat, UInt32
    ) -> UnsafeMutableRawPointer?
    typealias HIDArbitraryFunc = @convention(c) (UInt32, UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?
    typealias KeyboardFunc = @convention(c) (UInt32, UInt32) -> UnsafeMutableRawPointer?
    typealias DigitalCrownFunc = @convention(c) (Double) -> UnsafeMutableRawPointer?
    typealias SendFunc = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer, ObjCBool, AnyObject?, AnyObject?) -> Void

    /// SimulatorKit's Indigo message builders.
    struct Functions {
        let mouse: MouseFunc
        let hidArbitrary: HIDArbitraryFunc?
        let keyboard: KeyboardFunc?
        let digitalCrown: DigitalCrownFunc?
    }

    fileprivate static let sendSelector = NSSelectorFromString("sendWithMessage:freeWhenDone:completionQueue:completion:")

    private let device: any SimulatorInputDevice
    private let functions: Functions
    private let onDeviceGone: @Sendable () -> Void
    private let queue = DispatchQueue(label: "com.ryanmoelter.Plume.simulator-hid", qos: .userInteractive)
    private var client: NSObject?
    private var completion: AnyObject?
    private var guestServices: [SimulatorGuestService: (id: UUID, connection: xpc_connection_t)] = [:]
    private let isFoldable: Bool
    private var touchedDisplay = SimulatorTouchedDisplay()
    private var touchPace = SimulatorTouchPace()
    private let capsLock: SimulatorGuestCapsLock
    private var needsReconnect = false
    private var closed = false

    /// Fails when the device isn't booted or this Xcode lacks the Indigo entry points. A send that
    /// finds the device no longer booted calls `onDeviceGone`, on a private queue.
    init(
        device: any SimulatorInputDevice, functions: Functions? = nil, capsLock: SimulatorGuestCapsLock = .shared,
        onDeviceGone: @escaping @Sendable () -> Void = {}
    ) throws {
        self.device = device
        self.capsLock = capsLock
        self.onDeviceGone = onDeviceGone
        isFoldable = device.isFoldable
        self.functions = try functions ?? Functions()
        client = try device.makeIndigoClient()
    }

    /// `point` is 0–1 in the device's natural orientation, top-left origin. `display` is the shown
    /// screen of a foldable, nil for any other device.
    func touch(_ phase: SimulatorTouchPhase, at point: CGPoint, edge: SimulatorTouchEdge = .none, display: UInt32?) {
        let asked = DispatchTime.now()
        queue.async { [self] in
            if phase != .down {
                let (due, now) = (touchPace.due(asked: asked), DispatchTime.now())
                if due > now { usleep(useconds_t((due.uptimeNanoseconds - now.uptimeNanoseconds) / 1000)) }
            }
            sendTouch(phase, at: point, edge: edge, display: display)
            if phase == .down { touchPace.began(asked: asked, sent: .now()) }
        }
    }

    func key(_ phase: SimulatorKeyPhase, usage: UInt32) {
        queue.async { [self] in sendKey(phase, usage: usage) }
    }

    /// Types characters that have a US-keyboard key, skipping the rest, up to
    /// `SimulatorKeyboardUsage.pasteLimit` characters.
    func type(_ text: String) {
        queue.async { [self] in
            if !text.dropFirst(SimulatorKeyboardUsage.pasteLimit).isEmpty {
                EmulatorLog.info("simulator \(device.name): typing only the first \(SimulatorKeyboardUsage.pasteLimit) characters of a paste")
            }
            capsLock.withState(udid: device.udid, boot: device.bootIdentity) { isOn in
                for event in SimulatorKeyboardUsage.keyEvents(typing: text, capsLockOn: isOn) {
                    sendKey(event.phase, usage: event.usage)
                }
            }
        }
    }

    /// Toggles the guest's Caps Lock when it differs from `on`, by `SimulatorGuestCapsLock`.
    func setCapsLock(_ on: Bool) {
        queue.async { [self] in
            capsLock.withState(udid: device.udid, boot: device.bootIdentity) { isOn in
                guard on != isOn else { return }
                if sendKey(.down, usage: SimulatorKeyboardUsage.capsLock) { isOn = on }
                sendKey(.up, usage: SimulatorKeyboardUsage.capsLock)
            }
        }
    }

    /// A down and an up, never one alone: holding `.power` down invokes Siri on a Face ID iPhone,
    /// as on hardware.
    func press(_ button: SimulatorButton) {
        queue.async { [self] in
            sendButton(button, .down)
            usleep(Self.pressDuration)
            sendButton(button, .up)
        }
    }

    /// Relaunches SpringBoard, which leaves an app but does nothing while SpringBoard is frontmost
    /// (Search, a later home page); `swipeHome()` covers those. watchOS has no SpringBoard, so on a
    /// watch this fails, and only logs.
    func launchSpringBoard() {
        // Blocks on CoreSimulator, so it stays off the input queue.
        let device = device
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try device.launchSpringBoard()
            } catch {
                EmulatorLog.error("simulator \(device.name): Home did nothing: \(error.localizedDescription)")
            }
        }
    }

    /// The home indicator swipe on a device without a home button, from the bottom of the interface.
    func swipeHome(interfaceRotation: DeviceRotation, display: UInt32?) {
        queue.async { [self] in
            let edge = SimulatorTouchEdge(bottomOf: interfaceRotation)
            func point(_ y: Double) -> CGPoint {
                DeviceCoordinateMapper.naturalPoint(for: CGPoint(x: 0.5, y: y), rotation: interfaceRotation)
            }
            let start = 0.95, end = 0.35, steps = 10
            // App Nap stretches the sleeps in a background app, and iOS reads a slow swipe as the app switcher.
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Home swipe")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            sendTouch(.down, at: point(start), edge: edge, display: display)
            for step in 1...steps {
                usleep(16_000)
                sendTouch(.move, at: point(start + (end - start) * Double(step) / Double(steps)), edge: edge, display: display)
            }
            sendTouch(.up, at: point(end), edge: edge, display: display)
        }
    }

    /// A watch's Digital Crown; `delta` matches SimulatorKit's scroll-wheel units.
    func rotateDigitalCrown(by delta: Double) {
        guard delta.isFinite, delta != 0 else { return }
        queue.async { [self] in
            guard let message = functions.digitalCrown?(delta) else { return }
            send(message)
        }
    }

    /// Calls already queued still run; later ones are dropped.
    func close() {
        queue.async { [self] in
            closed = true
            client = nil
            for (_, connection) in guestServices.values {
                // Cancelling drops messages not yet sent.
                xpc_connection_send_barrier(connection) { xpc_connection_cancel(connection) }
            }
            guestServices = [:]
            completion = nil
        }
    }

    // MARK: - On queue

    private func sendTouch(_ phase: SimulatorTouchPhase, at point: CGPoint, edge: SimulatorTouchEdge, display: UInt32?) {
        var point = CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
        if isFoldable {
            // No frame has told which screen is shown yet, and Indigo reaches only the inner one.
            guard let display = touchedDisplay.display(for: phase, shown: display) else { return }
            send(SimulatorDigitizerMessage.make(phase, at: point, edge: edge, display: display), to: .digitizer)
            return
        }
        // The builder rejects a dragged event type, so a move is another down at the new point.
        let eventType: Int32 = phase == .up ? 2 : 1
        // A 1×1 size makes the point its own ratio, as Simulator.app passes it.
        guard let message = functions.mouse(&point, nil, Self.digitizerTarget, eventType, 1, 1, edge.rawValue) else { return }
        send(message)
    }

    /// An iOS 27 guest ignores `IndigoHIDMessageForKeyboardArbitrary` but takes the same usage on
    /// the keyboard page sent to the digitizer, so that builder is only the fallback.
    @discardableResult
    private func sendKey(_ phase: SimulatorKeyPhase, usage: UInt32) -> Bool {
        let message = functions.hidArbitrary?(Self.digitizerTarget, Self.keyboardUsagePage, usage, phase.indigoDirection)
            ?? functions.keyboard?(usage, phase.indigoDirection)
        guard let message else { return false }
        return send(message)
    }

    /// An iOS 27 guest ignores `IndigoHIDMessageForButton` for power, and its Siri source crashes
    /// the guest's backboardd, so buttons go as their consumer page usages sent to the digitizer.
    private func sendButton(_ button: SimulatorButton, _ phase: SimulatorKeyPhase) {
        if isFoldable { return send(SimulatorButtonMessage.make(button, phase), to: .button) }
        let message = functions.hidArbitrary?(Self.digitizerTarget, SimulatorButton.usagePage, button.usage, phase.indigoDirection)
        if let message { send(message) }
    }

    /// Hands `message` to the client, which frees it; frees it here when there is no client.
    /// Whether it was handed over, not whether the guest took it.
    @discardableResult
    private func send(_ message: UnsafeMutableRawPointer) -> Bool {
        guard let client = currentClient(), let imp = simulatorImplementation(of: Self.sendSelector, in: object_getClass(client)) else {
            free(message)
            return false
        }
        unsafeBitCast(imp, to: SendFunc.self)(client, Self.sendSelector, message, true, queue, completionBlock())
        return true
    }

    /// Blocks on a new connection until the guest has read `message`, since anything sent before it
    /// accepts the connection arrives in one burst: a swipe with no speed, or a tap with no length.
    private func send(_ message: xpc_object_t, to service: SimulatorGuestService) {
        guard !closed else { return }
        if let (_, connection) = guestServices[service] { return xpc_connection_send_message(connection, message) }
        do {
            let connection = try connect(to: service)
            let isTaken = Mutex(false)
            let read = DispatchSemaphore(value: 0)
            simulatorSend(message, on: connection) { taken in
                isTaken.withLock { $0 = taken }
                read.signal()
            }
            guard read.wait(timeout: .now() + SimulatorGuestService.acceptTimeout) == .success, isTaken.withLock({ $0 }) else {
                guestServices[service] = nil
                xpc_connection_cancel(connection)
                throw SimulatorNativeError("its input service didn't answer")
            }
        } catch {
            EmulatorLog.error("simulator \(device.name): input did nothing: \(error.localizedDescription)")
            if !device.isBooted { deviceGone() }
        }
    }

    private func connect(to service: SimulatorGuestService) throws -> xpc_connection_t {
        let id = UUID()
        let connection = try device.connect(to: service) { [weak self] in
            guard let self else { return }
            queue.async { [self] in
                // A late loss must not drop the connection that replaced it.
                if guestServices[service]?.id == id { guestServices[service] = nil }
            }
        }
        guestServices[service] = (id, connection)
        return connection
    }

    private func currentClient() -> NSObject? {
        guard !closed else { return nil }
        if needsReconnect || client == nil {
            client = try? device.makeIndigoClient()
            needsReconnect = client == nil
            if client == nil, !device.isBooted { deviceGone() }
        }
        return client
    }

    private func completionBlock() -> AnyObject {
        if let completion { return completion }
        // Not awaited: waiting would add the guest's round trip to every send.
        let block: @convention(block) (NSError?) -> Void = { [weak self] error in
            guard let self, error != nil else { return }
            needsReconnect = true
            if !device.isBooted { deviceGone() }
        }
        completion = block as AnyObject
        return block as AnyObject
    }

    private func deviceGone() {
        capsLock.reset(udid: device.udid)
        onDeviceGone()
    }
}

nonisolated extension SimulatorHIDClient.Functions {
    private typealias Client = SimulatorHIDClient

    init() throws {
        func symbol<T>(_ name: String, as type: T.Type) -> T? {
            dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: type) }
        }
        guard let mouse = symbol("IndigoHIDMessageForMouseNSEvent", as: Client.MouseFunc.self) else {
            throw SimulatorNativeError("IndigoHIDMessageForMouseNSEvent is missing from SimulatorKit")
        }
        self.mouse = mouse
        hidArbitrary = symbol("IndigoHIDMessageForHIDArbitrary", as: Client.HIDArbitraryFunc.self)
        keyboard = symbol("IndigoHIDMessageForKeyboardArbitrary", as: Client.KeyboardFunc.self)
        digitalCrown = symbol("IndigoHIDMessageForDigitalCrownEvent", as: Client.DigitalCrownFunc.self)
    }
}

nonisolated extension SimulatorDevice: SimulatorInputDevice {
    var isFoldable: Bool { screens.isFoldable }

    func makeIndigoClient() throws -> NSObject {
        guard isBooted else {
            throw SimulatorNativeError("\(name) isn't booted (state: \(stateString))")
        }
        guard let clientClass: AnyClass = NSClassFromString(SimulatorHIDClient.legacyClientClassName) else {
            throw SimulatorNativeError("SimDeviceLegacyHIDClient is missing from SimulatorKit")
        }
        let selector = NSSelectorFromString("initWithDevice:error:")
        guard let imp = simulatorImplementation(of: selector, in: clientClass),
              simulatorImplementation(of: SimulatorHIDClient.sendSelector, in: clientClass) != nil
        else {
            throw SimulatorNativeError("SimDeviceLegacyHIDClient can't be created on this Xcode")
        }
        typealias InitFunc = @convention(c) (AnyObject, Selector, AnyObject, AutoreleasingUnsafeMutablePointer<NSError?>) -> AnyObject?
        var error: NSError?
        let client = unsafeBitCast(imp, to: InitFunc.self)(clientClass.alloc(), selector, object, &error)
        if let error { throw SimulatorNativeError("Couldn't connect to \(name)'s HID: \(error.localizedDescription)") }
        guard let client = client as? NSObject else {
            throw SimulatorNativeError("Couldn't connect to \(name)'s HID")
        }
        return client
    }
}
