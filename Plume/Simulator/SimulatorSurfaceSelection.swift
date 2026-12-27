// Derived from serve-sim (https://github.com/EvanBacon/serve-sim), Copyright Evan Bacon,
// licensed under the Apache License, Version 2.0 (see serve-sim-LICENSE.txt). Modified for Plume.

import CoreVideo
import Foundation
import IOSurface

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

/// One integrated touch display of a device type.
nonisolated struct SimulatorScreen: Equatable, Sendable {
    var size: SimulatorSurfaceSize
    /// How far, in degrees, the display is mounted from the device type's own upright.
    var nativeOrientation = 0
}

/// Picks the device's main screen among the framebuffer display surfaces. Xcode 27 can publish an
/// extra presentation surface (7680×4320 while Device Hub resizes), so the device type's native
/// sizes identify the real screen, and the largest live surface is only the fallback without them.
/// A foldable lists two native sizes and keeps both surfaces live, with the one not in use all
/// black, so the lit one is the main screen.
nonisolated enum SimulatorSurfaceSelector {
    struct Selection: Equatable {
        var index: Int
        var basis = Basis.seen
    }

    enum Basis {
        /// The surfaces themselves tell.
        case seen
        /// A foldable's screens don't tell, so it is `last`.
        case remembered
        /// They don't tell, with no `last` to go by.
        case guessed
    }

    /// Nil when no candidate is live. A foldable's screens can both be lit, mid-fold, or both dark,
    /// under a black app, so then `last` stays chosen, else the smaller, its cover, as a guess.
    /// `isLit` is asked only about a foldable's screens.
    static func select(
        from candidates: [SimulatorSurfaceSize], nativeSizes: [SimulatorSurfaceSize],
        last: Int? = nil, isLit: (Int) -> Bool = { _ in false }
    ) -> Selection? {
        let live = candidates.indices.filter { candidates[$0].isLive }
        let native = live.filter { index in nativeSizes.contains { $0.isLive && candidates[index].matches($0) } }
        let isFoldable = nativeSizes.count > 1
        if isFoldable {
            let lit = native.filter(isLit)
            if lit.count == 1 { return Selection(index: lit[0]) }
            if let last, native.contains(last) { return Selection(index: last, basis: .remembered) }
        }
        if let smallestNative = native.min(by: { candidates[$0].area < candidates[$1].area }) {
            return Selection(index: smallestNative, basis: isFoldable ? .guessed : .seen)
        }
        return live.max { candidates[$0].area < candidates[$1].area }.map { Selection(index: $0) }
    }
}

nonisolated extension [SimulatorScreen] {
    /// The screen a foldable shows while folded, nil for a device with one screen.
    private var cover: SimulatorScreen? { count > 1 ? self.min { $0.size.area < $1.size.area } : nil }

    var isFoldable: Bool { cover != nil }

    /// Whether a device showing a surface of `size` is folded, nil for a device with one screen and
    /// for a surface that is none of its screens.
    func isFolded(showing size: SimulatorSurfaceSize) -> Bool? {
        guard contains(where: { $0.size.matches(size) }) else { return nil }
        return cover.map { $0.size.matches(size) }
    }

    /// The surface a foldable shows when it is folded, or isn't.
    func index(in sizes: [SimulatorSurfaceSize], whenFolded isFolded: Bool) -> Int? {
        sizes.firstIndex { self.isFolded(showing: $0) == isFolded }
    }

    /// How a foldable held upright shows a surface of `size`: its inner screen is mounted a quarter
    /// turn from its cover. Nil for a device with one screen, where the mounting never shows.
    func mounting(ofSize size: SimulatorSurfaceSize) -> DeviceRotation? {
        guard let cover, let screen = first(where: { $0.size.matches(size) }) else { return nil }
        return DeviceRotation(nativeOrientation: screen.nativeOrientation - cover.nativeOrientation)
    }
}

