import AppKit

/// Keeps keys typed while a task switch mounts its content from reaching
/// the outgoing task.
///
/// A switch mounts the incoming composer or terminal a few turns after the
/// selection changes, and until then the outgoing task's terminal or
/// composer would still take keys: `ls⏎` typed right after ⌘] could run in
/// the wrong shell. So the switch moves first responder from the outgoing
/// content to a responder that drops plain typing, silently. It moves
/// synchronously, as the selection changes: AppKit may already hold the
/// next key event, and dispatches it before any deferred work runs.
/// It holds focus until the incoming content claims it, or `holdLimit` passes.
/// A key equivalent never reaches `keyDown`, so ⌘ shortcuts keep working.
@MainActor
final class SwitchKeyGuard {
    private static let instances = NSMapTable<NSWindow, SwitchKeyGuard>.weakToStrongObjects()

    static func forWindow(_ window: NSWindow) -> SwitchKeyGuard {
        if let existing = instances.object(forKey: window) { return existing }
        let keyGuard = SwitchKeyGuard(window: window)
        instances.setObject(keyGuard, forKey: window)
        return keyGuard
    }

    /// Whether a key typed during a switch is dropped rather than passed on.
    nonisolated static func drops(modifiers: NSEvent.ModifierFlags) -> Bool {
        !modifiers.contains(.command)
    }

    /// Shorter than `ContentReadiness.defaultTimeout`, so a stuck load
    /// stops dropping typing well before its reveal gives up.
    static let holdLimit: TimeInterval = 1.5

    private weak var window: NSWindow?
    private lazy var responder = KeySink()
    private var timeout: DispatchWorkItem?

    private init(window: NSWindow) {
        self.window = window
    }

    /// Guards a task switch in `window`, whose tab content is about to be
    /// replaced.
    static func begin(in window: NSWindow) {
        guard let contentArea = SwitchTransitionController.controller(for: window)?.contentArea else { return }
        forWindow(window).begin(contentArea: contentArea)
    }

    /// Takes focus for a switch if first responder is in `contentArea`, the
    /// tab content being replaced, or nowhere. A sidebar or other control
    /// outside it keeps its focus, so arrowing through the sidebar still
    /// works.
    func begin(contentArea: NSView) {
        guard let window, contentArea.window === window else { return }
        // Resigning a responder whose mouse-tracking loop is on the stack
        // hangs the main thread (docs/selectable-text-link-hang.md).
        if RunLoop.current.currentMode == .eventTracking {
            RunLoop.main.perform(inModes: [.default]) { [weak self, weak contentArea] in
                MainActor.assumeIsolated {
                    if let contentArea { self?.begin(contentArea: contentArea) }
                }
            }
            return
        }
        let current = window.firstResponder
        if current !== responder {
            let inContent = current is NSView
                && PaneAnchor.firstResponder(of: window, isWithin: contentArea.convert(contentArea.bounds, to: nil))
            guard current == nil || current === window || inContent else { return }
            if responder.superview == nil { window.contentView?.addSubview(responder) }
            guard window.makeFirstResponder(responder) else { return }
        }
        restartTimeout()
    }

    private func restartTimeout() {
        timeout?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.expire() }
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.holdLimit, execute: work)
    }

    private func expire() {
        timeout = nil
        guard let window, window.firstResponder === responder else { return }
        window.makeFirstResponder(nil)
    }

    private final class KeySink: NSView {
        override var acceptsFirstResponder: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func keyDown(with event: NSEvent) {
            if !SwitchKeyGuard.drops(modifiers: event.modifierFlags) { super.keyDown(with: event) }
        }
    }
}
