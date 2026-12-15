// Derived from serve-sim (https://github.com/EvanBacon/serve-sim), Copyright Evan Bacon,
// licensed under the Apache License, Version 2.0 (see serve-sim-LICENSE.txt). Modified for Plume.

import CoreGraphics
import Foundation
import ObjectiveC

/// A CoreSimulator `SimDevice` in Xcode's default device set, the one simctl lists.
///
/// `@unchecked Sendable`: `SimDevice` is used from many queues by Simulator.app and simctl alike,
/// and this wrapper never mutates it.
nonisolated final class SimulatorDevice: @unchecked Sendable {
    /// CoreSimulator's `SimDeviceState` raw value for a booted device.
    static let bootedState = 3

    let udid: String
    let object: NSObject

    private init(udid: String, object: NSObject) {
        self.udid = udid
        self.object = object
    }

    /// Loads the frameworks first, so this is the only call a client needs before connecting.
    static func find(udid: String, developerDirectory: String) throws -> SimulatorDevice {
        try SimulatorFrameworks.load(developerDirectory: developerDirectory)
        guard let contextClass: AnyClass = NSClassFromString("SimServiceContext") else {
            throw SimulatorNativeError("SimServiceContext is missing")
        }
        var error: NSError?
        let contextSelector = NSSelectorFromString("sharedServiceContextForDeveloperDir:error:")
        typealias ContextFunc = @convention(c) (AnyClass, Selector, NSString, AutoreleasingUnsafeMutablePointer<NSError?>) -> AnyObject?
        guard let contextIMP = simulatorImplementation(of: contextSelector, in: object_getClass(contextClass)),
              let context = unsafeBitCast(contextIMP, to: ContextFunc.self)(contextClass, contextSelector, developerDirectory as NSString, &error) as? NSObject
        else {
            throw SimulatorNativeError("Couldn't open CoreSimulator's service context: \(error?.localizedDescription ?? "no error")")
        }

        let setSelector = NSSelectorFromString("defaultDeviceSetWithError:")
        typealias SetFunc = @convention(c) (AnyObject, Selector, AutoreleasingUnsafeMutablePointer<NSError?>) -> AnyObject?
        guard context.responds(to: setSelector),
              let deviceSet = unsafeBitCast(context.method(for: setSelector), to: SetFunc.self)(context, setSelector, &error) as? NSObject
        else {
            throw SimulatorNativeError("Couldn't read the default device set: \(error?.localizedDescription ?? "no error")")
        }

        let devices = deviceSet.simulatorValue(forKey: "devices") as? [NSObject] ?? []
        guard let device = devices.first(where: { ($0.simulatorValue(forKey: "UDID") as? NSUUID)?.uuidString == udid.uppercased() }) else {
            throw SimulatorNativeError("No simulator with UDID \(udid)")
        }
        return SimulatorDevice(udid: udid, object: device)
    }

    var name: String { object.simulatorValue(forKey: "name") as? String ?? udid }

    var stateString: String { object.simulatorValue(forKey: "stateString") as? String ?? "unknown" }

    var isBooted: Bool { (object.simulatorValue(forKey: "state") as? NSNumber)?.intValue == Self.bootedState }

    /// Changes with each boot and nothing else that was tried: an app launch, HID input, a
    /// screenshot or `simctl spawn` leave it alone. CoreSimulator updates it in a live process.
    var bootIdentity: Date? { object.simulatorValue(forKey: "lastUsedAt") as? Date }

    /// Native pixel sizes of every integrated touch display of the device type, from its
    /// `capabilities.plist`, else `mainScreenSize`. Empty when neither can be read.
    var nativeScreenSizes: [SimulatorSurfaceSize] {
        guard let deviceType = object.simulatorValue(forKey: "deviceType") as? NSObject else { return [] }
        let bundlePath = deviceType.simulatorValue(forKey: "bundlePath") as? String
            ?? (deviceType.simulatorValue(forKey: "bundleURL") as? URL)?.path
        if let bundlePath,
           let data = try? Data(contentsOf: URL(fileURLWithPath: bundlePath).appendingPathComponent("Contents/Resources/capabilities.plist")) {
            let sizes = SimulatorDisplaySizes.nativeSizes(fromCapabilitiesPlist: data)
            if !sizes.isEmpty { return sizes }
        }
        let selector = NSSelectorFromString("mainScreenSize")
        guard deviceType.responds(to: selector) else { return [] }
        // A typed IMP keeps the CGSize return ABI; `perform` can only return objects.
        typealias GetSize = @convention(c) (AnyObject, Selector) -> CGSize
        let size = unsafeBitCast(deviceType.method(for: selector), to: GetSize.self)(deviceType, selector)
        guard size.width.isFinite, size.height.isFinite else { return [] }
        let native = SimulatorSurfaceSize(width: Int(size.width.rounded()), height: Int(size.height.rounded()))
        return native.isLive ? [native] : []
    }

    /// Relaunching SpringBoard is how a press of Home reaches the guest: Xcode 26 and later drop
    /// the Indigo home button. Blocks until CoreSimulator answers.
    func launchSpringBoard() throws {
        let selector = NSSelectorFromString("launchApplicationWithID:options:pid:error:")
        guard object.responds(to: selector) else {
            throw SimulatorNativeError("SimDevice can't launch applications on this Xcode")
        }
        typealias LaunchFunc = @convention(c) (
            AnyObject, Selector, NSString, NSDictionary, UnsafeMutablePointer<pid_t>, AutoreleasingUnsafeMutablePointer<NSError?>
        ) -> ObjCBool
        var pid: pid_t = 0
        var error: NSError?
        let launched = unsafeBitCast(object.method(for: selector), to: LaunchFunc.self)(
            object, selector, "com.apple.springboard", [:], &pid, &error)
        if !launched.boolValue {
            throw SimulatorNativeError("Couldn't launch SpringBoard: \(error?.localizedDescription ?? "unknown error")")
        }
    }
}
