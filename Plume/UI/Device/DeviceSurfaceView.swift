import AppKit
import QuartzCore
import SwiftUI

/// Draws a device's frames into its layer and turns mouse, scroll and key
/// events into device input. It streams only while it is in a visible
/// window, so a hidden or occluded tab costs nothing.
final class DeviceSurfaceView: NSView, DeviceFrameSink {
    var session: DeviceSession? {
        didSet {
            guard session !== oldValue else { return }
            if let oldValue, isSink { oldValue.removeSink(self) }
            isSink = false
            liftMouseTouch(to: oldValue)
            releaseHeldKeys(to: oldValue)
            updateSink()
        }
    }

    private static let foldFadeDuration: TimeInterval = 0.2

    private let contentsLayer = CALayer()
    var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var isSink = false
    private var imageSize: CGSize = .zero
    private var deviceRotation: DeviceRotation = .portrait
    /// Where the mouse holds a touch down.
    private var mouseTouch: DevicePoint?
    /// Owns the layer's surface until the next frame replaces it.
    private var presentedFrame: DeviceFrame?
    private var wheel = WheelAccumulator()
    private var previousFlags: NSEvent.ModifierFlags = []
    private var pressedAndroidKeys = AndroidPressedKeys()
    private var pressedSimulatorKeys = SimulatorPressedKeys()
    private var scrollDrag = SimulatorScrollDrag()
    private var occlusionObserver: NSObjectProtocol?
    private var resignKeyObserver: NSObjectProtocol?
    private var becomeKeyObserver: NSObjectProtocol?
    private var keyUpMonitor: Any?
    private var resizeWork: DispatchWorkItem?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
        contentsLayer.contentsGravity = .resizeAspect
        layer?.addSublayer(contentsLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setBackground(_ color: Color?) {
        let resolved = color.map(NSColor.init) ?? .windowBackgroundColor
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = resolved.cgColor
        }
    }

    var requestedPixelSize: CGSize {
        let scale = window?.backingScaleFactor ?? 2
        return CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
    }

    func present(_ frame: DeviceFrame) {
        let foldedAway = presentedFrame.flatMap { $0.isStill && !frame.isStill && $0.posture != frame.posture ? $0 : nil }
        imageSize = frame.pixelSize
        deviceRotation = frame.rotation
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let foldedAway, !reducesMotion() { fadeOut(foldedAway) }
        // A simulator's frames are its live framebuffer, the same surface each time, which Core
        // Animation doesn't redraw for an unchanged `contents`.
        if let surface = frame.surface, surface === presentedFrame?.surface {
            contentsLayer.markContentsChanged()
        } else {
            contentsLayer.contents = frame.layerContents
        }
        presentedFrame = frame
        layoutContentsLayer()
        CATransaction.commit()
    }

    /// Fades `frame` out over the screen that replaces it.
    private func fadeOut(_ frame: DeviceFrame) {
        let fading = CALayer()
        fading.contentsGravity = .resizeAspect
        fading.contents = frame.layerContents
        lay(fading, turned: frame.contentsRotation)
        layer?.insertSublayer(fading, above: contentsLayer)
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = Self.foldFadeDuration
        fading.opacity = 0
        CATransaction.begin()
        // Holding the frame keeps its surface alive.
        CATransaction.setCompletionBlock { withExtendedLifetime(frame) { fading.removeFromSuperlayer() } }
        fading.add(fade, forKey: "fold")
        CATransaction.commit()
    }

    private func layoutContentsLayer() {
        lay(contentsLayer, turned: presentedFrame?.contentsRotation ?? .portrait)
    }

    /// Turns the layer rather than the pixels, since a simulator's framebuffer always stays portrait.
    private func lay(_ layer: CALayer, turned rotation: DeviceRotation) {
        layer.setAffineTransform(.identity)
        layer.bounds = CGRect(origin: .zero, size: rotation.oriented(bounds.size))
        layer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        layer.setAffineTransform(CGAffineTransform(rotationAngle: rotation.clockwiseAngle))
    }

