// Derived from serve-sim (https://github.com/EvanBacon/serve-sim), Copyright Evan Bacon,
// licensed under the Apache License, Version 2.0 (see serve-sim-LICENSE.txt). Modified for Plume.

import CoreGraphics
import Foundation
import IOSurface
import ObjectiveC
import Synchronization

/// The simulator's live framebuffer, not a copy: the guest keeps drawing into it, so set it as
/// layer contents rather than reading its pixels later.
nonisolated struct SimulatorFrame: @unchecked Sendable {
    let surface: IOSurfaceRef
    /// The framebuffer keeps the device's natural orientation however it is turned.
    let pixelSize: CGSize
    /// How far to turn the framebuffer to show it as the device is held: the device's own turn and,
    /// for a foldable's inner screen, its `mounting`.
    let rotation: DeviceRotation
    /// The way up the guest draws, which stays put for an app that doesn't support `rotation`.
    let interfaceRotation: DeviceRotation
    /// How a foldable held upright shows this screen, nil for any other device.
    var mounting: DeviceRotation? = nil
    /// Nil for a device that doesn't fold, and while nothing tells which of its screens is in use.
    var isFolded: Bool? = nil
    /// The shown screen's `screenID` on a foldable, nil on any other device.
    var display: UInt32? = nil
    /// Whether `surface` is a copy, taken as a fold began, of the screen it is leaving.
    var isStill = false

    /// The way the device is held.
    var heldRotation: DeviceRotation { mounting.map { rotation.turned(by: $0.inverse) } ?? rotation }
}

/// The two orientations a display last read. A reading of nil keeps the last one.
nonisolated struct SimulatorDisplayOrientation: Equatable, Sendable {
    /// Nil from the guest's boot until its first turn.
    private(set) var physical: DeviceRotation?
    private(set) var interface: DeviceRotation = .portrait
    /// The shown screen's own on a foldable, nil on any other device.
    var mounting: DeviceRotation?

    init(physical: DeviceRotation? = nil) {
        self.physical = physical
    }

    /// How far to turn the framebuffer. A foldable's interface turns before its screens swap, so only
    /// another device's stands in for a missing `physical`.
    var rotation: DeviceRotation {
        guard let mounting else { return physical ?? interface }
        return (physical ?? .portrait).turned(by: mounting)
    }

    /// Whether either one changed.
    @discardableResult
    mutating func update(physical: DeviceRotation? = nil, interface: DeviceRotation? = nil) -> Bool {
        let last = self
        self.physical = physical ?? self.physical
        self.interface = interface ?? self.interface
        return self != last
    }
}

