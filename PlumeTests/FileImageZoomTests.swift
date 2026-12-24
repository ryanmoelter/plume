import AppKit
import Testing

@testable import Plume

/// Zooming an image tab: where each command goes, and what a resize, a
/// remount and a reload keep.
@MainActor
struct FileImageZoomTests {
    private typealias Math = FileImageZoomMath

    @Test func fitScalesDownAndNeverUp() {
        #expect(Math.fit(CGSize(width: 1000, height: 200), in: CGSize(width: 548, height: 900)) == 0.5)
        #expect(Math.fit(CGSize(width: 200, height: 1000), in: CGSize(width: 900, height: 548)) == 0.5)
        #expect(Math.fit(CGSize(width: 100, height: 100), in: CGSize(width: 900, height: 900)) == 1)
    }

    @Test func stepsStopAtFullSizeAndStayInRange() {
        #expect(Math.stepped(0.9, zoomingIn: true, fit: 0.5) == 1)
        #expect(Math.stepped(1.2, zoomingIn: false, fit: 0.5) == 1)
        #expect(Math.stepped(1, zoomingIn: true, fit: 0.5) == Math.step)
        #expect(Math.stepped(0.55, zoomingIn: false, fit: 0.5) == 0.5)
        #expect(Math.stepped(7, zoomingIn: true, fit: 0.5) == 8)
    }

    @Test func aToggleGoesToFullSizeAndBack() {
        #expect(Math.toggled(0.5, fit: 0.5) == 1)
        #expect(Math.toggled(1, fit: 1) == 2)
        #expect(Math.toggled(3, fit: 0.5) == 0.5)
    }

    @Test func theAnchorKeepsItsPlaceOnScreen() {
        let visible = CGRect(x: 100, y: 50, width: 400, height: 200)
        let anchor = CGPoint(x: 200, y: 100)
        let center = Math.center(keeping: anchor, visible: visible, from: 1, to: 2)
        let after = CGRect(x: center.x - 100, y: center.y - 50, width: 200, height: 100)
        #expect((anchor.x - after.minX) / after.width == (anchor.x - visible.minX) / visible.width)
        #expect((anchor.y - after.minY) / after.height == (anchor.y - visible.minY) / visible.height)
    }

    // MARK: The scroll view

    private func image(_ pixels: CGSize, size: CGSize? = nil) throws -> NSImage {
        let context = try #require(CGContext(
            data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = NSImage(cgImage: try #require(context.makeImage()), size: pixels)
        if let size { image.size = size }
        return image
    }

    /// Fits a 1000 × 500 image at 50%.
    private func scrollView(_ zoom: FileImageZoom = FileImageZoom()) throws -> FileImageScrollView {
        let view = FileImageScrollView(zoom: zoom)
        view.show(try image(CGSize(width: 1000, height: 500)), isAnimated: false)
        view.setFrameSize(CGSize(width: 548, height: 448))
        return view
    }

    private func isClose(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a - b) < 0.01 }

    @Test func anImageOpensFittedAndCentered() throws {
        let view = try scrollView()
        #expect(view.isFitted)
        #expect(isClose(view.magnification, 0.5))
        #expect(isClose(view.contentView.bounds.midX, 500))
        #expect(isClose(view.contentView.bounds.midY, 250))
    }

    @Test(arguments: [CGSize(width: 348, height: 448), CGSize(width: 848, height: 648)])
    func aFittedImageStaysFittedWhenItsTabResizes(size: CGSize) throws {
        let view = try scrollView()
        view.setFrameSize(size)
        #expect(view.isFitted)
        #expect(isClose(view.magnification, (size.width - 48) / 1000))
        #expect(view.zoom.position == nil)
    }

    @Test func aZoomIsClampedAndReported() throws {
        let view = try scrollView()
        view.zoom(to: 2, animated: false)
        #expect(view.zoom.percent == 200)
        #expect(!view.zoom.isFitted)
        view.zoom(to: 100, animated: false)
        #expect(view.zoom.percent == 800)
        view.zoomToFit(animated: false)
        #expect(view.zoom.percent == 50)
        #expect(view.zoom.isFitted)
    }

    @Test func aZoomSurvivesARemountAndAReloadOfTheSameSize() throws {
        let saved = FileImageSavedZoom()
        let first = try scrollView(FileImageZoom(saved: saved))
        first.zoom(to: 2, keeping: CGPoint(x: 800, y: 300), animated: false)
        let center = try #require(saved.position?.center)
        #expect(isClose(center.x, 725))

        let second = try scrollView(FileImageZoom(saved: saved))
        #expect(isClose(second.magnification, 2))
        #expect(isClose(second.contentView.bounds.midX, center.x))
        #expect(isClose(second.contentView.bounds.midY, center.y))

        second.show(try image(CGSize(width: 1000, height: 500)), isAnimated: false)
        #expect(isClose(second.magnification, 2))
        #expect(isClose(second.contentView.bounds.midX, center.x))

        second.show(try image(CGSize(width: 500, height: 500)), isAnimated: false)
        #expect(second.isFitted)
        #expect(isClose(second.contentView.bounds.midX, 250))
    }

