// Derived from serve-sim (https://github.com/EvanBacon/serve-sim), Copyright Evan Bacon,
// licensed under the Apache License, Version 2.0 (see serve-sim-LICENSE.txt). Modified for Plume.

import CoreGraphics
import Foundation
import IOSurface
import ObjectiveC

/// The simulator's live framebuffer, not a copy: the guest keeps drawing into it, so set it as
/// layer contents rather than reading its pixels later.
nonisolated struct SimulatorFrame: @unchecked Sendable {
    let surface: IOSurfaceRef
    let pixelSize: CGSize
    /// Changes whenever the guest draws into the surface.
    let seed: UInt32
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
            guard let io = device.object.perform(NSSelectorFromString("io"))?.takeUnretainedValue() as? NSObject else {
                throw SimulatorNativeError("Couldn't reach \(device.name)'s IO client")
            }
            stopOnQueue()
            self.io = io
            self.onFrame = onFrame
            self.onEnded = onEnded
            nativeSizes = device.nativeScreenSizes
            try wireUp()
            scheduleCheck()
        }
    }

    /// Stops when the stream's consumer stops iterating.
    func frames() -> AsyncThrowingStream<SimulatorFrame, Error> {
        let (stream, continuation) = AsyncThrowingStream<SimulatorFrame, Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
        do {
            try start(onFrame: { continuation.yield($0) }, onEnded: { continuation.finish(throwing: $0) })
        } catch {
            continuation.finish(throwing: error)
            return stream
        }
        continuation.onTermination = { [weak self] _ in self?.stop() }
        return stream
    }

    /// Sends the current screen again, as for a view that just attached.
    func requestFrame() {
        queue.async { [self] in
            source = nil
            capture()
        }
    }

    /// Unregisters every screen callback. No frame is delivered after this returns.
    func stop() {
        onQueue { stopOnQueue() }
    }

    // MARK: - On queue

    private func onQueue<T>(_ work: () throws -> T) rethrows -> T {
        DispatchQueue.getSpecific(key: queueKey) != nil ? try work() : try queue.sync(execute: work)
    }

    private func stopOnQueue() {
        unregisterCallbacks()
        descriptors = []
        source = nil
        io = nil
        onFrame = nil
        onEnded = nil
        deliveredFrame = false
    }

    /// Ports are created lazily, so this refreshes them first. Registering the callbacks is also
    /// what makes SimulatorKit wire the display to this client and fill in `framebufferSurface`.
    private func wireUp() throws {
        guard let io else { return }
        io.perform(NSSelectorFromString("updateIOPorts"))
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
        let ports = io.value(forKey: "deviceIOPorts") as? [NSObject] ?? []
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
        let propertiesChangedCallback: @convention(block) () -> Void = {}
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
        return resolved
    }

    private func capture() {
        guard let onFrame, let source = resolveSource() else { return }
        let surface = source.surface
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        guard width > 0, height > 0 else { return }
        deliveredFrame = true
        onFrame(SimulatorFrame(surface: surface, pixelSize: CGSize(width: width, height: height), seed: IOSurfaceGetSeed(surface)))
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
            scheduleCheck()
        }
    }
}
