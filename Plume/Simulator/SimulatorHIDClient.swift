// Derived from serve-sim (https://github.com/EvanBacon/serve-sim), Copyright Evan Bacon,
// licensed under the Apache License, Version 2.0 (see serve-sim-LICENSE.txt). Modified for Plume.

import CoreGraphics
import Darwin
import Foundation
import ObjectiveC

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

nonisolated enum SimulatorButton: Sendable, Hashable {
    /// Sleep/wake, which a Face ID iPhone calls the side button.
    case power
    case volumeUp
    case volumeDown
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
    private static let consumerUsagePage: UInt32 = 0x0C
    private static let pressDuration: useconds_t = 50_000

    private typealias MouseFunc = @convention(c) (
        UnsafePointer<CGPoint>, UnsafePointer<CGPoint>?, UInt32, Int32, CGFloat, CGFloat, UInt32
    ) -> UnsafeMutableRawPointer?
    private typealias HIDArbitraryFunc = @convention(c) (UInt32, UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?
    private typealias KeyboardFunc = @convention(c) (UInt32, UInt32) -> UnsafeMutableRawPointer?
    private typealias DigitalCrownFunc = @convention(c) (Double) -> UnsafeMutableRawPointer?
    private typealias SendFunc = @convention(c) (AnyObject, Selector, UnsafeMutableRawPointer, ObjCBool, AnyObject?, AnyObject?) -> Void

    private struct Functions {
        let mouse: MouseFunc
        let hidArbitrary: HIDArbitraryFunc?
        let keyboard: KeyboardFunc?
        let digitalCrown: DigitalCrownFunc?

        init() throws {
            func symbol<T>(_ name: String, as type: T.Type) -> T? {
                dlsym(UnsafeMutableRawPointer(bitPattern: -2), name).map { unsafeBitCast($0, to: type) }
            }
            guard let mouse = symbol("IndigoHIDMessageForMouseNSEvent", as: MouseFunc.self) else {
                throw SimulatorNativeError("IndigoHIDMessageForMouseNSEvent is missing from SimulatorKit")
            }
            self.mouse = mouse
            hidArbitrary = symbol("IndigoHIDMessageForHIDArbitrary", as: HIDArbitraryFunc.self)
            keyboard = symbol("IndigoHIDMessageForKeyboardArbitrary", as: KeyboardFunc.self)
            digitalCrown = symbol("IndigoHIDMessageForDigitalCrownEvent", as: DigitalCrownFunc.self)
        }
    }

    private static let sendSelector = NSSelectorFromString("sendWithMessage:freeWhenDone:completionQueue:completion:")

    private let device: SimulatorDevice
    private let functions: Functions
    private let onDeviceGone: @Sendable () -> Void
    private let queue = DispatchQueue(label: "com.ryanmoelter.Plume.simulator-hid", qos: .userInteractive)
    private var client: NSObject?
    private var completion: AnyObject?
    private let capsLock: SimulatorGuestCapsLock
    private var needsReconnect = false
    private var closed = false

    /// Fails when the device isn't booted or this Xcode lacks the Indigo entry points. A send that
    /// finds the device no longer booted calls `onDeviceGone`, on a private queue.
    init(device: SimulatorDevice, capsLock: SimulatorGuestCapsLock = .shared, onDeviceGone: @escaping @Sendable () -> Void = {}) throws {
        self.device = device
        self.capsLock = capsLock
        self.onDeviceGone = onDeviceGone
        functions = try Functions()
        client = try Self.makeClient(for: device)
    }

    /// `point` is 0–1 in the device's natural orientation, top-left origin.
    func touch(_ phase: SimulatorTouchPhase, at point: CGPoint, edge: SimulatorTouchEdge = .none) {
        queue.async { [self] in sendTouch(phase, at: point, edge: edge) }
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
    func swipeHome(interfaceRotation: DeviceRotation) {
        queue.async { [self] in
            let edge = SimulatorTouchEdge(bottomOf: interfaceRotation)
            func point(_ y: Double) -> CGPoint {
                DeviceCoordinateMapper.naturalPoint(for: CGPoint(x: 0.5, y: y), rotation: interfaceRotation)
            }
            let start = 0.95, end = 0.35, steps = 10
            // App Nap stretches the sleeps in a background app, and iOS reads a slow swipe as the app switcher.
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Home swipe")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            sendTouch(.down, at: point(start), edge: edge)
            for step in 1...steps {
                usleep(16_000)
                sendTouch(.move, at: point(start + (end - start) * Double(step) / Double(steps)), edge: edge)
            }
            sendTouch(.up, at: point(end), edge: edge)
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
            completion = nil
        }
    }

    // MARK: - On queue

    private func sendTouch(_ phase: SimulatorTouchPhase, at point: CGPoint, edge: SimulatorTouchEdge) {
        // The builder rejects a dragged event type, so a move is another down at the new point.
        let eventType: Int32 = phase == .up ? 2 : 1
        var point = CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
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
    /// the guest's backboardd, so buttons go as their consumer page usages (from DeviceKit's
    /// chrome.json) sent to the digitizer.
    private func sendButton(_ button: SimulatorButton, _ phase: SimulatorKeyPhase) {
        let message: UnsafeMutableRawPointer? = switch button {
        case .power: consumerMessage(usage: 0x30, phase)
        case .volumeUp: consumerMessage(usage: 0xE9, phase)
        case .volumeDown: consumerMessage(usage: 0xEA, phase)
        }
        if let message { send(message) }
    }

    private func consumerMessage(usage: UInt32, _ phase: SimulatorKeyPhase) -> UnsafeMutableRawPointer? {
        functions.hidArbitrary?(Self.digitizerTarget, Self.consumerUsagePage, usage, phase.indigoDirection)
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
            client = try? Self.makeClient(for: device)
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

    private static func makeClient(for device: SimulatorDevice) throws -> NSObject {
        guard device.isBooted else {
            throw SimulatorNativeError("\(device.name) isn't booted (state: \(device.stateString))")
        }
        guard let clientClass: AnyClass = NSClassFromString(legacyClientClassName) else {
            throw SimulatorNativeError("SimDeviceLegacyHIDClient is missing from SimulatorKit")
        }
        let selector = NSSelectorFromString("initWithDevice:error:")
        guard let imp = simulatorImplementation(of: selector, in: clientClass),
              simulatorImplementation(of: sendSelector, in: clientClass) != nil
        else {
            throw SimulatorNativeError("SimDeviceLegacyHIDClient can't be created on this Xcode")
        }
        typealias InitFunc = @convention(c) (AnyObject, Selector, AnyObject, AutoreleasingUnsafeMutablePointer<NSError?>) -> AnyObject?
        var error: NSError?
        let client = unsafeBitCast(imp, to: InitFunc.self)(clientClass.alloc(), selector, device.object, &error)
        if let error { throw SimulatorNativeError("Couldn't connect to \(device.name)'s HID: \(error.localizedDescription)") }
        guard let client = client as? NSObject else {
            throw SimulatorNativeError("Couldn't connect to \(device.name)'s HID")
        }
        return client
    }
}
