import CoreGraphics
import Foundation
import Testing
@testable import Plume

struct SimulatorSurfaceSelectionTests {
    private let phone = SimulatorSurfaceSize(width: 1206, height: 2622)
    private let presentation = SimulatorSurfaceSize(width: 7680, height: 4320)
    private let none = SimulatorSurfaceSize(width: 0, height: 0)

    @Test func nativeSizeWinsOverALargerPresentationSurface() {
        #expect(SimulatorSurfaceSelector.select(from: [presentation, none, phone], nativeSizes: [phone]) == 2)
    }

    @Test func rotatedNativeSurfaceStillMatches() {
        let landscape = SimulatorSurfaceSize(width: 2622, height: 1206)
        #expect(SimulatorSurfaceSelector.select(from: [presentation, landscape], nativeSizes: [phone]) == 1)
    }

    @Test func foldablePicksTheSmallerCoverScreen() {
        let cover = SimulatorSurfaceSize(width: 1398, height: 2034)
        let inner = SimulatorSurfaceSize(width: 2007, height: 2853)
        #expect(SimulatorSurfaceSelector.select(from: [inner, cover], nativeSizes: [cover, inner]) == 1)
    }

    @Test func withoutANativeMatchTheLargestLiveSurfaceWins() {
        let small = SimulatorSurfaceSize(width: 100, height: 100)
        #expect(SimulatorSurfaceSelector.select(from: [small, phone, none], nativeSizes: []) == 1)
        #expect(SimulatorSurfaceSelector.select(from: [small, phone], nativeSizes: [SimulatorSurfaceSize(width: 1, height: 1)]) == 1)
    }

    @Test func noLiveSurfaceSelectsNothing() {
        #expect(SimulatorSurfaceSelector.select(from: [none, none], nativeSizes: [phone]) == nil)
        #expect(SimulatorSurfaceSelector.select(from: [], nativeSizes: [phone]) == nil)
    }

    @Test func capabilitiesListOnlyIntegratedTouchDisplaysWithChrome() throws {
        let plist: [String: Any] = [
            "capabilities": [
                "displays": [
                    ["displayType": "integrated", "hasDigitizer": true, "chromeIdentifier": "phone12", "width": 1206, "height": 2622],
                    ["displayType": "integrated", "hasDigitizer": true, "chromeIdentifier": "", "width": 7680, "height": 4320],
                    ["displayType": "external", "hasDigitizer": true, "chromeIdentifier": "x", "width": 1920, "height": 1080],
                    ["displayType": "integrated", "hasDigitizer": false, "chromeIdentifier": "x", "width": 500, "height": 500],
                ],
            ],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        #expect(SimulatorDisplaySizes.nativeSizes(fromCapabilitiesPlist: data) == [phone])
    }

    @Test func unreadableCapabilitiesListNothing() {
        #expect(SimulatorDisplaySizes.nativeSizes(fromCapabilitiesPlist: Data("nope".utf8)).isEmpty)
    }
}

struct SimulatorTouchPointTests {
    private let device = CGSize(width: 1206, height: 2622)

    @Test func devicePixelsBecomeFractions() {
        #expect(SimulatorTouchPoint.normalized(CGPoint(x: 603, y: 1311), deviceSize: device) == CGPoint(x: 0.5, y: 0.5))
        #expect(SimulatorTouchPoint.normalized(.zero, deviceSize: device) == .zero)
    }

    @Test func pointsOffTheScreenClampToItsEdge() {
        #expect(SimulatorTouchPoint.normalized(CGPoint(x: -10, y: 5000), deviceSize: device) == CGPoint(x: 0, y: 1))
    }

    @Test func emptyDeviceHasNoPoint() {
        #expect(SimulatorTouchPoint.normalized(CGPoint(x: 1, y: 1), deviceSize: .zero) == nil)
    }

    /// A landscape view shows the portrait framebuffer turned, so its top-right corner is the
    /// device's bottom-right.
    @Test func landscapeViewPointMapsToNaturalOrientation() throws {
        let view = CGSize(width: 2622, height: 1206)
        let devicePoint = try #require(DeviceCoordinateMapper.devicePoint(
            for: CGPoint(x: view.width, y: 0), viewSize: view, imageSize: view, deviceSize: device,
            rotation: .landscape, clampOutside: false))
        let normalized = try #require(SimulatorTouchPoint.normalized(devicePoint, deviceSize: device))
        #expect(abs(normalized.x - 1) < 0.001)
        #expect(abs(normalized.y - 1) < 0.001)
    }
}
