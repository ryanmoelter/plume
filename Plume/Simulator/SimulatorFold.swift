import Darwin
import Foundation
import IOKit
import Synchronization
import XPC

/// The hinge angles that fold or unfold a simulated device.
nonisolated enum SimulatorHinge {
    static let closed = 0.0
    static let open = 180.0
    static let interval: useconds_t = 16_667
    private static let step = 6.0

    static func end(folded: Bool) -> Double { folded ? closed : open }

    /// Where the hinge is, given the last angle Plume moved it to and the screen in use. An angle at
    /// the other end from a lit screen is out of date: something outside Plume folded the device.
    static func start(last: Double?, showsFolded: Bool, isLit: Bool) -> Double {
        guard let last, !(isLit && last == end(folded: !showsFolded)) else { return end(folded: showsFolded) }
        return last
    }

    /// SpringBoard swaps the screens partway through the swing and wedges on one screen if the hinge
    /// jumps across that point, so the angle always moves in steps, from where it is.
    static func swing(from start: Double, to end: Double) -> [Double] {
        let steps = Int((abs(end - start) / step).rounded(.up))
        return (0..<steps).map { start + (end - start) * Double($0) / Double(steps) } + [end]
    }
}

/// What a finished swing did, by the screens the guest shows after it.
nonisolated enum SimulatorFoldOutcome {
    case folded
    /// Neither screen can tell, so the hinge does.
    case assumed
    /// The old screen is still lit.
    case stuck

    /// `swapped` waits for the other screen; `isLit` asks whether the one chosen after that shows anything.
    static func after(swapped: () -> Bool, isLit: () -> Bool) -> SimulatorFoldOutcome {
        if swapped() { return .folded }
        return isLit() ? .stuck : .assumed
    }
}

/// Device Hub's hinge slider event. `docs/ios-simulator.md` has its layout and how it was read.
nonisolated enum SimulatorHingeMessage {
    private static let usagePage: UInt64 = 0xFF61
    private static let usage: UInt64 = 0x5B

    static func event(degrees: Double) -> [String: Any] {
        [
            "provider": "com.apple.Virtualization.VirtualMachines",
            "source": "hinge-slider-control",
            "type": "range",
            "value": degrees,
        ]
    }

    static func make(degrees: Double) throws -> xpc_object_t {
        guard let data = IOCFSerialize(event(degrees: degrees) as CFDictionary, CFOptionFlags(kIOCFSerializeToBinary)) as Data?
        else { throw SimulatorNativeError("Couldn't write the hinge event") }
        let payload = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(payload, "usagePage", usagePage)
        xpc_dictionary_set_uint64(payload, "usage", usage)
        xpc_dictionary_set_uint64(payload, "version", 0)
        data.withUnsafeBytes { xpc_dictionary_set_data(payload, "data", $0.baseAddress!, $0.count) }
        return SimulatorGuestService.vendorDefined.message(payload)
    }
}

