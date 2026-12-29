#if DEBUG
import AppKit

/// Posts a left click into a window from inside the process, without
/// activating the app or moving the pointer. The overlay cursor moves there
/// first and a ring marks the click.
@MainActor
enum SyntheticClick {
    /// With the up queued right behind the down, AppKit's tracking loop exits
    /// before it pumps the run loop, which a human click always lets it do.
    static let releaseDelay: Duration = .milliseconds(150)

    static let dragStepDelay: Duration = .milliseconds(30)

    /// What happens after the mouse-down, each after its delay.
    struct FollowUp {
        let delay: Duration
        let action: @MainActor () -> Void
    }

    /// `point` is in the window's AppKit coordinates. The window is made key
    /// (not activated) first, so a first mouse-down is not swallowed. False
    /// when the app never took the mouse-up off its queue.
    @discardableResult
    static func perform(
        at point: NSPoint, in window: NSWindow, clickCount: Int = 1, modifiers: NSEvent.ModifierFlags = [], hold: Duration = releaseDelay
    ) async -> Bool {
        guard let down = event(.leftMouseDown, at: point, in: window, clickCount: clickCount, modifiers: modifiers),
              let up = event(.leftMouseUp, at: point, in: window, clickCount: clickCount, modifiers: modifiers)
        else { return false }
        SyntheticHover.move(to: point, in: window)
        ControlOverlay.overlay(for: window).flashClick(at: point)
        window.makeKey()
        return await deliver(
            down, at: point, in: window, mouseUp: up.eventNumber, then: [FollowUp(delay: hold) { NSApp.postEvent(up, atStart: false) }]
        )
    }

    /// Down at `start`, `steps` drag events along the line, up at `end`.
    static func drag(from start: NSPoint, to end: NSPoint, in window: NSWindow, clickCount: Int = 1, steps: Int = 10) async {
        guard let down = event(.leftMouseDown, at: start, in: window, clickCount: clickCount) else { return }
        SyntheticHover.move(to: start, in: window)
        ControlOverlay.overlay(for: window).flashClick(at: start)
        window.makeKey()
        let upNumber = takeEventNumber()
        let count = max(steps, 1)
        var followUps: [FollowUp] = []
        for step in 1...count {
            let fraction = CGFloat(step) / CGFloat(count)
            let point = NSPoint(x: start.x + (end.x - start.x) * fraction, y: start.y + (end.y - start.y) * fraction)
            // Each event is made when it is posted, so its timestamp and a
            // gesture's measured velocity follow the real step timing.
            followUps.append(FollowUp(delay: step == 1 ? releaseDelay : dragStepDelay) {
                SyntheticHover.move(to: point, in: window)
                if let dragged = event(.leftMouseDragged, at: point, in: window, clickCount: clickCount) {
                    NSApp.postEvent(dragged, atStart: false)
                }
            })
        }
        followUps.append(FollowUp(delay: dragStepDelay) {
            if let up = event(.leftMouseUp, at: end, in: window, clickCount: clickCount, number: upNumber) {
                NSApp.postEvent(up, atStart: false)
            }
        })
        await deliver(down, at: start, in: window, mouseUp: upNumber, then: followUps)
    }

    /// The view `NSWindow` sends a mouse-down at `point` to. `point` is in
    /// the window's AppKit coordinates, which are the frame view's own.
    static func hitView(at point: NSPoint, in window: NSWindow) -> NSView? {
        guard let content = window.contentView else { return nil }
        let root = content.superview ?? content
        return root.hitTest(root.superview.map { $0.convert(point, from: nil) } ?? point)
    }

    /// The view that must be made to accept first mouse for a mouse-down at
    /// `point` to reach it, or nil when posting it reaches the view.
    ///
    /// A driven instance is never active, so its window is never key, and
    /// `NSWindow` spends the first click on a non-key window making it key
    /// unless the view under it accepts first mouse. `NSTextView` does not,
    /// so a posted click never reaches the composer at all.
    static func viewRefusingFirstMouse(at point: NSPoint, in window: NSWindow, for down: NSEvent) -> NSView? {
        guard !window.isKeyWindow, let view = hitView(at: point, in: window), !view.acceptsFirstMouse(for: down) else { return nil }
        return view
    }

