// Derived from serve-sim (https://github.com/EvanBacon/serve-sim), Copyright Evan Bacon,
// licensed under the Apache License, Version 2.0 (see serve-sim-LICENSE.txt). Modified for Plume.

import CoreGraphics
import Darwin
import Foundation
import ObjectiveC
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

    /// From DeviceKit's chrome.json.
    var usage: SimulatorUsage {
        switch self {
        case .power: SimulatorUsage(page: SimulatorUsage.consumerPage, code: 0x30)
        case .volumeUp: SimulatorUsage(page: SimulatorUsage.consumerPage, code: 0xE9)
        case .volumeDown: SimulatorUsage(page: SimulatorUsage.consumerPage, code: 0xEA)
        }
    }
}

/// A USB HID usage: a key or a hardware button.
nonisolated struct SimulatorUsage: Hashable, Sendable {
    static let keyboardPage: UInt32 = 0x07
    static let consumerPage: UInt32 = 0x0C

    let page: UInt32
    let code: UInt32
}

/// A key or a hardware button for `dtuhidd`, whose button service takes both.
nonisolated enum SimulatorUsageMessage {
    static func make(_ usage: SimulatorUsage, _ phase: SimulatorKeyPhase) -> xpc_object_t {
        let payload = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(payload, "usagePage", UInt64(usage.page))
        xpc_dictionary_set_uint64(payload, "usageCode", UInt64(usage.code))
        xpc_dictionary_set_uint64(payload, "state", phase == .down ? 1 : 2)
        return SimulatorGuestService.button.message(payload)
    }
}

/// A touch for `dtuhidd`, on one of the device's screens. A foldable's cover takes no other: the guest
/// either drops an Indigo touch there or crashes on it.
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
    var inputPath: SimulatorInputPath { get }
    func connect(to service: SimulatorGuestService, onLost: @escaping @Sendable () -> Void) throws -> xpc_connection_t
    /// SimulatorKit's `SimDeviceLegacyHIDClient`.
    func makeIndigoClient() throws -> NSObject
    func launchSpringBoard() throws
}