nonisolated extension SimulatorDevice {
    private static let swapTimeout: DispatchTimeInterval = .seconds(3)

    /// Folds or unfolds the device as Device Hub's hinge slider does, and blocks until the guest shows
    /// the other screen, first waiting for any other fold of it to end.
    func setFolded(_ folded: Bool, folds: SimulatorFoldMemory = .shared) throws {
        guard screens.isFoldable else {
            throw SimulatorNativeError("\(name) doesn't fold; only a foldable simulator does, such as an iPhone Duo")
        }
        try folds.oneFoldAtATime(udid: udid) { try fold(folded, folds: folds) }
    }

    private func fold(_ folded: Bool, folds: SimulatorFoldMemory) throws {
        guard isBooted else { throw SimulatorNativeError("\(name) isn't booted") }
        let boot = bootIdentity
        let display = SimulatorDisplayConnection(device: self, folds: folds)
        defer { display.stop() }
        let last = Mutex<SimulatorFrame?>(nil)
        let drew = DispatchSemaphore(value: 0)
        try display.start(onFrame: { frame in
            last.withLock { $0 = frame }
            drew.signal()
        })
        func waitUntil(_ timeout: DispatchTimeInterval, _ isDone: (Bool?) -> Bool) -> Bool {
            let deadline = DispatchTime.now() + timeout
            while !isDone(last.withLock { $0?.isFolded }) {
                guard drew.wait(timeout: deadline) == .success else { return isDone(last.withLock { $0?.isFolded }) }
            }
            return true
        }
        /// A dark screen is chosen only when the other one is dark too.
        func isLit() -> Bool { last.withLock { $0.map { SimulatorSurfaceLight.isLit($0.surface) } ?? false } }

        guard waitUntil(.seconds(2), { $0 != nil }), let showsFolded = last.withLock({ $0?.isFolded }) else {
            guard last.withLock({ $0 }) != nil else { throw SimulatorNativeError("\(name) hasn't drawn its screen yet") }
            // Swinging from the wrong end would jump the hinge.
            throw SimulatorNativeError(
                "Plume can't tell whether \(name) is folded, since its screens look alike. Wake it or go to its home screen, then try again")
        }

        let start = SimulatorHinge.start(last: folds.hinge(udid: udid, boot: boot), showsFolded: showsFolded, isLit: isLit())
        let angles = SimulatorHinge.swing(from: start, to: SimulatorHinge.end(folded: folded))
        func swing() throws {
            try swingHinge(through: angles) { [udid] in folds.recordHinge($0, udid: udid, boot: boot) }
        }
        // It can still be partly open, and only the end angle is left to set.
        if showsFolded == folded, angles.count == 1 { return try swing() }
        let outcome = try folds.whileSwinging(udid: udid) {
            try swing()
            let outcome = SimulatorFoldOutcome.after(swapped: { waitUntil(Self.swapTimeout) { $0 == folded } }, isLit: isLit)
            if outcome == .assumed { folds.record(folded, udid: udid, boot: boot) }
            return outcome
        }
        guard outcome != .stuck else {
            throw SimulatorNativeError(
                "\(name) didn't \(folded ? "fold" : "unfold"). Its home screen may be stuck partway: "
                    + "shut the simulator down and boot it again in Simulator or Device Hub")
        }
    }

    /// Folds a booted simulator that no tab need be showing. Blocks.
    static func setFolded(_ folded: Bool, udid: String, developerDirectory: String) throws {
        try find(udid: udid, developerDirectory: developerDirectory).setFolded(folded)
    }

    /// Calls `onTaken` on a private queue with each angle the guest has read.
    private func swingHinge(through angles: [Double], onTaken: @escaping @Sendable (Double) -> Void) throws {
        let isLost = Mutex(false)
        let connection = try connect(to: .vendorDefined) { isLost.withLock { $0 = true } }
        defer { xpc_connection_cancel(connection) }
        // App Nap stretches the sleeps in a background app.
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Folding a simulator")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let replies = DispatchQueue(label: "com.ryanmoelter.Plume.simulator-hinge", qos: .userInteractive)
        for (index, degrees) in angles.enumerated() {
            let read = DispatchSemaphore(value: 0)
            simulatorSend(try SimulatorHingeMessage.make(degrees: degrees), on: connection, replies: replies) { isTaken in
                if isTaken { onTaken(degrees) } else { isLost.withLock { $0 = true } }
                read.signal()
            }
            // Steps sent before the guest accepts the connection would reach SpringBoard as one jump,
            // and cancelling drops messages not yet sent.
            if index == 0 || index == angles.count - 1 {
                guard read.wait(timeout: .now() + SimulatorGuestService.acceptTimeout) == .success, !isLost.withLock({ $0 }) else {
                    throw SimulatorNativeError("Lost \(name)'s input service while moving its hinge. Try again")
                }
            }
            usleep(SimulatorHinge.interval)
        }
    }
}