    // MARK: Visibility

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeWindowObservers()
        if window == nil {
            // The mouse-up and the rest of a scroll go to the window this left.
            liftMouseTouch(to: session)
            releaseHeldKeys()
            removeKeyUpMonitor()
        }
        if let window {
            occlusionObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateSink() }
            }
            // ⌘Tab away never delivers ⌘'s release.
            resignKeyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.releaseHeldKeys() }
            }
            // Caps Lock may have changed in another app, and focus stays on the surface across it.
            becomeKeyObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncCapsLockIfFocused() }
            }
        }
        updateSink()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutContentsLayer()
        CATransaction.commit()
        resizeWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.session?.sinkSizeChanged() }
        }
        resizeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    func detach() {
        resizeWork?.cancel()
        removeWindowObservers()
        removeKeyUpMonitor()
        session = nil
    }

    private func removeWindowObservers() {
        for observer in [occlusionObserver, resignKeyObserver, becomeKeyObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(observer)
        }
        occlusionObserver = nil
        resignKeyObserver = nil
        becomeKeyObserver = nil
    }

    private var isWindowVisible: Bool {
        #if DEBUG
        if Self.ignoresOcclusion { return window != nil }
        #endif
        return window?.occlusionState.contains(.visible) == true
    }

    #if DEBUG
    /// Every window reads occluded while the login session is locked, so an agent driving a debug
    /// build there sets `PLUME_DEVICE_IGNORE_OCCLUSION=1` to stream anyway.
    private static let ignoresOcclusion = ProcessInfo.processInfo.environment["PLUME_DEVICE_IGNORE_OCCLUSION"] == "1"
    #endif

    private func updateSink() {
        let shouldStream = session != nil && isWindowVisible
        guard shouldStream != isSink, let session else { return }
        isSink = shouldStream
        EmulatorLog.info("tab \(session.tabID.uuidString.prefix(8)) surface \(shouldStream ? "visible" : "hidden")")
        if shouldStream {
            session.addSink(self)
        } else {
            session.removeSink(self)
            contentsLayer.contents = nil
            presentedFrame = nil
        }
    }

    // MARK: Mouse

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = devicePoint(for: event, clamped: false)
        mouseTouch = point
        for input in Self.mouseDownInputs(liftingScroll: liftScrollDrag(), at: point) { session?.send(input) }
    }

    /// A click anywhere lifts a scroll's finger, but only one on the device image touches it.
    nonisolated static func mouseDownInputs(liftingScroll lift: [DeviceInput], at point: DevicePoint?) -> [DeviceInput] {
        lift + (point.map { [.touch(.down, $0)] } ?? [])
    }

    override func mouseDragged(with event: NSEvent) {
        guard mouseTouch != nil, let point = devicePoint(for: event, clamped: true) else { return }
        mouseTouch = point
        session?.send(.touch(.move, point))
    }

    override func mouseUp(with event: NSEvent) {
        if mouseTouch != nil, let point = devicePoint(for: event, clamped: true) { mouseTouch = point }
        liftMouseTouch(to: session)
    }

    private func liftMouseTouch(to session: DeviceSession?) {
        guard let point = mouseTouch else { return }
        mouseTouch = nil
        session?.send(.touch(.up, point))
    }

    override func scrollWheel(with event: NSEvent) {
        if let session, session.isSimulator, session.simulatorForm != .watch {
            guard mouseTouch == nil else { return }
            let steps = scrollDrag.handle(
                phase: event.phase,
                momentumPhase: event.momentumPhase,
                location: convert(event.locationInWindow, from: nil),
                deltaX: event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : 0,
                deltaY: event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : 0,
                isInsideImage: { devicePoint(forViewPoint: $0, clamped: false) != nil }
            )
            for step in steps {
                guard let point = devicePoint(forViewPoint: step.point, clamped: true) else { continue }
                session.send(.touch(step.phase, point))
            }
            return
        }
        if event.phase == .began { wheel.reset() }
        let delta = wheel.add(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            hasPreciseDeltas: event.hasPreciseScrollingDeltas
        )
        guard delta.dx != 0 || delta.dy != 0 else { return }
        session?.send(.scroll(at: devicePoint(for: event, clamped: false), dx: delta.dx, dy: delta.dy))
    }

    private func devicePoint(for event: NSEvent, clamped: Bool) -> DevicePoint? {
        devicePoint(forViewPoint: convert(event.locationInWindow, from: nil), clamped: clamped)
    }

    private func devicePoint(forViewPoint viewPoint: CGPoint, clamped: Bool) -> DevicePoint? {
        let deviceSize = naturalDeviceSize
        let point = DeviceCoordinateMapper.devicePoint(
            for: viewPoint,
            viewSize: bounds.size,
            imageSize: imageSize,
            deviceSize: deviceSize,
            rotation: deviceRotation,
            clampOutside: clamped
        )
        return point.map { DevicePoint(point: $0, deviceSize: deviceSize) }
    }

    /// Falls back to the frame itself, un-rotated, when status gave no size.
    private var naturalDeviceSize: CGSize {
        if let size = session?.deviceSize { return size }
        return deviceRotation.oriented(imageSize)
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        if keepsShortcutOnMac(event) {
            releaseHeldKeys()
            super.keyDown(with: event)
        } else if !forward(type: .keyDown, event: event) {
            super.keyDown(with: event)
        }
    }

    override func keyUp(with event: NSEvent) {
        if !forward(type: .keyUp, event: event) { super.keyUp(with: event) }
    }

    override func flagsChanged(with event: NSEvent) {
        _ = forward(type: .flagsChanged, event: event)
        previousFlags = event.modifierFlags
        super.flagsChanged(with: event)
    }

    /// Takes a ⌘ chord ahead of the menu bar, so one that isn't a Plume shortcut reaches the device as
    /// Meta plus the key, even where an Edit or Window item binds it. ⌘V pastes the Mac's clipboard
    /// instead, on every kind of device.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, event.modifierFlags.contains(.command), window?.firstResponder === self,
              session?.isConnected == true
        else { return super.performKeyEquivalent(with: event) }
        if keepsShortcutOnMac(event) {
            releaseHeldKeys()
            return false
        }
        if let action = DevicePasteShortcut.action(
            characters: event.charactersIgnoringModifiers, flags: event.modifierFlags, isRepeat: event.isARepeat
        ) {
            // Consumed even with no text, so the chord never falls through to the device as Meta+V.
            switch action {
            case .paste: paste(nil)
            case .releaseKeysOnly: releaseHeldKeys()
            }
            return true
        }
        guard forwardsAndroidKeys else { return super.performKeyEquivalent(with: event) }
        return forward(type: .keyDown, event: event)
    }

    @objc func paste(_ sender: Any?) {
        guard let session, session.isConnected else { return }
        // Lifts the Meta that ⌘ put down, whether or not there is text, so the device sees a plain paste
        // and the later ⌘ release is no lone Meta tap.
        releaseHeldKeys()
        guard let text = DevicePasteShortcut.text(from: .general) else { return }
        session.paste(text: text)
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        installKeyUpMonitor()
        syncCapsLock()
        return true
    }

    func deviceDidConnect() {
        syncCapsLockIfFocused()
    }

    private func syncCapsLockIfFocused() {
        guard window?.firstResponder === self else { return }
        syncCapsLock()
    }

    private func syncCapsLock() {
        guard let session, session.isSimulator else { return }
        session.send(SimulatorPressedKeys.capsLockSync(modifierFlags: NSEvent.modifierFlags))
    }

    override func resignFirstResponder() -> Bool {
        releaseHeldKeys()
        removeKeyUpMonitor()
        return super.resignFirstResponder()
    }

    /// AppKit never sends `keyUp(with:)` for a key released while ⌘ is held, so a forwarded ⌘ chord
    /// would leave its key down on the device. The monitor sees every key-up before dispatch and
    /// consumes the ones the device holds, so `keyUp(with:)` never sends them twice.
    private func installKeyUpMonitor() {
        guard keyUpMonitor == nil else { return }
        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] event in
            guard let self, event.window === window, window?.firstResponder === self,
                  pressedAndroidKeys.holds(keyCode: event.keyCode) || pressedSimulatorKeys.holds(keyCode: event.keyCode)
            else { return event }
            _ = forward(type: .keyUp, event: event)
            return nil
        }
    }

    private func removeKeyUpMonitor() {
        if let keyUpMonitor { NSEvent.removeMonitor(keyUpMonitor) }
        keyUpMonitor = nil
    }

    private var forwardsAndroidKeys: Bool { session?.isPhysical == true && session?.isConnected == true }

    private func keepsShortcutOnMac(_ event: NSEvent) -> Bool {
        forwardsAndroidKeys && AndroidShortcutPolicy.keepsOnMac(
            characters: event.charactersIgnoringModifiers,
            flags: event.modifierFlags,
            keepsPlumeShortcuts: AppSettings.shared.keepsPlumeShortcutsOnMac,
            isPlumeShortcut: { TerminalShortcutMonitor.isClaimed(characters: $0, flags: $1) }
        )
    }

    /// Lifts every key the device holds, so focus leaving or a Plume shortcut firing mid-chord never
    /// leaves a key or Meta stuck down.
    private func releaseHeldKeys() {
        releaseHeldKeys(to: session)
    }

    private func releaseHeldKeys(to session: DeviceSession?) {
        let inputs = liftScrollDrag() + pressedAndroidKeys.releaseAll().map(DeviceInput.androidKey) + pressedSimulatorKeys.releaseAll()
        guard let session, session.isConnected else { return }
        for input in inputs { session.send(input) }
    }

    /// Ends a scroll drag, lifting its finger if down, and drops one armed but not yet down.
    private func liftScrollDrag() -> [DeviceInput] {
        scrollDrag.reset().compactMap { step in
            devicePoint(forViewPoint: step.point, clamped: true).map { DeviceInput.touch(step.phase, $0) }
        }
    }

    private func forward(type: KeyEventType, event: NSEvent) -> Bool {
        guard let session, session.isConnected else { return false }
        let inputs: [DeviceInput]
        switch DeviceKeyRoute(isPhysical: session.isPhysical, isSimulator: session.isSimulator) {
        case .simulator:
            guard let keys = pressedSimulatorKeys.inputs(
                type: type,
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags,
                isRepeat: type == .keyDown && event.isARepeat
            ) else { return false }
            inputs = keys
        case .android:
            guard let keys = pressedAndroidKeys.inputs(
                type: type,
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags,
                characters: type == .flagsChanged ? nil : event.characters,
                charactersIgnoringModifiers: type == .flagsChanged ? nil : event.charactersIgnoringModifiers,
                isRepeat: type == .keyDown && event.isARepeat
            ) else { return false }
            inputs = keys.map { .androidKey($0) }
        case .emulator:
            let keys = EmulatorKeyMapper.keyEvents(
                type: type,
                keyCode: event.keyCode,
                modifierFlags: event.modifierFlags,
                previousFlags: previousFlags
            )
            guard !keys.isEmpty else { return false }
            inputs = keys.map { .emulatorKey($0) }
        }
        for input in inputs { session.send(input) }
        return true
    }
}

