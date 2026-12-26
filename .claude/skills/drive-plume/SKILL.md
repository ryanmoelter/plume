---
name: drive-plume
description: Drive and inspect a running debug build of Plume from an agent — read what is on screen as text, click, type, hover, screenshot, and record video — without stealing focus or needing an Accessibility grant. Use whenever verifying a UI change, reproducing a UI bug, or checking what the app shows, before reaching for a screenshot or a process tree.
---

# Drive the debug app

A debug build serves a Unix-socket control server; `scripts/debug/plume-control.py` is the client. **`docs/control-server.md` is the reference** for the wire format, every command and the limits. This skill is the working recipe.

When a check sends a message in a Codex chat, select Luna before sending. For a seeded chat, set `PLUME_SEED_MODEL` to the Luna model ID from the installed Codex catalog.

## Launch a scratch instance

Never drive the instance the user is working in. Give the scratch instance its own `PLUME_APP_SUPPORT` so it has its own store, and its own socket path so the client finds it without guessing.

**`--env HOME=...` does not isolate a scratch instance.** `URL.applicationSupportDirectory` resolves from the process's security context, not `$HOME`, so an instance launched with a fake `HOME` still opens `~/Library/Application Support/Plume.debug*` (the primary checkout's, or a worktree's `Plume.debug-<worktree>`) — the user's real tasks and terminals. `PLUME_APP_SUPPORT` is a `#if DEBUG`-only override built for exactly this; it redirects the whole Application Support directory (store, hooks, events, control socket) in one shot. `docs/control-server.md` has the reference.

```
APP=$(xcodebuild -scheme Plume -destination 'platform=macOS' -showBuildSettings 2>/dev/null | awk '/ BUILT_PRODUCTS_DIR/{print $3}')/Plume.app
BEFORE=$(pgrep -f "$APP/Contents/MacOS/Plume")
open -g -j -n --env PLUME_APP_SUPPORT=/tmp/plume-scratch --env PLUME_SEED_TASKS=1 \
  --env PLUME_CONTROL_SOCKET=/tmp/plume-scratch.sock "$APP"
sleep 1
PID=$(comm -13 <(echo "$BEFORE" | sort) <(pgrep -f "$APP/Contents/MacOS/Plume" | sort))
c() { scripts/debug/plume-control.py --socket /tmp/plume-scratch.sock --assert-frontmost "$@"; }
c --wait 30 hierarchy
```

`open -j` launches the app **hidden**, so its window never appears on the user's screen at all; that is the default, because a new window lands on the user's current Space and in front of every other inactive app. Everything works hidden except `screenshot`, `recordStart` and popup menus (`menu.open`), which need the window on screen. Drop `-j` when one of those is the only way to answer the question, or when the user wants to watch the overlay pointer, and say so. `-g` keeps the app from activating either way. `--assert-frontmost` fails any call that changes the frontmost app; run every call with it, because never disturbing the user's focus is the point of this system. Synthetic clicks never reorder windows; the frontmost check plus a hidden launch is the whole focus story.

To drive the pull request tab with no GitHub access, add `--env PLUME_PR_FIXTURE=rich --env PLUME_LABS_REVIEW=1 --env PLUME_OPEN_PR=plume/greeter#12`. That serves it from the fake GitHub backend; `docs/review.md` lists its scenarios and knobs.

When done, kill the instance by the `$PID` captured above — never `pkill -f` on the app's path, which also matches a developer's own debug Plume launched from the same DerivedData build:

```
kill "$PID"
```

## When the app must be frontmost

A scratch instance is never active, so menu commands and chords read disabled, activation and focus behavior can't be tested, and a screenshot needs a visible window. For those checks, run the build in a macOS VM instead. The guest has its own window server, so the host's focus never moves. `docs/vm-testing.md` is the reference. VMs are a Labs feature: the Plume that owns them needs Settings ▸ Labs ▸ macOS VMs for testing turned on, or `claim` fails saying so. Ask the user before turning it on in an app they are running.

Also use a VM when `plume presence` prints `locked` or `asleep` and you need a screenshot or recording, rather than waiting for the user to come back. Guest screenshots and recordings work while the host is locked.

```
scripts/vm/plume-vm claim
scripts/vm/plume-vm launch --seed 1
c() { scripts/debug/plume-control.py --socket "<controlSocket from launch>" "$@"; }
```

`launch` prints the `--socket` line. Drive the VM like a scratch instance, but skip `--assert-frontmost`, which checks the host. Release the VM when you finish: `scripts/vm/plume-vm release vm:<n>`. Never leave one claimed.

- **One agent per VM.** Every agent in a Plume tab shares the tab's lease: a second `claim` returns the same VM, and any agent's `release` stops it for all of them. So let only one sub-agent use the VM at a time. If two must run at once and each has its own worktree, prefix every `plume-vm` command with `env -u PLUME_TAB_ID`, so the worktree owns the lease. Closing the tab no longer releases that lease, so release it yourself.
- **Build first.** `launch` runs this worktree's Debug build.
- **If `launch` times out** right after a claim, the guest is still settling. Wait a minute and retry.
- **Save captures to the share.** The guest can't write to `~/Library/Caches`. Pass `path=` under `~/Library/Application Support/Plume/vms/vm<n>/share/`, which is the same path on both sides, then copy the files out.