nonisolated extension DeviceRotation {
    /// `nativeOrientation` counts counterclockwise, the opposite way to `clockwiseDegrees`.
    init(nativeOrientation: Int) {
        let clockwise = ((-nativeOrientation % 360) + 360) % 360
        self = Self.allCases.first { $0.clockwiseDegrees == clockwise } ?? .portrait
    }

    /// This turn and then `other`.
    func turned(by other: DeviceRotation) -> DeviceRotation {
        DeviceRotation(nativeOrientation: -(clockwiseDegrees + other.clockwiseDegrees))
    }

    var inverse: DeviceRotation { DeviceRotation(nativeOrientation: clockwiseDegrees) }
}

/// Reads a device type's integrated touch displays from its `capabilities.plist`. Presentation
/// surfaces have no chrome identifier and are skipped.
nonisolated enum SimulatorDisplaySizes {
    static func screens(fromCapabilitiesPlist data: Data) -> [SimulatorScreen] {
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
            guard size.isLive else { return nil }
            return SimulatorScreen(size: size, nativeOrientation: (display["nativeOrientation"] as? NSNumber)?.intValue ?? 0)
        }
    }
}

/// Whether a framebuffer shows anything. CoreSimulator reports both of a foldable's displays as
/// powered and backlit whichever is in use, so the picture is the only thing that tells.
nonisolated enum SimulatorSurfaceLight {
    private static let samplesPerSide = 32
    /// Above rounding noise in black.
    private static let darkest: UInt8 = 2

    /// False for a pixel format other than the 32-bit BGRA every guest measured draws in.
    static func isLit(_ surface: IOSurfaceRef) -> Bool {
        guard IOSurfaceGetPixelFormat(surface) == kCVPixelFormatType_32BGRA,
              IOSurfaceLock(surface, .readOnly, nil) == KERN_SUCCESS
        else { return false }
        defer { IOSurfaceUnlock(surface, .readOnly, nil) }
        let base = IOSurfaceGetBaseAddress(surface)
        let (width, height) = (IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface))
        let bytesPerRow = IOSurfaceGetBytesPerRow(surface)
        for row in 0..<samplesPerSide {
            let line = base + (2 * row + 1) * height / (2 * samplesPerSide) * bytesPerRow
            for column in 0..<samplesPerSide {
                let pixel = (line + (2 * column + 1) * width / (2 * samplesPerSide) * 4).assumingMemoryBound(to: UInt8.self)
                if max(pixel[0], pixel[1], pixel[2]) > darkest { return true }
            }
        }
        return false
    }
}

/// A copy the guest no longer draws into, nil when it can't be made.
nonisolated func simulatorCopy(of surface: IOSurfaceRef) -> IOSurfaceRef? {
    let bytesPerRow = IOSurfaceGetBytesPerRow(surface)
    let properties: [CFString: Any] = [
        kIOSurfaceWidth: IOSurfaceGetWidth(surface), kIOSurfaceHeight: IOSurfaceGetHeight(surface),
        kIOSurfaceBytesPerElement: IOSurfaceGetBytesPerElement(surface), kIOSurfaceBytesPerRow: bytesPerRow,
        kIOSurfacePixelFormat: IOSurfaceGetPixelFormat(surface),
    ]
    guard let copy = IOSurfaceCreate(properties as CFDictionary), IOSurfaceGetBytesPerRow(copy) == bytesPerRow,
          IOSurfaceLock(surface, .readOnly, nil) == KERN_SUCCESS
    else { return nil }
    defer { IOSurfaceUnlock(surface, .readOnly, nil) }
    guard IOSurfaceLock(copy, [], nil) == KERN_SUCCESS else { return nil }
    defer { IOSurfaceUnlock(copy, [], nil) }
    memcpy(IOSurfaceGetBaseAddress(copy), IOSurfaceGetBaseAddress(surface), bytesPerRow * IOSurfaceGetHeight(surface))
    if let colorSpace = IOSurfaceCopyValue(surface, kIOSurfaceColorSpace) { IOSurfaceSetValue(copy, kIOSurfaceColorSpace, colorSpace) }
    return copy
}
