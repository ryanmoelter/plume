import CoreGraphics
import CoreVideo
import Foundation
import IOSurface
import Testing
@testable import Plume

struct SimulatorSurfaceSelectionTests {
    private let phone = SimulatorSurfaceSize(width: 1206, height: 2622)
    private let presentation = SimulatorSurfaceSize(width: 7680, height: 4320)
    private let none = SimulatorSurfaceSize(width: 0, height: 0)
    private let cover = SimulatorSurfaceSize(width: 1398, height: 2034)
    private let inner = SimulatorSurfaceSize(width: 2007, height: 2853)

    @Test func nativeSizeWinsOverALargerPresentationSurface() {
        #expect(SimulatorSurfaceSelector.select(from: [presentation, none, phone], nativeSizes: [phone])?.index == 2)
    }

    @Test func rotatedNativeSurfaceStillMatches() {
        let landscape = SimulatorSurfaceSize(width: 2622, height: 1206)
        #expect(SimulatorSurfaceSelector.select(from: [presentation, landscape], nativeSizes: [phone])?.index == 1)
    }

    @Test func aFoldableShowsItsLitScreen() {
        let surfaces = [inner, presentation, cover]
        for lit in [0, 2] {
            for last in [nil, 0, 2] {
                #expect(SimulatorSurfaceSelector.select(from: surfaces, nativeSizes: [cover, inner], last: last, isLit: { $0 == lit }) == .init(index: lit))
            }
        }
    }

    @Test(arguments: [true, false])
    func aFoldableWithBothScreensAlikeStaysOnTheLastOne(bothLit: Bool) {
        let surfaces = [inner, presentation, cover]
        for last in [0, 2] {
            #expect(SimulatorSurfaceSelector.select(from: surfaces, nativeSizes: [cover, inner], last: last, isLit: { _ in bothLit })
                == .init(index: last, basis: .remembered))
        }
    }

    @Test(arguments: [true, false])
    func aFoldableWithBothScreensAlikeAndNoLastOneOnlyGuessesTheCover(bothLit: Bool) {
        let surfaces = [inner, presentation, cover]
        for last in [nil, 1] {
            #expect(SimulatorSurfaceSelector.select(from: surfaces, nativeSizes: [cover, inner], last: last, isLit: { _ in bothLit })
                == .init(index: 2, basis: .guessed))
        }
    }

    @Test func aFoldableWithOnlyADarkScreenGuesses() {
        let surfaces = [inner, none]
        #expect(SimulatorSurfaceSelector.select(from: surfaces, nativeSizes: [cover, inner]) == .init(index: 0, basis: .guessed))
        #expect(SimulatorSurfaceSelector.select(from: surfaces, nativeSizes: [cover, inner], last: 0) == .init(index: 0, basis: .remembered))
        #expect(SimulatorSurfaceSelector.select(from: surfaces, nativeSizes: [cover, inner], isLit: { $0 == 0 }) == .init(index: 0))
    }

    @Test func aSurfaceThatIsNoScreenHasNoPosture() {
        let screens = [SimulatorScreen(size: cover), SimulatorScreen(size: inner)]
        #expect(screens.isFolded(showing: cover) == true)
        #expect(screens.isFolded(showing: inner) == false)
        #expect(screens.isFolded(showing: presentation) == nil)
    }

    @Test func aFoldStateNamesItsSurface() {
        let screens = [SimulatorScreen(size: cover), SimulatorScreen(size: inner)]
        #expect(screens.index(in: [presentation, inner, cover], whenFolded: false) == 1)
        #expect(screens.index(in: [presentation, inner, cover], whenFolded: true) == 2)
        #expect(screens.index(in: [presentation], whenFolded: false) == nil)
        #expect([SimulatorScreen(size: phone)].index(in: [phone], whenFolded: true) == nil)
    }

    @Test func aDeviceWithOneScreenIsNeverAskedWhetherItIsLit() {
        let index = SimulatorSurfaceSelector.select(from: [presentation, phone], nativeSizes: [phone], isLit: { _ in
            Issue.record("asked")
            return false
        })
        #expect(index?.index == 1)
    }

    @Test func withoutANativeMatchTheLargestLiveSurfaceWins() {
        let small = SimulatorSurfaceSize(width: 100, height: 100)
        #expect(SimulatorSurfaceSelector.select(from: [small, phone, none], nativeSizes: [])?.index == 1)
        #expect(SimulatorSurfaceSelector.select(from: [small, phone], nativeSizes: [SimulatorSurfaceSize(width: 1, height: 1)])?.index == 1)
    }

    @Test func noLiveSurfaceSelectsNothing() {
        #expect(SimulatorSurfaceSelector.select(from: [none, none], nativeSizes: [phone]) == nil)
        #expect(SimulatorSurfaceSelector.select(from: [], nativeSizes: [phone]) == nil)
    }

    @Test func capabilitiesListOnlyIntegratedTouchDisplaysWithChrome() throws {
        let plist: [String: Any] = [
            "capabilities": [
                "displays": [
                    ["displayType": "integrated", "hasDigitizer": true, "chromeIdentifier": "phone12", "width": 1206, "height": 2622, "nativeOrientation": 270],
                    ["displayType": "integrated", "hasDigitizer": true, "chromeIdentifier": "", "width": 7680, "height": 4320],
                    ["displayType": "external", "hasDigitizer": true, "chromeIdentifier": "x", "width": 1920, "height": 1080],
                    ["displayType": "integrated", "hasDigitizer": false, "chromeIdentifier": "x", "width": 500, "height": 500],
                ],
            ],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        #expect(SimulatorDisplaySizes.screens(fromCapabilitiesPlist: data) == [SimulatorScreen(size: phone, nativeOrientation: 270)])
    }

    @Test func unreadableCapabilitiesListNothing() {
        #expect(SimulatorDisplaySizes.screens(fromCapabilitiesPlist: Data("nope".utf8)).isEmpty)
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
