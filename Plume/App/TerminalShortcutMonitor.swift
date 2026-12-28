import AppKit
import os

/// Gives the menu bar first refusal on Plume's own shortcuts, so they still
/// work while a terminal surface holds keyboard focus.
///
/// A focused ghostty surface consumes Command chords before the menu ever sees
/// them: `AppTerminalView.performKeyEquivalent` claims any chord the user's
/// ghostty config binds (`cmd+t`, `cmd+w` and `cmd+1`…`cmd+9` are common
/// defaults), and AppKit offers the key window's views their
/// `performKeyEquivalent` *before* the main menu's. Whatever the surface takes
/// there never reaches `PlumeCommands`.
///
/// A local `.keyDown` monitor runs ahead of that dispatch, which is the only
/// place to intervene without editing the pinned package's view.
@MainActor
final class TerminalShortcutMonitor {
    static let shared = TerminalShortcutMonitor()

    private var monitor: Any?

    private init() {}

    /// Installs the monitor, once. Safe to call repeatedly; later calls are
    /// no-ops, so no launch path can end up with two monitors racing to claim
    /// the same event.
    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            return self.handle(event) ? nil : event
        }
    }

    func uninstall() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
    }

    /// Returns whether the event was consumed. Anything not consumed is
    /// returned to AppKit untouched, so every key Plume does not bind reaches
    /// the terminal exactly as before.
    func handle(
        _ event: NSEvent,
        shortcuts: [MenuShortcut] = PlumeShortcuts.all,
        menu: NSMenu? = NSApp.mainMenu
    ) -> Bool {
        let yielding = event.window?.firstResponder as? MenuShortcutYielding
        if yielding?.keepsChordFromMenu(event) == true { return false }
        guard Self.isClaimed(shortcuts: shortcuts, characters: event.charactersIgnoringModifiers, flags: event.modifierFlags)
        else { return false }
        yielding?.menuWillPerformShortcut()

        // `performKeyEquivalent` respects each item's `disabled` state, so a
        // command with no selected task declines here and the chord falls
        // through to the terminal rather than vanishing.
        let handled = menu?.performKeyEquivalent(with: event) ?? false
        Log.app.debug(
            "shortcut monitor claimed \(event.charactersIgnoringModifiers ?? "?", privacy: .public); menu handled it: \(handled, privacy: .public)"
        )
        return handled
    }

    /// Whether this chord belongs to the menu bar — either one `PlumeCommands`
    /// binds or one of AppKit's own reserved chords — and so should be offered
    /// to the menu ahead of the terminal.
    ///
    /// Narrowed to Command-bearing chords by `MenuShortcut.isClaimable` — the
    /// terminal keeps every bare key, every Control chord, and every Option
    /// chord that Command does not also cover.
    ///
    /// `shortcuts` defaults to what `PlumeCommands` binds now. A test passes
    /// its own set rather than the live one, whose rebindable half is
    /// whatever the developer running the test last chose.
    /// `systemMenuShortcuts` is always added on top, live or in a test, since
    /// those chords are neither bound by `PlumeCommands` nor rebindable.
    static func isClaimed(
        shortcuts: [MenuShortcut] = PlumeShortcuts.all,
        characters: String?,
        flags: NSEvent.ModifierFlags
    ) -> Bool {
        (shortcuts + systemMenuShortcuts).contains { $0.matches(characters: characters, flags: flags) }
    }

    /// Chords AppKit adds to the app menu on its own — Settings, Hide, Quit —
    /// with no button in `PlumeCommands` behind them, so they never appear in
    /// `PlumeShortcuts.all`. Without this list, ⌘, opens no Settings window
    /// and ⌘Q/⌘H do nothing while a terminal has focus.
    private static let systemMenuShortcuts: [MenuShortcut] = [
        MenuShortcut(","), // Settings…
        MenuShortcut("h"), // Hide Plume
        MenuShortcut("q"), // Quit Plume
    ]
}

/// A first responder that forwards keys somewhere else, a device say, and so has a say in which
/// chords the monitor hands to the menu.
@MainActor
protocol MenuShortcutYielding: AnyObject {
    /// True keeps the chord away from the monitor, so the responder's own `performKeyEquivalent`
    /// handles it.
    func keepsChordFromMenu(_ event: NSEvent) -> Bool
    /// Called just before the menu is offered a chord this responder will never see.
    func menuWillPerformShortcut()
}