## Inspect before you screenshot

Each step is cheaper than the next to read. Stop at the first one that answers the question.

1. `hierarchy` — the whole window as an indented outline: every text view with its text, every control with its enabled state and frame. Pass `target=` to scope it.
2. `readText target='{"kind":"composer"}'` or `'{"kind":"chatList"}'` — one surface's text, row by row.
3. `list plumeID=<id>` / `describe` — one control's frame, label, value and enabled state.
4. `screenshot` — only for a question about layout or rendering that text cannot answer, or for the media an `implement` or `release-cycle` verifier captures of new behavior. Pass `target=` to crop to one control. Read the PNG in a sub-agent, never in the main conversation.

## Act

```
c invoke target='{"id":"composer-send-button"}'
c setValue target='{"kind":"composer"}' value="hello"
c clickSpan matching=hello
c click x=120 y=80
c pointerDrag fromX=100 fromY=300 toX=400 toY=340 steps=12
c hover target='{"id":"group-header","index":0}'
c key key=j modifiers='["option"]'
c key key=up modifiers='["shift"]'
c resize width=900 height=700 live=true steps=10
c menu
c selectText from=hello to=world
c selection
c clear
```

`selectText` selects transcript text by substring (`matching=`, or `from=` and `to=` across pieces) and `selection` reads back `{markdown, plainText, anchor, focus}`, the way a copy would produce it. `invoke` runs the control's registered closure (`via: "closure"`) or clicks its center (`via: "click"`). A task row and a tab chip report `value: "selected"` when selected, so `list plumeID=task-row` tells you which conversation is open; check it after selecting rather than assuming the click took. Task rows and settings panes also carry an `invoke` closure, which selects without moving the pointer. `pointerDrag` posts mouse-down, `.leftMouseDragged` steps and mouse-up (add `clickCount=2` for a word-wise drag), e.g. to drag-select chat text; read it back with `selection`. `hover` reveals hover-only controls such as a row's trailing buttons; `regions` in its result is how many hover regions the pointer is now inside, so `0` means the target has none. Every click and hover moves an overlay pointer in the window so a person watching can follow; `clear` un-hovers everything and removes it. Read the state back after every action rather than assuming it took.

`injectUsage` seeds the sidebar's Claude quota row with a Fable window and a credit reading, with no account needed: `c injectUsage fable=0.42 fableResetsInHours=50 creditUsed=12.4 creditLimit=50`. An omitted reading is cleared, and `alwaysShow=true` forces both on. For Codex or Antigravity windows, add `provider=codex` or `provider=antigravity`: `c injectUsage provider=codex fiveHour=0.72 fiveHourResetsInHours=2`. These readings also drive quota alerts; `docs/control-server.md` has the recipe. A bare `c injectUsage`, with no reading at all, ends the injection instead (`alwaysShow` sent alone counts as none, and ends it too): the real readings come back and the usage poll resumes. The reply reports the resulting state from the store, including `shows` (which of `fable` and `credit` the row draws), and arrives only once the window has laid out the change, so a `c list plumeID=sidebar-quota-fable` or `plumeID=sidebar-quota-credit` right after it reads the new values. `clearWindows=true` also drops the 5h and 7d windows. `c invoke target='{"id":"sidebar-quota-fable"}'` opens the Fable reading's popover, and `c list plumeID=sidebar-quota-fable-popover` reads it back; the credit reading does the same with `sidebar-quota-credit` and `sidebar-quota-credit-popover`. A Claude chat's statusline draws the same two glyphs as `statusline-fable` and `statusline-credit`, with popovers `statusline-fable-popover` and `statusline-credit-popover`, until the row is too narrow for them beside the stacked bars. Then both readings join the stacked bars' popover (`statusline-usage-button`): the Fable reading as a quota section and the credit as `statusline-usage-credit`, whose value is its detail lines. `c list plumeID=sidebar-quota-row` reports the usage read's state as its value: `idle`, `checking` or `failed: <reason>`. A stale credit reading's popover value ends in `stale`. Turning reading on with the Settings toggle ends any injection and lifts its poll suspension.

`scrollTo` brings a control below the fold into view, in Settings say: `c scrollTo target='{"id":"settings-reads-claude-usage-toggle"}'`. `c scrollTo edge=bottom` scrolls the window's largest scroll view to its end, for a row a lazy list hasn't mounted yet. `offset=` (points from the top) and `by=` (signed points) move one scroll view; add `within='{"id":"info-pane"}'` to pick the scroll view around a control, or `within='{"kind":"chatList"}'`. The reply has the new `offset`, `maxOffset` and `documentHeight`, so you can page through: `c scrollTo by=400 within='{"id":"info-pane"}'`.

