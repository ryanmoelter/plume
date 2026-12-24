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
    /// The way the device is held.
    let rotation: DeviceRotation
    /// The way up the guest draws, which stays put for an app that doesn't support `rotation`.
    let interfaceRotation: DeviceRotation
}

/// The two orientations a display last read. A reading of nil keeps the last one.
nonisolated struct SimulatorDisplayOrientation: Equatable, Sendable {
    /// Nil from the guest's boot until its first turn.
    private(set) var physical: DeviceRotation?
    private(set) var interface: DeviceRotation = .portrait

    init(physical: DeviceRotation? = nil) {
        self.physical = physical
    }

    /// The way the device is held.
    var rotation: DeviceRotation { physical ?? interface }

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
    private static let checkInterval: DispatchTimeInterval = .seconds(1)

    private struct Source {
        let descriptor: NSObject
        let surface: IOSurfaceRef
        let resolvedAt: TimeInterval
    }

    private let device: SimulatorDevice
    private let queue = DispatchQueue(label: "com.ryanmoelter.Plume.simulator-display", qos: .userInteractive)
    private let queueKey = DispatchSpecificKey<Void>()

    private var io: NSObject?
    private var nativeSizes: [SimulatorSurfaceSize] = []
    private var descriptors: [NSObject] = []
    private var callbackIDs: [ObjectIdentifier: NSUUID] = [:]
    private var source: Source?
    private var onFrame: (@Sendable (SimulatorFrame) -> Void)?
    private var onEnded: (@Sendable (any Error) -> Void)?
    private var deliveredFrame = false
    private var orientation = SimulatorDisplayOrientation()
    private var rotationObservation: SimulatorObservation?

    init(device: SimulatorDevice) {
        self.device = device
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
            nativeSizes = device.nativeScreenSizes
            rotationObservation = device.observePhysicalRotation(on: queue) { [weak self] in self?.updateRotation() }
            orientation = SimulatorDisplayOrientation(physical: device.physicalRotation)
            try wireUp()
            scheduleCheck()
        }
    }

    /// How the device is held, as a stream's first frame reports it. Blocks for up to `timeLimit`.
    static func currentRotation(of device: SimulatorDevice, timeLimit: DispatchTimeInterval = .seconds(2)) throws -> DeviceRotation {
        if let held = device.physicalRotation { return held }
        let display = SimulatorDisplayConnection(device: device)
        defer { display.stop() }
        let first = Mutex<DeviceRotation?>(nil)
        let arrived = DispatchSemaphore(value: 0)
        try display.start(onFrame: { frame in
            first.withLock { $0 = $0 ?? frame.rotation }
            arrived.signal()
        })
        guard arrived.wait(timeout: .now() + timeLimit) == .success, let rotation = first.withLock({ $0 }) else {
            throw SimulatorNativeError("\(device.name) hasn't drawn its screen yet")
        }
        return rotation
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
        rotationObservation = nil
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
        capture()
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
        guard let index = SimulatorSurfaceSelector.select(from: sizes, nativeSizes: nativeSizes),
              let surface = surfaces[index]
        else {
            source = nil
            return nil
        }
        let resolved = Source(descriptor: descriptors[index], surface: surface, resolvedAt: now())
        source = resolved
        orientation.update(interface: Self.interfaceRotation(of: resolved.descriptor))
        return resolved
    }

    /// The descriptor and its properties are proxies that raise on key-value coding.
    private static func interfaceRotation(of descriptor: NSObject) -> DeviceRotation? {
        let propertiesSelector = NSSelectorFromString("screenProperties")
        let orientationSelector = NSSelectorFromString("uiOrientation")
        guard descriptor.responds(to: propertiesSelector),
              let properties = descriptor.perform(propertiesSelector)?.takeUnretainedValue() as? NSObject,
              properties.responds(to: orientationSelector)
        else { return nil }
        typealias GetOrientation = @convention(c) (AnyObject, Selector) -> UInt32
        return DeviceRotation(interfaceOrientation: unsafeBitCast(
            properties.method(for: orientationSelector), to: GetOrientation.self)(properties, orientationSelector))
    }

    /// An app that doesn't turn with the device draws nothing new, so a turn sends a frame itself.
    /// The interface turns after the device, and no callback is sure to follow it.
    private func updateRotation() {
        let changed = orientation.update(
            physical: device.physicalRotation, interface: source.flatMap { Self.interfaceRotation(of: $0.descriptor) })
        if changed { capture() }
    }

    private func capture() {
        guard let onFrame, let source = resolveSource() else { return }
        let surface = source.surface
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else { return }
        deliveredFrame = true
        onFrame(SimulatorFrame(
            surface: surface, pixelSize: CGSize(width: width, height: height),
            rotation: orientation.rotation, interfaceRotation: orientation.interface))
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
            scheduleCheck()
        }
    }
}