extension DeviceSurfaceView: MenuShortcutYielding {
    func keepsChordFromMenu(_ event: NSEvent) -> Bool {
        forwardsAndroidKeys && event.modifierFlags.contains(.command) && !keepsShortcutOnMac(event)
    }

    func menuWillPerformShortcut() {
        releaseHeldKeys()
    }
}

extension DeviceSurfaceView: NSUserInterfaceValidations {
    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard item.action == #selector(paste(_:)) else { return true }
        return session?.isConnected == true && NSPasteboard.general.availableType(from: [.string]) != nil
    }
}

private extension CALayer {
    /// Core Animation's own way to redraw an IOSurface drawn into in place, as WebKit and Chromium
    /// use it. It is private API, so a layer without it gets its contents set again instead.
    func markContentsChanged() {
        let selector = NSSelectorFromString("setContentsChanged")
        if responds(to: selector) {
            perform(selector)
        } else {
            let contents = self.contents
            self.contents = nil
            self.contents = contents
        }
    }
}

struct DeviceSurface: NSViewRepresentable {
    let session: DeviceSession
    var background: Color?

    func makeNSView(context: Context) -> DeviceSurfaceView {
        let view = DeviceSurfaceView(frame: .zero)
        view.session = session
        view.setBackground(background)
        return view
    }

    func updateNSView(_ view: DeviceSurfaceView, context: Context) {
        view.session = session
        view.setBackground(background)
    }

    static func dismantleNSView(_ view: DeviceSurfaceView, coordinator: ()) {
        view.detach()
    }
}