    @Test func twoWindowsZoomOneTabSeparately() throws {
        let saved = FileImageSavedZoom()
        let first = try scrollView(FileImageZoom(saved: saved)), second = try scrollView(FileImageZoom(saved: saved))

        first.zoom(to: 2, animated: false)
        #expect((first.zoom.percent, second.zoom.percent) == (200, 100))
        #expect(second.zoom.isFitted && second.isFitted)

        second.setFrameSize(CGSize(width: 348, height: 448))
        #expect(second.isFitted)
        #expect(saved.position?.magnification == 2)

        second.zoom(to: 4, animated: false)
        first.setFrameSize(CGSize(width: 648, height: 448))
        #expect(isClose(first.magnification, 2))
        #expect(saved.position?.magnification == 4)
    }

    private func window(showing view: NSView) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 548, height: 448), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(view)
        return window
    }

    @Test func anAnimatedZoomOutlivesALayoutThatKeepsItsSize() async throws {
        let view = try scrollView()
        let window = window(showing: view)
        view.zoom(to: 2, animated: true)
        let deadline = ContinuousClock.now + .seconds(10)
        while view.magnification < 2, .now < deadline {
            view.setFrameSize(view.frame.size)
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(isClose(view.magnification, 2))
        #expect(view.zoom.percent == 200)
        withExtendedLifetime(window) {}
    }

    @Test func aResizeFinishesAnAnimatedZoom() throws {
        let saved = FileImageSavedZoom()
        let view = try scrollView(FileImageZoom(saved: saved))
        let window = window(showing: view)
        view.zoom(to: 2, keeping: CGPoint(x: 800, y: 300), animated: true)
        view.setFrameSize(CGSize(width: 648, height: 448))
        #expect(isClose(view.magnification, 2))
        #expect(isClose(view.contentView.bounds.midX, 725))
        #expect(saved.position?.magnification == 2)

        view.zoomToFit(animated: true)
        view.setFrameSize(CGSize(width: 848, height: 648))
        #expect(view.isFitted)
        #expect(isClose(view.magnification, 0.8))
        #expect(saved.position == nil)
        withExtendedLifetime(window) {}
    }

    @Test func leavingTheWindowFinishesAnAnimatedZoom() throws {
        let saved = FileImageSavedZoom()
        let view = try scrollView(FileImageZoom(saved: saved))
        let window = window(showing: view)
        view.zoom(to: 2, animated: true)
        view.removeFromSuperview()
        #expect(saved.position?.magnification == 2)
        withExtendedLifetime(window) {}
    }

    /// Presses at each point in turn, in window coordinates, and lets go at the
    /// last one. Leaving the window finishes any zoom that started.
    private func zoomAfterPress(on view: FileImageScrollView, along points: [CGPoint], clickCount: Int = 1) throws -> CGFloat {
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let content = try #require(window.contentView)
        content.addSubview(view)
        func event(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: clickCount, pressure: 1
            ))
        }
        view.mouseDown(with: try event(.leftMouseDown, points[0]))
        for point in points.dropFirst() { view.mouseDragged(with: try event(.leftMouseDragged, point)) }
        view.mouseUp(with: try event(.leftMouseUp, points[points.count - 1]))
        view.removeFromSuperview()
        return view.magnification
    }

    @Test func aClickZoomsAndAnotherFits() throws {
        let view = try scrollView()
        let middle = CGPoint(x: 274, y: 224)
        #expect(isClose(try zoomAfterPress(on: view, along: [middle, CGPoint(x: 275, y: 225)]), 1))
        #expect(isClose(try zoomAfterPress(on: view, along: [middle], clickCount: 2), 1))
        #expect(isClose(try zoomAfterPress(on: view, along: [middle]), 0.5))
    }

    @Test func aDragPansWithoutZooming() throws {
        let view = try scrollView()
        view.zoom(to: 1, animated: false)
        let x = view.contentView.bounds.midX
        let out = CGPoint(x: 174, y: 224), back = CGPoint(x: 274, y: 224)
        #expect(isClose(try zoomAfterPress(on: view, along: [back, out]), 1))
        #expect(isClose(view.contentView.bounds.midX, x + 100))
        #expect(isClose(try zoomAfterPress(on: view, along: [back, out, back]), 1))
    }

    @Test func aDragBegunDuringAZoomPansFromWhereItEnds() async throws {
        let view = try scrollView()
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        try #require(window.contentView).addSubview(view)
        func event(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: CGPoint(x: x, y: 224), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        view.zoom(to: 2, animated: true)
        try #require(NSWorkspace.shared.accessibilityDisplayShouldReduceMotion || view.magnification < 2)
        view.mouseDown(with: try event(.leftMouseDown, x: 274))
        view.mouseDragged(with: try event(.leftMouseDragged, x: 264))
        while view.magnification < 2 { try await Task.sleep(for: .milliseconds(10)) }
        let x = view.contentView.bounds.midX
        view.mouseDragged(with: try event(.leftMouseDragged, x: 254))
        view.mouseDragged(with: try event(.leftMouseDragged, x: 234))
        // 20 points at 200%; with motion reduced nothing animates, so 30.
        let reducesMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #expect(isClose(view.contentView.bounds.midX, x + (reducesMotion ? 15 : 10)))
    }

    @Test func aClickBesideTheImageDoesNothing() throws {
        let view = try scrollView()
        #expect(isClose(try zoomAfterPress(on: view, along: [CGPoint(x: 274, y: 10)]), 0.5))
    }

    @Test func aDriverFindsTheZoomOnScreen() throws {
        let saved = FileImageSavedZoom()
        let hidden = try scrollView(FileImageZoom(saved: saved)), shown = try scrollView(FileImageZoom(saved: saved))
        #expect(saved.onScreen == nil)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 548, height: 448), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(shown)
        #expect(saved.onScreen === shown.zoom)
        shown.removeFromSuperview()
        #expect(saved.onScreen == nil)
        withExtendedLifetime(hidden) {}
    }

    /// A Retina image's layer keeps every pixel though it draws at half size.
    @Test func theLayerHoldsEveryPixel() throws {
        let view = FileImageScrollView(zoom: FileImageZoom())
        view.show(try image(CGSize(width: 400, height: 200), size: CGSize(width: 200, height: 100)), isAnimated: false)
        let contents = try #require(view.documentView?.subviews.first?.layer?.contents)
        #expect(CFGetTypeID(contents as CFTypeRef) == CGImage.typeID)
        #expect((contents as! CGImage).width == 400)
        #expect(view.documentView?.frame.size == CGSize(width: 200, height: 100))
    }

    private var reducesMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    @Test func onlyARewrittenImageFades() throws {
        let view = try scrollView()
        let window = window(showing: view)
        #expect(view.layer?.animation(forKey: kCATransition) == nil)

        view.show(try image(CGSize(width: 1000, height: 500)), isAnimated: false)
        let fade = view.layer?.animation(forKey: kCATransition)
        #expect((fade == nil) == reducesMotion)
        #expect(reducesMotion || fade?.duration == ImageCrossfade.duration)
        withExtendedLifetime(window) {}
    }

    /// The layers under the image's scale undo it, and stay near the size of
    /// the view however large the zoomed image is.
    @Test(arguments: [0.5, 1, 8])
    func theChecksAndTheEdgeIgnoreTheZoom(magnification: CGFloat) throws {
        let view = FileImageScrollView(zoom: FileImageZoom())
        view.show(try image(CGSize(width: 20, height: 300), size: CGSize(width: 2000, height: 30_000)), isAnimated: false)
        view.setFrameSize(CGSize(width: 548, height: 448))
        view.zoom(to: magnification, keeping: CGPoint(x: 0, y: 12_345), animated: false)

        let layers = try #require(view.documentView?.layer?.sublayers)
        let checks = try #require(layers.first { $0.zPosition < 0 }), edge = try #require(layers.first { $0.zPosition > 0 })
        for layer in [checks, edge] {
            #expect(isClose(layer.affineTransform().a * magnification, 1))
            #expect(layer.bounds.width < 1000 && layer.bounds.height < 1000)
            #expect(layer.frame.intersection(view.contentView.bounds) == view.contentView.bounds.intersection(CGRect(x: 0, y: 0, width: 2000, height: 30_000)))
        }
        let pattern = ImageBackdrop.checkSize * 2 / magnification
        #expect(isClose((checks.frame.minY / pattern).rounded(), checks.frame.minY / pattern))
        #expect(edge.frame.minX == 0)
        // Off screen, so no line crosses the image.
        #expect(edge.frame.minY < view.contentView.bounds.minY - 1 && edge.frame.maxY > view.contentView.bounds.maxY + 1)
    }

    private func key(_ characters: String, _ modifiers: NSEvent.ModifierFlags = .command) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 0
        ))
    }

    @Test func theZoomKeysWorkOnlyWhileTheImageHasTheKeyboard() throws {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 548, height: 448), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let view = try scrollView()
        window.contentView?.addSubview(view)

        let field = NSTextView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        #expect(!view.performKeyEquivalent(with: try key("=")))
        view.takeKeyboard()
        #expect(window.firstResponder === view.documentView)
        #expect(view.performKeyEquivalent(with: try key("=")))
        #expect(view.performKeyEquivalent(with: try key("+", [.command, .shift])))
        #expect(view.performKeyEquivalent(with: try key("-")))
        #expect(view.performKeyEquivalent(with: try key("0")))
        #expect(!view.performKeyEquivalent(with: try key("0", [.command, .option])))
        #expect(!view.performKeyEquivalent(with: try key("s")))
    }
}