/// Captures a booted simulator's main screen through SimulatorKit's screen callbacks, which fire
/// when the guest renders, so an idle screen sends nothing after its first frame.
///
/// `@unchecked Sendable`: all state lives on `queue`, which is also where SimulatorKit calls back.
nonisolated final class SimulatorDisplayConnection: @unchecked Sendable {
    private static let displayPortIdentifier = "com.apple.framebuffer.display"
    /// Each `framebufferSurface` read is an XPC round trip, so frame callbacks reuse the selected
    /// surface and re-resolve only this often, or when a descriptor reports a surface change.
    private static let sourceMaxAge: TimeInterval = 1
    private static let otherDisplayRecheckInterval: TimeInterval = 0.1
    private static let foldRecheckInterval: TimeInterval = 0.05
    private static let checkInterval: DispatchTimeInterval = .seconds(1)

    private struct Source {
        let descriptor: NSObject
        let surface: IOSurfaceRef
        let display: UInt32?
        /// Whether this is known to be the screen in use.
        let isCertain: Bool
        let resolvedAt: TimeInterval
    }

    private let device: SimulatorDevice
    private let folds: SimulatorFoldMemory
    private let holdsFolds: Bool
    private let queue = DispatchQueue(label: "com.ryanmoelter.Plume.simulator-display", qos: .userInteractive)
    private let queueKey = DispatchSpecificKey<Void>()

    private var io: NSObject?
    private var screens: [SimulatorScreen] = []
    private var descriptors: [NSObject] = []
    private var callbackIDs: [ObjectIdentifier: NSUUID] = [:]
    private var source: Source?
    /// The screen last seen in use, for a guest whose boot `folds` can't tell.
    private var lastDescriptor: NSObject?
    private var onFrame: (@Sendable (SimulatorFrame) -> Void)?
    private var onEnded: (@Sendable (any Error) -> Void)?
    private var deliveredFrame = false
    private var foldRecheckQueued = false
    private var orientation = SimulatorDisplayOrientation()
    private var rotationObservation: SimulatorObservation?
    private var boot: Date?
    private var swingObservation: SimulatorSwingObservation?
    private var still: (descriptor: NSObject, surface: IOSurfaceRef)?

    /// `holdsFolds` sends a still of the screen a fold is leaving until the other one lights, since
    /// the guest shows black for up to 0.3 s between them.
    init(device: SimulatorDevice, folds: SimulatorFoldMemory = .shared, holdsFolds: Bool = false) {
        self.device = device
        self.folds = folds
        self.holdsFolds = holdsFolds
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit { stopOnQueue() }

    /// Delivers the current screen at once, then each frame the guest renders, on a private queue.
    /// The display sends nothing once the simulator leaves Booted, so `onEnded` reports that, and
    /// no frame is delivered after it.
    func start(
        onFrame: @escaping @Sendable (SimulatorFrame) -> Void,
        onEnded: @escaping @Sendable (any Error) -> Void = { _ in }
    ) throws {
        try onQueue {
            guard device.isBooted else {
                throw SimulatorNativeError("\(device.name) isn't booted (state: \(device.stateString))")
            }
            let ioSelector = NSSelectorFromString("io")
            guard device.object.responds(to: ioSelector),
                  let io = device.object.perform(ioSelector)?.takeUnretainedValue() as? NSObject
            else {
                throw SimulatorNativeError("Couldn't reach \(device.name)'s IO client")
            }
            stopOnQueue()
            self.io = io
            self.onFrame = onFrame
            self.onEnded = onEnded
            screens = device.screens
            rotationObservation = device.observePhysicalRotation(on: queue) { [weak self] in self?.updateRotation() }
            orientation = SimulatorDisplayOrientation(physical: device.physicalRotation)
            boot = device.bootIdentity
            if holdsFolds, screens.isFoldable {
                swingObservation = folds.observeSwings(udid: device.udid) { [weak self] isSwinging in
                    guard let self else { return }
                    queue.async { [self] in holdStill(isSwinging) }
                }
            }
            try wireUp()
            scheduleCheck()
        }
    }

    /// How the device is held, as a stream's first frame reports it. Blocks.
    static func currentRotation(of device: SimulatorDevice) throws -> DeviceRotation {
        try device.physicalRotation ?? firstFrame(of: device).heldRotation
    }

    /// Blocks for up to `timeLimit`.
    static func firstFrame(of device: SimulatorDevice, timeLimit: DispatchTimeInterval = .seconds(2)) throws -> SimulatorFrame {
        let display = SimulatorDisplayConnection(device: device)
        defer { display.stop() }
        let first = Mutex<SimulatorFrame?>(nil)
        let arrived = DispatchSemaphore(value: 0)
        try display.start(onFrame: { frame in
            first.withLock { $0 = $0 ?? frame }
            arrived.signal()
        })
        guard arrived.wait(timeout: .now() + timeLimit) == .success, let frame = first.withLock({ $0 }) else {
            throw SimulatorNativeError("\(device.name) hasn't drawn its screen yet")
        }
        return frame
    }

    /// Unregisters every screen callback on the display queue, without waiting for it, so a caller
    /// on any thread never blocks. A frame the queue is already delivering may still arrive; none
    /// follows the unregistering.
    func stop() {
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            stopOnQueue()
        } else {
            queue.async { [self] in stopOnQueue() }
        }
    }

    // MARK: - On queue

    private func onQueue<T>(_ work: () throws -> T) rethrows -> T {
        DispatchQueue.getSpecific(key: queueKey) != nil ? try work() : try queue.sync(execute: work)
    }

    private func stopOnQueue() {
        unregisterCallbacks()
        descriptors = []
        source = nil
        lastDescriptor = nil
        rotationObservation = nil
        swingObservation = nil
        still = nil
        io = nil
        onFrame = nil
        onEnded = nil
        deliveredFrame = false
    }

    /// Ports are created lazily, so this refreshes them first. Registering the callbacks is also
    /// what makes SimulatorKit wire the display to this client and fill in `framebufferSurface`.
    private func wireUp() throws {
        guard let io else { return }
        let updateSelector = NSSelectorFromString("updateIOPorts")
        if io.responds(to: updateSelector) { io.perform(updateSelector) }
        let found = displayDescriptors(io: io)
        guard !found.isEmpty else {
            throw SimulatorNativeError("\(device.name) has no framebuffer display")
        }
        unregisterCallbacks()
        source = nil
        descriptors = found
        for descriptor in found {
            try register(descriptor)
        }
        capture()
    }

    private func displayDescriptors(io: NSObject) -> [NSObject] {
        let ports = io.simulatorValue(forKey: "deviceIOPorts") as? [NSObject] ?? []
        let identifierSelector = NSSelectorFromString("portIdentifier")
        let descriptorSelector = NSSelectorFromString("descriptor")
        let surfaceSelector = NSSelectorFromString("framebufferSurface")
        return ports.compactMap { port in
            guard port.responds(to: identifierSelector),
                  let identifier = port.perform(identifierSelector)?.takeUnretainedValue(),
                  "\(identifier)" == Self.displayPortIdentifier,
                  port.responds(to: descriptorSelector),
                  let descriptor = port.perform(descriptorSelector)?.takeUnretainedValue() as? NSObject,
                  descriptor.responds(to: surfaceSelector)
            else { return nil }
            return descriptor
        }
    }

    private func register(_ descriptor: NSObject) throws {
        let selector = NSSelectorFromString(
            "registerScreenCallbacksWithUUID:callbackQueue:frameCallback:surfacesChangedCallback:propertiesChangedCallback:")
        guard descriptor.responds(to: selector) else {
            throw SimulatorNativeError("The framebuffer display can't register screen callbacks on this Xcode")
        }
        let id = NSUUID()
        callbackIDs[ObjectIdentifier(descriptor)] = id
        let frameCallback: @convention(block) () -> Void = { [weak self, weak descriptor] in
            self?.frameRendered(by: descriptor)
        }
        let surfacesChangedCallback: @convention(block) () -> Void = { [weak self] in
            guard let self else { return }
            source = nil
            capture()
        }
        let propertiesChangedCallback: @convention(block) (AnyObject?) -> Void = { [weak self] _ in
            guard let self else { return }
            source = nil
            capture()
        }
        typealias RegisterFunc = @convention(c) (AnyObject, Selector, NSUUID, DispatchQueue, AnyObject, AnyObject, AnyObject) -> Void
        unsafeBitCast(descriptor.method(for: selector), to: RegisterFunc.self)(
            descriptor, selector, id, queue,
            frameCallback as AnyObject, surfacesChangedCallback as AnyObject, propertiesChangedCallback as AnyObject)
    }

    private func unregisterCallbacks() {
        let selector = NSSelectorFromString("unregisterScreenCallbacksWithUUID:")
        for descriptor in descriptors {
            if let id = callbackIDs[ObjectIdentifier(descriptor)], descriptor.responds(to: selector) {
                descriptor.perform(selector, with: id)
            }
        }
        callbackIDs = [:]
    }

    private func frameRendered(by descriptor: NSObject?) {
        // Another display came alive, which may now be the main screen.
        if let source, let descriptor, source.descriptor !== descriptor,
           now() - source.resolvedAt >= Self.otherDisplayRecheckInterval {
            self.source = nil
        }
        if screens.isFoldable, !foldRecheckQueued { queueFoldRecheck() }
        capture()
    }

    /// Mid-fold both screens are lit, and the one folded away can go dark in its last frame, just
    /// after that frame's own check. So every frame is followed by one more check.
    private func queueFoldRecheck() {
        foldRecheckQueued = true
        queue.asyncAfter(deadline: .now() + Self.foldRecheckInterval) { [weak self] in
            guard let self else { return }
            foldRecheckQueued = false
            if onFrame != nil { followFold() }
        }
    }

    private func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    private func resolveSource() -> Source? {
        if let source, now() - source.resolvedAt < Self.sourceMaxAge { return source }
        let surfaceSelector = NSSelectorFromString("framebufferSurface")
        let surfaces: [IOSurfaceRef?] = descriptors.map { descriptor in
            // IOSurface is toll-free bridged to IOSurfaceRef.
            (descriptor.perform(surfaceSelector)?.takeUnretainedValue() as? IOSurface).map { unsafeBitCast($0, to: IOSurfaceRef.self) }
        }
        let sizes = surfaces.map { surface in
            surface.map { SimulatorSurfaceSize(width: IOSurfaceGetWidth($0), height: IOSurfaceGetHeight($0)) }
                ?? SimulatorSurfaceSize(width: 0, height: 0)
        }
        let last = folds.isFolded(udid: device.udid, boot: boot).flatMap { screens.index(in: sizes, whenFolded: $0) }
            ?? descriptors.firstIndex { $0 === lastDescriptor }
        guard let selection = SimulatorSurfaceSelector.select(
                from: sizes, nativeSizes: screens.map(\.size), last: last,
                isLit: { surfaces[$0].map(SimulatorSurfaceLight.isLit) ?? false }),
              let surface = surfaces[selection.index]
        else {
            source = nil
            return nil
        }
        let size = sizes[selection.index]
        let resolved = Source(
            descriptor: descriptors[selection.index], surface: surface,
            display: screens.isFoldable ? Self.screenProperty("screenID", of: descriptors[selection.index]) : nil,
            isCertain: selection.basis != .guessed, resolvedAt: now())
        source = resolved
        if selection.basis == .seen {
            lastDescriptor = resolved.descriptor
            if let isFolded = screens.isFolded(showing: size) { folds.record(isFolded, udid: device.udid, boot: boot) }
        }
        orientation.mounting = screens.mounting(ofSize: size)
        orientation.update(interface: Self.interfaceRotation(of: resolved.descriptor))
        return resolved
    }

    private static func interfaceRotation(of descriptor: NSObject) -> DeviceRotation? {
        screenProperty("uiOrientation", of: descriptor).flatMap(DeviceRotation.init(interfaceOrientation:))
    }

    /// The descriptor and its properties are proxies that raise on key-value coding.
    private static func screenProperty(_ name: String, of descriptor: NSObject) -> UInt32? {
        let propertiesSelector = NSSelectorFromString("screenProperties")
        let selector = NSSelectorFromString(name)
        guard descriptor.responds(to: propertiesSelector),
              let properties = descriptor.perform(propertiesSelector)?.takeUnretainedValue() as? NSObject,
              properties.responds(to: selector)
        else { return nil }
        typealias Getter = @convention(c) (AnyObject, Selector) -> UInt32
        return unsafeBitCast(properties.method(for: selector), to: Getter.self)(properties, selector)
    }

    /// An app that doesn't turn with the device draws nothing new, so a turn sends a frame itself.
    /// The interface turns after the device, and no callback is sure to follow it.
    private func updateRotation() {
        let changed = orientation.update(
            physical: device.physicalRotation, interface: source.flatMap { Self.interfaceRotation(of: $0.descriptor) })
        if changed { capture() }
    }

    private func followFold() {
        let (shown, held) = (source, orientation)
        source = nil
        guard let source = resolveSource() else { return }
        if source.descriptor !== shown?.descriptor || source.isCertain != shown?.isCertain || orientation != held { capture() }
    }

    /// A screen that was dark before the fold stays black through it.
    private func holdStill(_ isSwinging: Bool) {
        guard onFrame != nil else { return }
        source = nil
        still = isSwinging ? resolveSource().flatMap { source in
            guard SimulatorSurfaceLight.isLit(source.surface) else { return nil }
            return simulatorCopy(of: source.surface).map { (source.descriptor, $0) }
        } : nil
        capture()
    }

    private func capture() {
        guard let onFrame, let source = resolveSource() else { return }
        if still?.descriptor !== source.descriptor { still = nil }
        let surface = still?.surface ?? source.surface
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else { return }
        deliveredFrame = true
        onFrame(SimulatorFrame(
            surface: surface, pixelSize: CGSize(width: width, height: height),
            rotation: orientation.rotation, interfaceRotation: orientation.interface,
            mounting: orientation.mounting,
            isFolded: source.isCertain ? screens.isFolded(showing: SimulatorSurfaceSize(width: width, height: height)) : nil,
            display: source.display, isStill: still != nil))
    }

    /// Ends the display once the simulator leaves Booted. Right after a boot the descriptors can
    /// exist before their surfaces do, and callbacks registered on them never fire, so until a
    /// frame arrives this also rewires.
    private func scheduleCheck() {
        queue.asyncAfter(deadline: .now() + Self.checkInterval) { [weak self] in
            guard let self, onFrame != nil else { return }
            guard device.isBooted else {
                let onEnded = onEnded
                stopOnQueue()
                onEnded?(SimulatorNativeError("\(device.name) is no longer booted (\(device.stateString))."))
                return
            }
            if !deliveredFrame { try? wireUp() }
            updateRotation()
            if screens.isFoldable { followFold() }
            scheduleCheck()
        }
    }
}