    @discardableResult
    private static func deliver(
        _ down: NSEvent, at point: NSPoint, in window: NSWindow, mouseUp: Int, then followUps: [FollowUp]
    ) async -> Bool {
        installWindowHook()
        let watch = MouseUpWatch(eventNumber: mouseUp)
        defer { watch.stop() }
        if let view = viewRefusingFirstMouse(at: point, in: window, for: down) {
            directDeliveries[down.eventNumber] = DirectDelivery(view: view)
        }
        let runner = FollowUpRunner(followUps)
        runner.schedule()
        NSApp.postEvent(down, atStart: false)
        try? await Task.sleep(for: followUps.reduce(.zero) { $0 + $1.delay })
        // A busy run loop can dequeue the mouse-down late; returning first
        // would let it land after the caller's next step. Past the deadline
        // the delivery stays pending, or a later mouse-down would be spent
        // on making the window key.
        var deadline = ContinuousClock.now + .seconds(2)
        var remaining = runner.remaining
        while runner.remaining > 0 || directDeliveries[down.eventNumber] != nil, ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(10))
            // A view that handles each drag event slowly still gets them spaced.
            if runner.remaining < remaining {
                remaining = runner.remaining
                deadline = ContinuousClock.now + .seconds(2)
            }
        }
        runner.flush()
        return await watch.wait()
    }

    /// A posted mouse-down whose `view` must accept first mouse while its
    /// window handles it. Posting it first runs every local `NSEvent`
    /// monitor, as a real click does; only the window's own first-click
    /// handling is skipped.
    private struct DirectDelivery {
        weak var view: NSView?
    }

    /// Keyed by the mouse-down's event number.
    private static var directDeliveries: [Int: DirectDelivery] = [:]
    private static var nextEventNumber = 4242

    /// The view that accepts first mouse for the mouse-down being handled.
    private static var firstMouseView: NSView?
    private static var classesAcceptingFirstMouse: Set<ObjectIdentifier> = []

    /// Called from `NSWindow.sendEvent(_:)` before the window handles
    /// `event`. True when the event is the pending mouse-down, whose view now
    /// accepts first mouse until `finishDelivery()`.
    fileprivate static func beginDelivery(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard event.type == .leftMouseDown, let pending = directDeliveries.removeValue(forKey: event.eventNumber),
              let view = pending.view, view.window === window
        else { return false }
        if view.acceptsFirstResponder, window.firstResponder !== view { window.makeFirstResponder(view) }
        acceptFirstMouse(in: view)
        firstMouseView = view
        return true
    }

    fileprivate static func finishDelivery() {
        firstMouseView = nil
    }

    /// Overrides `acceptsFirstMouse(for:)` on the view's class to answer true
    /// for `firstMouseView`. The window then hands the click to the view
    /// itself, the way it hands a real one, so gesture recognizers see it
    /// too; calling `mouseDown(with:)` directly skips them, and a SwiftUI
    /// `onTapGesture` never fires.
    private static func acceptFirstMouse(in view: NSView) {
        guard let viewClass = object_getClass(view),
              classesAcceptingFirstMouse.insert(ObjectIdentifier(viewClass)).inserted
        else { return }
        let selector = #selector(NSView.acceptsFirstMouse(for:))
        guard let method = class_getInstanceMethod(viewClass, selector) else { return }
        typealias AcceptsFirstMouse = @convention(c) (NSView, Selector, NSEvent?) -> Bool
        let inherited = unsafeBitCast(method_getImplementation(method), to: AcceptsFirstMouse.self)
        let replacement: @convention(block) (NSView, NSEvent?) -> Bool = { view, event in
            MainActor.assumeIsolated { firstMouseView === view } || inherited(view, selector, event)
        }
        let implementation = imp_implementationWithBlock(replacement)
        // Adds an override when the class inherits the method, so its
        // superclass and siblings keep their own answer.
        if !class_addMethod(viewClass, selector, implementation, method_getTypeEncoding(method)) {
            method_setImplementation(method, implementation)
        }
    }

    /// The event numbers posted and not handled yet.
    private static var postedNumbers: Set<Int> = []

    /// The modifiers of the posted event a window is handling.
    private static var handledModifiers: NSEvent.ModifierFlags?

    /// `NSTextView` reads the keyboard's modifiers instead of the event's, so
    /// a Shift the user holds while typing elsewhere would extend a posted
    /// click's selection, and the click's own Shift would do nothing.
    private static func installModifiersHook() {
        guard let method = class_getClassMethod(NSEvent.self, #selector(getter: NSEvent.modifierFlags)) else { return }
        typealias ModifierFlags = @convention(c) (AnyObject, Selector) -> UInt
        let original = unsafeBitCast(method_getImplementation(method), to: ModifierFlags.self)
        let replacement: @convention(block) (AnyObject) -> UInt = { target in
            let handled = Thread.isMainThread ? MainActor.assumeIsolated { handledModifiers } : nil
            return handled?.rawValue ?? original(target, #selector(getter: NSEvent.modifierFlags))
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    /// Routes `NSWindow.sendEvent(_:)` through `beginDelivery` first. A
    /// window spends a mouse-down on a view that refuses first mouse making
    /// itself key, which a never-active instance's window never becomes.
    static func installWindowHook() {
        guard !isHookInstalled else { return }
        isHookInstalled = true
        installModifiersHook()
        let selector = #selector(NSWindow.sendEvent(_:))
        guard let method = class_getInstanceMethod(NSWindow.self, selector) else { return }
        typealias SendEvent = @convention(c) (NSWindow, Selector, NSEvent) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: SendEvent.self)
        let replacement: @convention(block) (NSWindow, NSEvent) -> Void = { window, event in
            MainActor.assumeIsolated {
                let outerModifiers = handledModifiers
                handledModifiers = takePosted(event) ? event.modifierFlags : nil
                defer { handledModifiers = outerModifiers }
                let delivering = beginDelivery(event, in: window)
                original(window, selector, event)
                if delivering { finishDelivery() }
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }

    private static var isHookInstalled = false

    /// Whether this type posted `event`, true only the first time.
    private static func takePosted(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .leftMouseDragged, .leftMouseUp: postedNumbers.remove(event.eventNumber) != nil
        default: false
        }
    }

    private static func takeEventNumber() -> Int {
        nextEventNumber += 1
        postedNumbers.insert(nextEventNumber)
        return nextEventNumber
    }

    private static func event(
        _ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow, clickCount: Int, modifiers: NSEvent.ModifierFlags = [],
        number: Int? = nil
    ) -> NSEvent? {
        NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: number ?? takeEventNumber(), clickCount: clickCount, pressure: type == .leftMouseUp ? 0 : 1
        )
    }
}

/// Notes when the app takes a posted mouse-up off its queue. Posting only
/// queues it, and asking the queue with `nextEvent` would run the run loop
/// inside the caller's task, where a block that opens a menu or a modal stalls
/// every main-actor job.
@MainActor
private final class MouseUpWatch {
    private let eventNumber: Int
    private var isSeen = false
    private var monitor: Any?

    init(eventNumber: Int) {
        self.eventNumber = eventNumber
        Self.installEventHook()
        Self.active[eventNumber] = self
        // `NSApplication.run` can dequeue without going through the hooked
        // method, and a tracking loop dequeues without running monitors.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
            if event.eventNumber == eventNumber { self?.isSeen = true }
            return event
        }
    }

    func wait() async -> Bool {
        let deadline = ContinuousClock.now + .seconds(2)
        while !isSeen, ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return isSeen }
        }
        // The event is seen just before it is handled.
        await Task.yield()
        return isSeen
    }

    func stop() {
        Self.active[eventNumber] = nil
        monitor.map(NSEvent.removeMonitor)
        monitor = nil
    }

    private static var active: [Int: MouseUpWatch] = [:]
    private static var isHookInstalled = false

    private static func installEventHook() {
        guard !isHookInstalled else { return }
        isHookInstalled = true
        let selector = #selector(NSApplication.nextEvent(matching:until:inMode:dequeue:))
        guard let method = class_getInstanceMethod(NSApplication.self, selector) else { return }
        typealias NextEvent = @convention(c) (NSApplication, Selector, UInt64, NSDate?, NSString, Bool) -> NSEvent?
        let original = unsafeBitCast(method_getImplementation(method), to: NextEvent.self)
        let replacement: @convention(block) (NSApplication, UInt64, NSDate?, NSString, Bool) -> NSEvent? = {
            app, mask, date, mode, dequeue in
            let event = original(app, selector, mask, date, mode, dequeue)
            if dequeue, let event, event.type == .leftMouseUp {
                MainActor.assumeIsolated { active[event.eventNumber]?.isSeen = true }
            }
            return event
        }
        method_setImplementation(method, imp_implementationWithBlock(replacement))
    }
}

/// Runs follow-ups in order, from timers in the common run-loop modes. A view's
/// tracking loop runs the run loop in event-tracking mode until the mouse-up,
/// and other main-actor work can hold back a sleeping task for as long as that
/// loop runs, so a task can't be what posts the mouse-up.
@MainActor
private final class FollowUpRunner: NSObject {
    private var pending: [SyntheticClick.FollowUp]
    private var timer: Timer?

    var remaining: Int { pending.count }

    init(_ followUps: [SyntheticClick.FollowUp]) {
        pending = followUps
    }

    /// Each timer starts once the one before it has fired, so a stall delays
    /// the remaining drag steps instead of bunching them together.
    func schedule() {
        guard let next = pending.first else { return }
        let timer = Timer(timeInterval: next.delay / .seconds(1), target: self, selector: #selector(fire), userInfo: nil, repeats: false)
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    @objc private func fire() {
        guard !pending.isEmpty else { return }
        pending.removeFirst().action()
        schedule()
    }

    /// Runs whatever has not fired yet, so the mouse-up is never lost.
    func flush() {
        timer?.invalidate()
        while !pending.isEmpty { pending.removeFirst().action() }
    }
}
#endif
