# Keyboard shortcuts

Plume binds two kinds of chord. The fixed ones (⌘W, ⌘S, ⌘O, ⌘1…⌘9, `⌘\` to split or close the split, `⌥⌘\` to focus the other pane) live as `static let`s on `PlumeShortcuts`. The rest are rebindable, stored per action in `ShortcutBindings` and persisted to `UserDefaults` as one JSON blob: the four new-item commands, the four cycling commands (next/previous tab, next/previous task), Send Now, Home, the web tab's five commands and the composer's four formatting keys.

An image tab also answers ⌘+, ⌘=, ⌘− and ⌘0, only while the image is first responder. They are not in `PlumeShortcuts` and have no menu item; `docs/markdown-editor.md` covers them.

The new-item commands pair agent with terminal by modifier. ⌘N (New Agent Task) selects Home and focuses its composer, filling the destination from the selected task. ⌥⌘N (New Terminal Task) creates a task at once with a terminal as its first tab. ⌘T (New Chat Tab) and ⌥⌘T (New Terminal Tab) add a tab to the selected task. ⇧⌘N stays unbound. A stored blob from before an action existed has no entry for it, so the action decodes onto its default.

## Home

View ▸ Home selects Home, the overview. It ships on ⇧⌘H, since ⌘H is macOS's Hide and the system menu claims it (`TerminalShortcutMonitor.systemMenuShortcuts`). It works with no task selected, through the `showHomeAction` focused scene value `MainWindow` publishes.

## Find in the chat

Edit ▸ Find holds Find… (⌘F), Find Next (⌘G) and Find Previous (⇧⌘G), fixed chords on `PlumeShortcuts`. They act on the focused pane's chat tab through the `chatFindCommands` focused scene value, and read disabled anywhere else. They are not in `PlumeShortcuts.fixed`, so `TerminalShortcutMonitor` never claims them and a focused terminal keeps ⌘F and ⌘G. They are in `PlumeShortcuts.reserved` instead, which `ShortcutBindings.assign` refuses and `noTwoDefaultOrFixedChordsCollide` checks. When `assign` refuses a recorded chord, Settings ▸ Shortcuts beeps and notes under the action that the chord is reserved for Find. A binding stored before its chord was reserved is dropped when the bindings decode, so the action falls back to its default and the chord stays with find. `docs/chat-list.md` covers the find bar itself. Below them, Search All Conversations… (⇧⌘F) is a rebindable `ShortcutAction` that focuses the sidebar's search field (`docs/search.md`).

## An action can ship with no chord

`ShortcutAction.defaultShortcut` is optional. Send Now's is nil, so its Tab menu item carries no key equivalent until the user records one, and reset leaves it unbound again. ⌃↩ is not an option for it: the composer's text view opens its context menu on that key. The item runs the focused chat tab composer's send-now through the `sendNowAction` focused scene value, which only the visible composer of the focused pane publishes, and only on a headless tab with a draft or a queue to send.

In a split task, each pane has its own strip, and the tab chords act on the focused pane only. ⌘1…⌘9 count within its strip, and Next and Previous Tab wrap within it. `TaskStore.selectTab(atIndex:in:)` and `TaskStore.cycleTab(by:in:)` own this. `⌘\` while unsplit moves the focused tab into a new right pane, and is disabled when the task has one tab. `⇧⌘\` is left alone because AppKit's Show All Tabs uses it.

Three layers have to agree for a chord to work.

1. **`PlumeCommands`** builds the menu item and gives it a `.keyboardShortcut`.
2. **`ShortcutMenuApplier`** writes later rebinds onto that built item.
3. **`TerminalShortcutMonitor`** claims the chord back from a focused terminal, which would otherwise consume it before the menu is offered anything.

## A rebind does not reach the menu on its own

**SwiftUI never re-evaluates a `Commands` body for a changed binding.** A `View` body re-renders when an `@Observable` it read changes; a `Commands` body does not. The menu is built once, from whatever `AppSettings.shared.shortcutBindings` held at launch, and keeps that chord for the life of the process.

That shipped as a complete failure of the feature: every chord recorded in Settings did nothing, and the chord it replaced went on working. Holding `AppSettings` as `@State` on the `Commands` struct does not fix it — the body still is not re-evaluated.

So `ShortcutMenuApplier` sets `keyEquivalent` and `keyEquivalentModifierMask` on the `NSMenuItem` directly. `AppDelegate` drives it from `AppSettings.shortcutBindingsStream`, once at launch and again on every change. Items are found by title, because a `Commands` `Button` carries no tag or identifier into AppKit — renaming a menu item means renaming `ShortcutAction.label` with it, and `apply` returns the actions it found so a drifted title is visible rather than silent.

## Shift-Tab is backtab

AppKit reports ⇧⇥ as backtab (U+0019) in both `characters` and `charactersIgnoringModifiers`, and a menu item whose key equivalent is a plain tab never matches it. A chord stores Tab as `\t` either way, and `MenuShortcut.menuItemKeyEquivalent` writes backtab onto the item when the chord has Shift. Next Provider (⌥⇧⇥) depends on it; `MenuKeyEquivalentTests` pins it.

## Web tab commands stay with the terminal

Open Location… (⌘L), Reload Page (⌘R), Stop Loading (⌘.), Back and Forward sit in the Tab menu and act on the focused pane's web tab through the `webPageCommands` focused scene value, so they read disabled anywhere else. They are `ShortcutAction.webTabActions`, outside `menuActions`, so `ShortcutBindings.all` leaves them out and `TerminalShortcutMonitor` never claims them: a focused terminal's program keeps ⌘L and ⌘R. A disabled item declines the chord, so it also falls through to whatever else has focus. `ShortcutMenuApplier` walks `menuActions` and `webTabActions` both, and Settings ▸ Shortcuts lists them in their own section.

Back and Forward ship with no chord. Safari's ⌘[ and ⌘] are Previous Task and Next Task here, and a default never takes a chord another action holds.

## Composer formatting chords have no menu item

Bold, Italic, Code and Link (⌘B, ⌘I, ⌘E, ⌘K by default) are `ShortcutAction`s too, but `MarkdownComposerTextView.performKeyEquivalent` handles them, reading `AppSettings.shared.shortcutBindings` at event time through `ComposerInlineFormatting.Style.init(characters:flags:bindings:)`. Neither `ShortcutAction.menuActions`, which `ShortcutMenuApplier` walks, nor `ShortcutBindings.all` includes the composer actions, so the terminal monitor never claims them. Settings ▸ Shortcuts lists them in their own section. Delete is a valid key: it is stored as `MenuShortcut.backspace` and shown as ⌫.

## An Option chord is a usable binding

⌥J composes to ∆ on a US layout, so it looks like a chord AppKit could never match. It matches anyway: a menu key equivalent is compared against the key's label, not against what the chord types. `MenuKeyEquivalentTests` pins this, including the ⌘ and ⌘⌥ cases.

What an Option chord does cost is the terminal. `MenuShortcut.isClaimable` lets the monitor take Command chords unconditionally — Command never reaches a program over a PTY — and Option chords only because the user asked for one by binding it. The shell loses that key inside a terminal tab. Bare keys and Control chords always stay with the terminal.

## Verifying a shortcut change

`docs/control-server.md` has `key` and `menu`. Together they answer the two questions that matter:

- `menu` says what chord the item actually carries, as against what `PlumeCommands` asked for. A rebind that has not reached the menu shows up here immediately.
- `key` posts a real `NSEvent` through the whole dispatch path and reports `handledBy` — the item that owns the chord.

**A scratch instance cannot prove the action ran.** Every command gated on a `focusedSceneValue` — the whole Tab menu, most of the File menu — reads disabled unless the app's scene is active, and a hidden instance's never is. `handledByEnabled` reports that, so a no-op there is not evidence of a bug. Confirming the action itself still needs a frontmost app.

## Removing a task from the keyboard

- **Delete / Backspace** on the sidebar list archives the selected task, or deletes it when it never started (`KeyboardRemoval.verbForDeleteKey`). It is `.onDeleteCommand` on the sidebar's scroll view, which fires only while the sidebar has focus, so Delete in a text field never reaches it. Clicking a row gives the sidebar focus. Both paths go through `requestRemoval`, so confirmations still appear.
- **⌘W** on a task with no tabs deletes the task instead of closing the window (`KeyboardRemoval.deletesTaskOnClose`). With no task selected it still closes the window.

## AppKit's own menu items need claiming too

Settings (⌘,), Hide (⌘H) and Quit (⌘Q) come from AppKit's standard app menu, not from a button in `PlumeCommands`, so they are absent from `PlumeShortcuts.all`. A focused terminal's `performKeyEquivalent` still runs before the main menu's, so without a separate claim these three do nothing while a terminal has focus. `TerminalShortcutMonitor.systemMenuShortcuts` lists them and `isClaimed` always adds it on top of whatever `shortcuts` it was given.

Undo/Cut/Copy/Paste/Select All (⌘Z/X/C/V/A) are the same kind of automatic item and are deliberately *not* in that list: a terminal needs them for its own editing and clipboard, and claiming them back would break that.

## Physical device tabs

A focused physical Android device tab keeps the same chords `TerminalShortcutMonitor` claims and sends every other ⌘ chord to the device as Meta plus the key. Settings ▸ Shortcuts ▸ Devices ▸ "Intercept Plume keyboard shortcuts" turned off sends it every ⌘ chord, Plume's own included: the surface answers `MenuShortcutYielding.keepsChordFromMenu`, so the monitor leaves the chord alone, and takes it in `performKeyEquivalent` before the menu. Before the monitor hands the menu a chord, it calls `menuWillPerformShortcut`, which releases every key the device holds. `docs/android-physical-device.md` has the details.

## Tests must not read the live bindings

`PlumeShortcuts.all` reads `AppSettings.shared`, so a test asserting against the shipped chords fails on any machine whose owner has rebound one. Pass an explicit set instead: `PlumeShortcuts.all(with: ShortcutBindings())` for the defaults, and `TerminalShortcutMonitor.isClaimed(shortcuts:characters:flags:)` to match against it. Never assign to `AppSettings.shared.shortcutBindings` from a test — it writes the developer's real preferences.
