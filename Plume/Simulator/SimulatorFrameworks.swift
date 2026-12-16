// Derived from serve-sim (https://github.com/EvanBacon/serve-sim), Copyright Evan Bacon,
// licensed under the Apache License, Version 2.0 (see serve-sim-LICENSE.txt). Modified for Plume.

import Darwin
import Foundation
import ObjectiveC

nonisolated extension NSObject {
    /// `value(forKey:)` raises on a key the object lacks, and any Xcode may drop one from these
    /// private classes.
    func simulatorValue(forKey key: String) -> Any? {
        responds(to: NSSelectorFromString(key)) ? value(forKey: key) : nil
    }
}

/// Unlike `class_getMethodImplementation`, nil for a missing method rather than a forwarding stub
/// that raises when called.
nonisolated func simulatorImplementation(of selector: Selector, in cls: AnyClass?) -> IMP? {
    class_getInstanceMethod(cls, selector).map(method_getImplementation)
}

nonisolated struct SimulatorNativeError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) { self.message = message }
}

/// Loads CoreSimulator and SimulatorKit into the process. Both are private, so they are dlopen'd
/// from the selected Xcode and reached only through the Objective-C runtime, never linked.
nonisolated enum SimulatorFrameworks {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var loadedDeveloperDirectory: String?

    static func coreSimulatorPaths(developerDirectory: String) -> [String] {
        [
            "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator",
            "\(developerDirectory)/Library/PrivateFrameworks/CoreSimulator.framework/CoreSimulator",
        ]
    }

    /// Xcode 27 moved SimulatorKit from `Developer/Library/PrivateFrameworks` to
    /// `Contents/SharedFrameworks`.
    static func simulatorKitPaths(developerDirectory: String) -> [String] {
        let contents = (developerDirectory as NSString).deletingLastPathComponent
        return [
            "\(contents)/SharedFrameworks/SimulatorKit.framework/SimulatorKit",
            "\(developerDirectory)/Library/PrivateFrameworks/SimulatorKit.framework/SimulatorKit",
        ]
    }

    /// `developerDirectory` is the `xcode-select -p` path, as `LiveSimulatorEnvironment` resolves it.
    /// A process keeps the first Xcode's frameworks, so a later call for another Xcode is a no-op.
    static func load(developerDirectory: String) throws {
        try lock.withLock {
            if loadedDeveloperDirectory != nil { return }
            try open(coreSimulatorPaths(developerDirectory: developerDirectory), name: "CoreSimulator")
            try open(simulatorKitPaths(developerDirectory: developerDirectory), name: "SimulatorKit")
            for className in ["SimServiceContext", SimulatorHIDClient.legacyClientClassName] where NSClassFromString(className) == nil {
                throw SimulatorNativeError("\(className) is missing from this Xcode's simulator frameworks")
            }
            loadedDeveloperDirectory = developerDirectory
        }
    }

    private static func open(_ paths: [String], name: String) throws {
        var failures: [String] = []
        for path in paths where FileManager.default.fileExists(atPath: path) {
            if dlopen(path, RTLD_NOW) != nil { return }
            failures.append(dlerror().map { String(cString: $0) } ?? path)
        }
        let detail = failures.isEmpty ? "not found at \(paths.joined(separator: ", "))" : failures.joined(separator: "; ")
        throw SimulatorNativeError("Couldn't load \(name): \(detail)")
    }
}
