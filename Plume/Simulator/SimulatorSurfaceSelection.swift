// Derived from serve-sim (https://github.com/EvanBacon/serve-sim), Copyright Evan Bacon,
// licensed under the Apache License, Version 2.0 (see serve-sim-LICENSE.txt). Modified for Plume.

import Foundation

nonisolated struct SimulatorSurfaceSize: Equatable, Sendable {
    var width: Int
    var height: Int

    var isLive: Bool { width > 0 && height > 0 }

    /// Rotation doesn't change which display a surface belongs to.
    func matches(_ other: SimulatorSurfaceSize) -> Bool {
        (width == other.width && height == other.height) || (width == other.height && height == other.width)
    }

    fileprivate var area: Int64 { Int64(width) * Int64(height) }
}

/// Picks the device's main screen among the framebuffer display surfaces. Xcode 27 can publish an
/// extra presentation surface (7680×4320 while Device Hub resizes), so the device type's native
/// sizes identify the real screen, and the largest live surface is only the fallback without them.
/// A foldable lists two native sizes; the smaller is the cover screen it rests on.
nonisolated enum SimulatorSurfaceSelector {
    /// The index of the chosen candidate, nil when none is live.
    static func select(from candidates: [SimulatorSurfaceSize], nativeSizes: [SimulatorSurfaceSize]) -> Int? {
        let live = candidates.indices.filter { candidates[$0].isLive }
        let native = live.filter { index in nativeSizes.contains { $0.isLive && candidates[index].matches($0) } }
        if let smallestNative = native.min(by: { candidates[$0].area < candidates[$1].area }) {
            return smallestNative
        }
        return live.max { candidates[$0].area < candidates[$1].area }
    }
}

/// Reads a device type's integrated touch displays from its `capabilities.plist`. Presentation
/// surfaces have no chrome identifier and are skipped.
nonisolated enum SimulatorDisplaySizes {
    static func nativeSizes(fromCapabilitiesPlist data: Data) -> [SimulatorSurfaceSize] {
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return []
        }
        let capabilities = root["capabilities"] as? [String: Any] ?? root
        let displays = capabilities["displays"] as? [[String: Any]] ?? []
        return displays.compactMap { display in
            guard display["displayType"] as? String == "integrated",
                  (display["hasDigitizer"] as? NSNumber)?.boolValue == true,
                  let chrome = display["chromeIdentifier"] as? String, !chrome.isEmpty
            else { return nil }
            let size = SimulatorSurfaceSize(
                width: (display["width"] as? NSNumber)?.intValue ?? 0,
                height: (display["height"] as? NSNumber)?.intValue ?? 0)
            return size.isLive ? size : nil
        }
    }
}