/// Sends touches, keys and hardware buttons to a booted simulator. They go as Indigo HID messages, the
/// way Simulator.app sends them, through SimulatorKit's `SimDeviceLegacyHIDClient`, or to
/// `dtuhidd` when the guest listens to that instead.
///
/// Every call returns at once and runs in order on a private queue. The client doesn't survive the
/// device shutting down, so a send that fails with a disconnect rebuilds it before the next one.
///
/// `@unchecked Sendable`: all state lives on `queue`.
nonisolated final class SimulatorHIDClient: @unchecked Sendable {
    static let legacyClientClassName = "_TtC12SimulatorKit24SimDeviceLegacyHIDClient"

    /// The digitizer, which also takes arbitrary (page, usage) buttons.
    private static let digitizerTarget: UInt32 = 0x32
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
    private let guest: SimulatorGuestInput
    private let isFoldable: Bool
    private var gesturePaths = SimulatorGesturePaths()
    private var indigoTouch: (point: CGPoint, edge: SimulatorTouchEdge)?
    private var indigoUsages: Set<SimulatorUsage> = []
    private var dropsTouch = false
    private var touchPace = SimulatorTouchPace()
    private let capsLock: SimulatorGuestCapsLock
    private var typesCapitals = false
    private var needsReconnect = false
    private var closed = false

    /// Fails when the device isn't booted or this Xcode lacks the Indigo entry points. A send that
    /// finds the device no longer booted calls `onDeviceGone`, on a private queue.
    init(
        device: any SimulatorInputDevice, functions: Functions? = nil, capsLock: SimulatorGuestCapsLock = .shared,
        acceptTimeout: DispatchTimeInterval = SimulatorGuestService.acceptTimeout,
        onDeviceGone: @escaping @Sendable () -> Void = {}
    ) throws {
        self.device = device
        self.capsLock = capsLock
        self.onDeviceGone = onDeviceGone
        isFoldable = device.isFoldable
        guest = SimulatorGuestInput(
            queue: queue, acceptTimeout: acceptTimeout, connect: device.connect(to:onLost:),
            onFailure: { [capsLock] error in
                EmulatorLog.error("simulator \(device.name): input did nothing: \(error.localizedDescription)")
                if !device.isBooted { Self.deviceGone(device, capsLock, onDeviceGone) }
            })
        self.functions = try functions ?? Functions()
        client = try device.makeIndigoClient()
    }

    /// `point` is 0–1 in the device's natural orientation, top-left origin. `display` is the shown
    /// screen's `screenID`.
    func touch(_ phase: SimulatorTouchPhase, at point: CGPoint, edge: SimulatorTouchEdge = .none, display: UInt32?) {
        let asked = DispatchTime.now()
        queue.async { [self] in
            if phase != .down {
                if dropsTouch { return }
                let (due, now) = (touchPace.due(asked: asked), DispatchTime.now())
                if due > now { usleep(useconds_t((due.uptimeNanoseconds - now.uptimeNanoseconds) / 1000)) }
            }
            let isSent = sendTouch(phase, at: point, edge: edge, display: display)
            if phase == .down {
                dropsTouch = !isSent
                touchPace.began(asked: asked, sent: .now())
            }
        }
    }

    func key(_ phase: SimulatorKeyPhase, usage: UInt32) {
        queue.async { [self] in
            let held = gesturePaths.heldKeys
            let path = gesturePaths.path(forKey: usage, phase, current: currentPath)
            let addsShift = path == .guestDaemon && phase == .down && typesCapitals
                && SimulatorKeyboardUsage.capsLockShifts(usage, held: held)
            if addsShift, !sendKey(.down, usage: SimulatorKeyboardUsage.leftShift, by: path) { return }
            sendKey(phase, usage: usage, by: path)
            if addsShift { sendKey(.up, usage: SimulatorKeyboardUsage.leftShift, by: path) }
        }
    }

    /// Types characters that have a US-keyboard key, skipping the rest, up to
    /// `SimulatorKeyboardUsage.pasteLimit` characters. Ends at the first one that can't be sent.
    func type(_ text: String) {
        queue.async { [self] in
            if !text.dropFirst(SimulatorKeyboardUsage.pasteLimit).isEmpty {
                EmulatorLog.info("simulator \(device.name): typing only the first \(SimulatorKeyboardUsage.pasteLimit) characters of a paste")
            }
            let path = currentPath()
            // The main actor takes this lock too, so nothing may wait for the guest inside it.
            guard path == .indigo else { return sendKeys(typing: text, by: path) }
            capsLock.withState(udid: device.udid, boot: device.bootIdentity) { isOn in
                // Caps Lock would flip each letter's case.
                let wasOn = isOn
                if wasOn { toggleCapsLock(&isOn) }
                guard !isOn else { return }
                sendKeys(typing: text, by: path)
                if wasOn { toggleCapsLock(&isOn) }
            }
        }
    }

    /// Toggles the guest's Caps Lock when it differs from `on`, by `SimulatorGuestCapsLock`. A guest
    /// ignores Caps Lock from `dtuhidd`, so `key` types its letters with Shift instead.
    func setCapsLock(_ on: Bool) {
        queue.async { [self] in
            typesCapitals = on
            guard currentPath() == .indigo else { return }
            capsLock.withState(udid: device.udid, boot: device.bootIdentity) { isOn in
                if on != isOn { toggleCapsLock(&isOn) }
            }
        }
    }

    /// A down and an up, never one alone: holding `.power` down invokes Siri on a Face ID iPhone,
    /// as on hardware.
    func press(_ button: SimulatorButton) {
        queue.async { [self] in
            let path = currentPath()
            guard sendButton(button, .down, by: path) else { return }
            usleep(Self.pressDuration)
            sendButton(button, .up, by: path)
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
            guard sendTouch(.down, at: point(start), edge: edge, display: display) else { return }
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

    /// Calls already queued still run, except that none waits for the guest; later ones are dropped.
    /// Lets go of everything still held.
    func close() {
        guest.stopWaiting()
        queue.async { [self] in
            liftIndigoInput()
            closed = true
            client = nil
            guest.close()
            completion = nil
        }
    }

    // MARK: - On queue

    /// The guest keeps Indigo input held after its client goes away.
    private func liftIndigoInput() {
        if let (point, edge) = indigoTouch { sendIndigoTouch(.up, at: point, edge: edge) }
        for usage in indigoUsages.sorted(by: { ($0.page, $0.code) < ($1.page, $1.code) }) { sendIndigo(usage, .up) }
    }

    /// A foldable's cover takes no Indigo input, so a foldable always starts `dtuhidd`. On any other
    /// device that would stop Simulator.app's own input, so Plume only follows it there.
    private func currentPath() -> SimulatorInputPath { isFoldable ? .guestDaemon : device.inputPath }

    /// Ends at a key that can't be sent, since the ones after it could go without their Shift.
    private func sendKeys(typing text: String, by path: SimulatorInputPath) {
        let events = SimulatorKeyboardUsage.keyEvents(typing: text)
        var held: [UInt32] = []
        for (index, event) in events.enumerated() {
            let isSent = sendKey(
                event.phase, usage: event.usage, by: path, waitsUntilRead: path == .guestDaemon && index == events.indices.last)
            if event.phase == .up {
                held.removeAll { $0 == event.usage }
            } else if isSent {
                held.append(event.usage)
            } else {
                for usage in held { sendKey(.up, usage: usage, by: path) }
                return
            }
        }
    }

    private func toggleCapsLock(_ isOn: inout Bool) {
        guard sendKey(.down, usage: SimulatorKeyboardUsage.capsLock, by: .indigo) else { return }
        isOn.toggle()
        sendKey(.up, usage: SimulatorKeyboardUsage.capsLock, by: .indigo)
    }

    /// Whether it was sent.
    @discardableResult
    private func sendTouch(_ phase: SimulatorTouchPhase, at point: CGPoint, edge: SimulatorTouchEdge, display: UInt32?) -> Bool {
        let point = CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
        if gesturePaths.path(for: phase, current: currentPath) == .guestDaemon {
            return !closed && guest.touch(phase, at: point, edge: edge, display: display)
        }
        return sendIndigoTouch(phase, at: point, edge: edge)
    }

    @discardableResult
    private func sendIndigoTouch(_ phase: SimulatorTouchPhase, at point: CGPoint, edge: SimulatorTouchEdge) -> Bool {
        var ratio = point
        // The builder rejects a dragged event type, so a move is another down at the new point.
        let eventType: Int32 = phase == .up ? 2 : 1
        // A 1×1 size makes the point its own ratio, as Simulator.app passes it.
        guard let message = functions.mouse(&ratio, nil, Self.digitizerTarget, eventType, 1, 1, edge.rawValue),
              send(message) else { return false }
        indigoTouch = phase == .up ? nil : (point, edge)
        return true
    }

    @discardableResult
    private func sendKey(_ phase: SimulatorKeyPhase, usage: UInt32, by path: SimulatorInputPath, waitsUntilRead: Bool = false) -> Bool {
        let usage = SimulatorUsage(page: SimulatorUsage.keyboardPage, code: usage)
        if path == .guestDaemon { return !closed && guest.press(usage, phase, waitsUntilRead: waitsUntilRead) }
        return sendIndigo(usage, phase)
    }

    @discardableResult
    private func sendButton(_ button: SimulatorButton, _ phase: SimulatorKeyPhase, by path: SimulatorInputPath) -> Bool {
        if path == .guestDaemon { return !closed && guest.press(button.usage, phase) }
        return sendIndigo(button.usage, phase)
    }

    /// An iOS 27 guest ignores `IndigoHIDMessageForKeyboardArbitrary` but takes the same usage on
    /// the keyboard page sent to the digitizer, so that builder is only the fallback. It ignores
    /// `IndigoHIDMessageForButton` for power too, whose Siri source crashes the guest's backboardd.
    @discardableResult
    private func sendIndigo(_ usage: SimulatorUsage, _ phase: SimulatorKeyPhase) -> Bool {
        let message = functions.hidArbitrary?(Self.digitizerTarget, usage.page, usage.code, phase.indigoDirection)
            ?? (usage.page == SimulatorUsage.keyboardPage ? functions.keyboard?(usage.code, phase.indigoDirection) : nil)
        guard let message, send(message) else { return false }
        if phase == .down { indigoUsages.insert(usage) } else { indigoUsages.remove(usage) }
        return true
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

    private func deviceGone() { Self.deviceGone(device, capsLock, onDeviceGone) }

    private static func deviceGone(_ device: any SimulatorInputDevice, _ capsLock: SimulatorGuestCapsLock, _ onDeviceGone: () -> Void) {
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