`sidebar.width width=230` sets the sidebar's width, clamped to its range, and replies with the resulting `width` and `isCollapsed`. Use it instead of a `pointerDrag` on the divider, which collapses the sidebar once it passes the minimum. `c sidebar.width` alone reads it. If it reads `isCollapsed: true`, `c sidebar.width expand=true width=240` brings the sidebar back; the toolbar button and ⌥⌘S don't work in a driven instance. The collapse persists in the shared debug defaults, so expand it again before quitting.

`menu.open target=…` opens a popup menu (a SwiftUI `Menu`, or an `NSMenu` a click pops up) and returns its items as paths (`Sort > Newest`). `menu.pick item="Newest"` chooses one, `menu.close` dismisses the menu, and `menu.screenshot` captures the menu's own window, which `screenshot` leaves out. A hidden (`-j`) instance opens no menus; launch with `-g` alone for these.

**Confirm which tab is selected before every chat-list or composer read.** A hidden agent tab renders nothing, so its controls read disabled and `readText` on its chat list returns "not found". That is a correctly hidden tab, not a broken one. Forking selects the new tab on its own. Run `c list plumeID=tab-chip`, find the chip with `value: "selected"`, and say which tab each reading came from.

**Start test chats in a new folder under `~/Development/plume-scratch`** (`mktemp -d ~/Development/plume-scratch/chat.XXXX`), unless the check needs a repository or the user asks for one. A chat runs a real `claude`, and an accepted "Always allow … in this project" suggestion writes a rule to that project's `.claude/settings.local.json`. For a worktree, the project is the primary checkout. A folder under `plume-scratch` is outside every repository, and it inherits Claude Code's trust from `plume-scratch`, which the user trusted once. A plain `mktemp -d` folder is untrusted, so Plume refuses to launch the agent there. Never write a trust entry to `~/.claude.json` yourself; if `plume-scratch` is missing or untrusted, ask the user to trust it. The one exception is testing Plume's own Trust This Folder flow, which has to write one. Then trust only a fresh folder under `/tmp`, back up `~/.claude.json` first, and afterwards remove only the entry the test added.

`key` posts a real `NSEvent` down the whole dispatch path, so it is how a keyboard shortcut gets tested. Its `handledBy` names the menu item that owns the chord, and `menu` dumps every item with the chord AppKit actually holds — which is the thing to check when a shortcut does nothing, not what the source asked for.

**Never drive a repro with `CGEventPostToPid`, `cliclick`, or by exec'ing the binary from a shell.** All three activate the app and take over the user's pointer and frontmost window. For a click the control server can't express, synthesize it *inside* the process: post `NSEvent`s through `NSApp.postEvent` after `window.makeKey()`. Post mouse-down and mouse-up about 150 ms apart, so AppKit's tracking loop pumps the run loop. `LinkClickHarness` is the shipped example and `docs/selectable-text-link-hang.md` has the recipe.

## Record

For anything that only shows over time — a fade, a transition, a scroll hitch, a row that jumps — record a video instead of a screenshot sequence:

```
c recordStart path=$HOME/Library/Caches/Plume-agent-media/<issue>/what-it-shows.mp4 maxSeconds=10
c invoke target='{"id":"…"}'      # drive the change while it records
c recordStop                      # {path, frames, dropped, duration, stoppedBy}
```

It captures the window the way `screenshot` does, so it needs no grant, never takes focus, and cannot record a hidden (`open -j`) window. `target=` crops to one control or surface, fixed at the start. `fps` (default 30) is a ceiling; read `frames` and `duration` from the result rather than assuming it. A recording stops itself at `maxSeconds` (default 30, at most 300), and `recordStop` afterwards returns that recording with `stoppedBy: "limit"`. Only one recording runs at a time. Check the clip with `ffprobe -count_frames` before handing it over.

**Screenshots can run in parallel.** Each one captures its own window from the window server, so four `screenshot` calls fired at once against one app all succeed, each in under a quarter of a second. Parallel captures against two apps at once are not yet measured.

## When a control is missing

The server sees only what registers with it. A SwiftUI control with no `plumeID(_:)` is invisible to `list` and `invoke`, and a bare `.onHover` never sees the synthetic pointer. Add `plumeID` (with `label:` on repeated rows) or `plumeHover` at the site and rebuild; never fall back to `.accessibilityIdentifier` or a coordinate click at a guessed position.

## What this cannot tell you

Whether a main-menu command *ran*. SwiftUI fills a `focusedSceneValue` only while the app's scene is active, and a hidden instance's never is, so the whole Tab menu and most of the File menu read disabled and their chords do nothing — including chords that work fine for the user. `key` still proves which item owns a chord; `handledByEnabled` tells you the item was disabled, so read a no-op there as the harness, not a bug.

Typed text before anything is focused. A driven instance never becomes active, so `window.makeKey()` never makes its window key. A key reaches the window's first responder, which `key` reports as `firstResponder`. Click the composer first (`clickSpan` or `click`) so it is the first responder, then type, and read the caret back from `readText`'s `selection`. `setValue` assigns the composer's string directly and skips its input rules.

Terminal liveness. A tab's PTY is a real process, so whether it survived a switch is answered by the process tree, not by the window. The "Verifying terminal behavior" section of `CLAUDE.md` has that recipe; use both together when a change touches terminals.
