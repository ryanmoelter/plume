# Terminal history: store and restore (PLUME-15)

This spec covers storing a terminal tab's output and showing it again when the tab comes back after a relaunch or an unarchive. It is the research step for PLUME-15. An implementer works from this file alone.

**Status: implemented** in `TerminalHistorySanitizer`, `TerminalHistoryStore` and `LoginShellCommand.replayingLoginShell`. The user's answers to the open decisions at the end:

1. No wrapper change. Capture reads plain text through the public `readCells` of the 2.2.2026120701 pin.
2. Plain text only. The sanitizer still keeps SGR and OSC 8, so colors can follow without changing the store.
3. The prelude sets the package's documented injection variables itself (the gate result below). `GhosttyShellIntegrationContractTests` guards them. It injects when the user's `shell-integration` is `detect` or names the shell that runs. `none`, or the name of another shell, turns it off.
4. Agent tabs are excluded.
5. A dim "Restored from <date>" line follows the restored output. The date is the checkpoint's capture time. A capture drops the line its own restore printed, so relaunching twice shows one marker, not two.
6. Settings ▸ General ▸ Terminals has the toggle, on by default. Turning it off deletes every checkpoint.
7. A capture is skipped while a full-screen program is in front (see "Full-screen programs"). Prompt trimming is a follow-up, so each relaunch adds one old prompt line.

Where the design below differs from the code, these rules hold:

- **A blank screen never replaces or deletes a checkpoint.** A shell that has not printed yet looks the same as one with nothing to save.
- **A restored tab keeps its checkpoint until its replay is on screen.** `TerminalReplay.isPrinted` looks for the marker. After 10 seconds a deleted replay copy also counts, because the user can clear the marker away.
- **Command boundaries capture too.** Ghostty's shell integration sets the title when a command starts and ends, and those reports capture the tab, at most once a second. A report that comes sooner captures when the second is up. A slow read never holds these captures back; only the 60 second pass backs off. A program that keeps changing the title gets one capture, on its first report (`CommandBoundaries`), because each capture reads the screen on the main actor. This is what saves the output from just before `vim` opens. It can miss output that prints less than a second before, or on the same command line as `vim` (`make; vim`), because the capture can run first. A shell without the integration relies on the 60 second pass.
- **The tab's own shell is judged by its place under `login` and by its name** (`TerminalForeground.isTabShell`). `exec vim` takes the shell's place in the process tree, so the place alone would let vim's screen replace the saved output.
- **`login`'s "Last login" lines at the top are dropped from a capture**, because the new shell prints its own. A line that only resembles one stays.
- **The launch sweep keeps every tab's file for 30 days after a store was moved aside.** The user can still put that store back. The time comes from the name of the `Plume.store.<timestamp>.bak` copy, so deleting the copy resumes the sweep. The age limit applies throughout.
- **A capture reads only the end of the scrollback** (`TerminalScreenTail`), enough for the line and byte limits. The read runs on the main actor, because the surface lives there. Ghostty publishes its row count only when it draws, so in a hidden tab or window the count is old or missing. The read therefore finds the end itself, by probing for the last row that has another below it. A probe that lands in more than 1,024 blank rows makes that one read longer.
- **A capture of unchanged text still moves the file's date**, which the marker shows and the launch sweep reads.
- **The replay copy is sanitized again**, so a checkpoint changed on disk can't make the terminal answer a query into the shell.
- **A replay copy that fails, on a full disk say, starts a shell that doesn't record.** Recording would replace saved output the user never saw. The next launch tries again.
- **A tab closed, deleted or archived while its replay copy is being made starts no shell.** `SurfaceManager.closeCount(for:)` and `TerminalHistoryStore.canStartShell(in:)` check this after the wait.

The terminal unread mark persists on `TaskTab.terminalUnread`, through `UnreadStore.onMarkChanged`.

**Provenance.** This spec was written clean-room with respect to cmux (GPL). A researcher studied cmux's source and docs to learn how it *behaves*. The researcher then deleted the copy and wrote this spec from notes, without the source open. The prior-art section describes behaviour only, in our own words, and has no cmux code, identifiers, file names or comments. Plume's design below rests on its own reasons. Where its choices match cmux's behaviour, the reason is given alongside, and its limits and constants are Plume's own. The wrapper section quotes `libghostty-spm` (MIT), which is Plume's own dependency. Never open the cmux source while implementing this.

Confidence tags: **[confident]** means read in code or the header. **[likely]** means inferred from code or docs but not run. **[guess]** means not checked; verify before relying on it.

## Goal

Quit Plume with a shell tab open. Relaunch and open the tab. It shows the previous output above a fresh prompt, as output on screen, not as text typed into the shell. The old process is gone; only its rendered output comes back.

Out of scope:

- Restoring the running process, its environment, or a full-screen program's screen.
- Chat tabs. They restore from the agent's transcript.
- Device, VM, review and pull request tabs.

## Prior art (behaviour only)

A comparable macOS app built on libghostty restores terminal output like this:

- **What it captures.** It captures the whole screen, scrollback included, through Ghostty's binding action that writes the screen to a file. It uses the VT format, which keeps colors and styles as escape sequences. Ghostty would put the file's path on the clipboard. The app intercepts that path in its own clipboard callback, so the user's clipboard stays untouched. It reads the file off the main thread and then deletes it.
- **When it captures.** It captures on quit, on power-off and before an update relaunch. A periodic checkpoint also runs about once a minute, so a crash loses little. The checkpoint captures only terminals that printed something since their last capture, and only after the user has stopped typing for a few seconds. It limits each pass by count and by main-thread time, and it backs off from a terminal whose capture was slow or failed.
- **What it skips.** It skips a terminal whose shell is busy, the kind that would ask for confirmation before closing. That also keeps a full-screen program out of the history. When it skips one, it deletes the terminal's older checkpoint, so stale history never replays.
- **Crash versus clean exit.** After a clean quit, the quit-time capture wins. After a crash, checkpoints newer than the last snapshot win.
- **Limits.** It keeps a bounded tail of lines and characters. When it trims, it never starts in the middle of an escape sequence.
- **Clean-up.** It strips sequences that set the palette or default colors, so a theme change applies to restored text. It brackets the text with style resets. It makes sure the text ends on a new line, and it skips blank history.
- **Replay.** It writes the cleaned text to a private temporary file and passes the path to the new shell in an environment variable. Its own shell-integration script prints the file early in shell startup and deletes it. The script then clears the last printed line, which is usually the old prompt, so prompts don't pile up over relaunches. The bytes travel through the PTY before the first prompt, so they are output, never input. It marks where replay starts and ends, so it can tell replayed output from live output, and it sweeps stale temporary files.
- **Untrusted history.** History imported from another install loses its clipboard, notification, link and title sequences.

## What the pinned wrapper allows

**Superseded for capture.** Plume now pins `libghostty-spm` 2.2.2026120701, whose public `TerminalSurface.readCells(_:columns:viewport:)` reads any cell range, scrollback included, as plain text. `TerminalSession.screenText()` uses it, and `docs/ghostty-pin.md` records the pin. The rest of this section describes the old pin.

Package `libghostty-spm` 1.5.2 (revision `4a92e01`), wrapping Ghostty 1.3.1 plus the package's own patches. Paths are relative to the package checkout, `SourcePackages/checkouts/libghostty-spm` under DerivedData. The header is at `SourcePackages/artifacts/libghostty-spm/libghostty/GhosttyKit.xcframework/macos-arm64_x86_64/Headers/libghostty/ghostty.h`.

### The C functions exist and work on a PTY surface

- **`ghostty_surface_read_text(surface, ghostty_selection_s, ghostty_text_s*)`** is declared in the header. It returns plain UTF-8 with no colors. Point tags are `ACTIVE`, `VIEWPORT`, `SCREEN` and `SURFACE`. **[confident]**
  - A `SCREEN` selection from the first row to the last would cover scrollback plus the active area. **[likely]**
  - The endpoints need exact coordinates: the bottom row comes from history size plus rows, and neither value is exposed. Verify this on a real surface before building on it.
  - The cases to verify are a scrolled viewport, blank rows, soft-wrapped lines and the alternate screen.
- **`ghostty_surface_write_buffer`** comes from the package patch `Patches/ghostty/0002-host-managed-io.patch`. Its body is `surface.core_surface.io.processOutput(ptr[0..len])`, the same parser entry the exec backend's PTY reader uses. On a PTY surface it therefore renders bytes as output. **[confident]** It has two caveats:
  - A replayed query makes the terminal answer into the PTY. The shell then reads the answer as typed input. **[likely]**
  - Its bytes interleave with the child's output in arrival order. **[likely]**
- **`ghostty_surface_write_buffer_replay`** comes from patch `0011-replay-response-suppression.patch`. It runs the same parser with terminal responses suppressed for the call. That removes the first caveat but not the second. **[confident]**
- **`ghostty_surface_needs_confirm_quit`** is in the header. It tells whether a process other than the idle shell runs. It relies on shell-integration prompt marks, and without them it probably always answers true. It is not a reliable alternate-screen test. **[likely]**

### None of them is reachable through the wrapper's public API

- `TerminalSurface` (`Sources/GhosttyTerminal/Surface/TerminalSurface.swift`) keeps the handle in `private var surface`. Its accessor `var rawValue: ghostty_surface_t?` is **internal**. **[confident]**
- Only `InMemory/InMemoryTerminalSession.swift` calls `ghostty_surface_read_text` and `ghostty_surface_write_buffer`. That class serves the `.inMemory` backend, where the host owns the byte stream. Plume uses `.exec`. **[confident]**
- Plume can reach a `TerminalSurface`, because `TerminalViewState.surface` is `public internal(set) weak var`. **[confident]** Its useful public methods are `performBindingAction(_:)`, which runs any Ghostty binding action by name, and `readSelection()`, which returns plain text. **[confident]**

### Workarounds with no wrapper change, and why each falls short

1. **VT export via `copy`.** `performBindingAction("write_screen_file:copy,vt")` writes screen plus scrollback, with styles, to a temporary file and puts the path on the clipboard. The libghostty binary embeds the `write_screen_file:…,vt` action strings, so the VT format exists in 1.3.1. **[confident]** The wrapper's `writeClipboard` callback (`Controller/TerminalController+Callbacks.swift`) handles the write. Without confirmation it goes straight to `NSPasteboard.general`. With `clipboard-write = ask` it goes through the confirmation request. The host has no way to take the path. **[confident]** Every capture would overwrite the user's clipboard, and clipboard managers would record it. **Rejected.**
2. **VT export via `open`.** Ghostty raises `OPEN_URL` with the file path. The wrapper reports the action handled only when the surface's delegate adopts `TerminalSurfaceOpenURLDelegate`, and `TerminalViewState`, Plume's delegate, doesn't. So Ghostty runs `/usr/bin/open` and the user's text editor opens. **[confident]** `TerminalView.delegate` is an `open weak var`. A `TerminalView` subclass, which `makePlatformView` can return, could install a forwarding proxy that adds the protocol. **[guess]** That proxy must restate every delegate protocol `TerminalViewState` adopts. It needs a strong owner, because the property is weak. A wrapper upgrade that adds a protocol breaks it silently. **Not recommended.**
3. **Select all, then read the selection.** `performBindingAction("select_all")` then `readSelection()` gives plain text. Copy-on-select writes to the selection clipboard, which this wrapper drops, so the pasteboard is safe. **[likely]** This replaces the user's selection, can flash on a visible tab, and loses colors. Use it only as a stopgap.
4. **The in-memory backend.** Plume could own the PTY with `forkpty` and feed the surface through `InMemoryTerminalSession`. That rewrites launch, resize, exit reporting and the foreground process for every terminal. **Rejected** as far too large.

### Minimal wrapper change

Each item is small and matches the wrapper's existing style. Item 1 alone unblocks plain-text history. Item 2 adds colors.

1. **`TerminalSurface.readScreenText() -> String?`** (public). It reads the full `SCREEN` range with `ghostty_surface_read_text` and frees it with `ghostty_surface_free_text(surface, &text)`.
   - The implementation must work out the endpoints. Try a `SCREEN` selection with `GHOSTTY_POINT_COORD_TOP_LEFT` and `GHOSTTY_POINT_COORD_BOTTOM_RIGHT`, using coordinate `0,0` on both. Test it against a surface with known scrollback.
   - If that fails, read row by row the way `InMemoryTerminalSession.readViewportText` does with exact `VIEWPORT` rows. That method is a guide to the C calls, not a ready-made full-screen read.
2. **A way to take the VT export's path without the clipboard.** Either of these works:
   - A public hook on `TerminalViewState`, such as `onClipboardWrite: ((String) -> Bool)?`, that claims a write when it returns `true`.
   - A public `TerminalSurface.exportScreen(format:) -> URL?`, which claims the next clipboard write inside the binding-action call and returns its path.

   This assumes Ghostty writes the file and calls the clipboard callback synchronously, on the main thread, during the binding action. **[likely]** Verify it.
3. **Optional: `TerminalSurface.needsConfirmQuit: Bool`** (public), wrapping `ghostty_surface_needs_confirm_quit`.
4. **Fallback only: `TerminalSurface.writeReplay(_ data: Data)`** (public), wrapping `ghostty_surface_write_buffer_replay`. See "If the prelude loses shell integration" below.

**This is a decision for the user.** These changes need an upstream pull request to `Lakr233/libghostty-spm`, or a fork that Plume pins, or the subclass hack from workaround 2. A fork moves off the `.exact("1.5.2")` pin, and `docs/ghostty-pin.md` must then record it.

## Recommended design

### Scope and eligibility

Decide eligibility once, when the session is created. Store it on the session, for example as `TerminalSession.recordsHistory`. `SurfaceManager` knows only tab IDs, and `TabKind.terminal` includes tabs that run a command rather than a shell, such as the Android sign-in terminal.

- **Eligible:** a `.terminal` tab whose surface command is `LoginShellCommand.loginShell()` or its replaying form. Today that means the sessions `TabContentView` creates, at `TabContentView.swift` around line 380.
- **Not eligible:** command-driven terminals (`AgentLauncher`, `RemoteDeviceCatalog`) and agent tabs on the terminal transport. An agent tab resumes with `--resume`, and its TUI redraws, so replayed history would show a stale copy above it. Whether to include agent tabs is an open decision, and the recommendation is no.

### Replay goes through the PTY

When an eligible tab has stored history, `TabContentView` launches a short `/bin/sh` prelude instead of `$SHELL -li`. **[likely]** The prelude runs these steps in order:

1. Print the replay copy of the history with `cat`.
2. Delete the replay copy.
3. Print the framing: an SGR reset, a hyperlink close (`ESC ] 8 ; ; ESC \`) and one `\n`.
4. Unset the env var that named the copy.
5. `exec` the same login shell, using `LoginShellCommand`'s resolved shell, with its existing `/bin/zsh` fallback and quoting.

Reasons and rules:

- **Ordering.** The bytes reach Ghostty through the PTY as output before the login shell starts. They always land above the first prompt, and they render as output. `write_buffer_replay` would render the same, but it races the child's first output, because Ghostty spawns the child when it creates the surface. **[likely]**
- **The durable checkpoint is never replayed directly.** At session creation, Plume copies `terminalHistoryFile(tabID:)` to a uniquely named file in `terminalHistoryReplayDirectory`. It passes that copy's path in `PLUME_RESTORE_HISTORY`, and the prelude deletes only the copy. The checkpoint stays until a new capture replaces it. A crash right after launch therefore loses nothing, and a deletion never removes a newer checkpoint.
- **Newlines.** Store the history with `\n` line endings. The PTY's output processing turns each `\n` into `\r\n`. Framing belongs to the prelude alone, and the sanitizer adds none.
- **Responses.** `cat` does not suppress terminal answers. The sanitizer's allowlist contains no sequence that asks the terminal anything, so nothing should answer. Test this anyway, with a history containing a device-attributes query.

**Verification gate: shell integration.** Ghostty picks its shell integration from the surface's command. A `/bin/sh` prelude may stop it injecting zsh's integration (prompt marks, working-directory reports, the `ghostty` terminfo setup), even though zsh is what finally runs. **[likely]** Before building anything else, Q1 runs these checks:

1. Check whether plain tabs get integration today. In a tab, run `echo $GHOSTTY_SHELL_FEATURES` and check whether prompt jumping works.
2. Check whether the prelude keeps it, using a hand-written prelude command in a debug build.
3. If the prelude loses integration that tabs have today, stop and report. The alternatives are:
   - Export the variables Ghostty's injection sets from inside the prelude. This is fragile.
   - Replay with wrapper change 4 at surface attach. This races the shell's first output.
   - Accept the loss.

   The user decides.

**Gate result, measured on the 2.2.2026120701 pin.** The probe pasted into each tab printed whether the zsh hooks loaded (`_ghostty_precmd` defined, `_ghostty_integration_loaded` set) or, for bash, how many `ghostty` functions exist and what `PROMPT_COMMAND` holds. `GHOSTTY_SHELL_FEATURES` stays set in every case, so it proves nothing about the hooks.

| Surface command | zsh hooks | bash hooks |
|---|---|---|
| `$SHELL -li` (today) | loaded | loaded (Homebrew bash 5.3; injected as `bash --posix`) |
| `/bin/sh -c '…; exec $SHELL -li'` | **lost** | **lost** |
| `/bin/zsh -f -c '…; exec /bin/zsh -li'` | loaded | — |
| `bash --noprofile --norc -c '…; exec bash -li'` | — | **lost** |
| `/bin/sh` prelude that sets the package's documented injection variables before `exec` | loaded | loaded |

- The package's integration scripts are its own (MIT), and each documents an environment contract for "hosts that spawn the shell themselves": `ZDOTDIR=$GHOSTTY_RESOURCES_DIR/shell-integration/zsh` plus `GHOSTTY_ZSH_ZDOTDIR` for zsh, and `GHOSTTY_BASH_INJECT=1`, `ENV=…/bash/ghostty.bash`, `GHOSTTY_BASH_ENV` and `bash --posix` for bash.
- A `zsh -f` prelude works for zsh alone: libghostty sees `zsh` and sets the injection variables, and `-f` stops the prelude reading the `.zshenv` that would undo them, so the `exec`'d login shell inherits them.

The prelude's support for shells follows the shell it `exec`s. It must be tested with zsh, the default, and with bash. fish and nushell are untested and best-effort.

**Open decision:** whether to print a dim one-line marker after the history, such as "Restored from <date>". `docs/ux-guidelines.md` governs the choice, and a human owns that file.

### Capture

The source is `TerminalSurface.readScreenText()` (wrapper change 1), which gives plain text. If the user also approves wrapper change 2, use the VT export, sanitized, and colors survive.

**When to capture:**

1. **On quit.** In `AppDelegate.applicationWillTerminate`, capture right after `StatusPersistence.current?.flush()` and before `AgentSessionManager.shared.closeAll()`. Nothing in that method tears down `SurfaceManager`, and surfaces die with the process. The reads run on the main actor, and the whole quit capture gets one budget, about 300 ms. When the budget runs out, the remaining tabs keep their last periodic checkpoint. Writes go to a serial background queue. Termination waits on a semaphore for that queue, with a deadline of about one second, in the way `AgentProcess.awaitTerminations` waits. The queue never needs the main actor.
2. **Before any teardown that archives or deletes.** `TaskStore.forgetTab` runs for closing a tab, archiving a task and deleting a task. `TaskStore.removeWorktreesThenFinish` calls `forgetTabs` before worktree removal, and the archive or delete it serves happens only afterwards, in `finish`. Removal can also fail. So:
   - Capture every eligible session at the top of `forgetTab`, whatever the reason.
   - Delete history files only after a delete commits, from the delete path itself: tab close, task delete, or the `finish` of a delete. A history file therefore survives archive, failed worktree removal and unarchive.
   - Deletion goes through the same serial queue as writes, so an earlier queued write can't recreate a deleted file.
3. **Periodically,** for crash resilience. A main-actor timer runs every 60 s. Each pass takes at most three eligible sessions, oldest capture first, and stops after about 50 ms of main-actor time. A file is rewritten only when the hash of the trimmed text changed. The wrapper gives the host no "output arrived" signal for an exec surface, so the hash is the change detector. **[likely]** This pass skips a session whose single read exceeds the budget for 10 minutes.

#### Full-screen programs

The wrapper has no public alternate-screen flag, so `TerminalSession.newestOutput` infers one. It returns nothing, and the checkpoint stays, when all of these hold:

- the whole screen fits in the grid, because the alternate screen has no scrollback;
- a program other than the tab's own shell is in front (`TerminalForeground.program(inFront:)`);
- the terminal's line mode (`ICANON`) is off.

The foreground process can be the shell while a picker has the screen: zsh and bash run `vim $(fzf)`'s substitution in their own process group. So another process in that group counts as in front when it holds the terminal open for reading. A prompt helper such as gitstatusd doesn't, so it never stops saving.

A short session in a REPL, `ssh` or a nested shell matches too. Its output is saved once it returns to the tab's shell or scrolls past one screen. A login shell that runs under an interpreter, such as xonsh under Python, is not recognized as a shell, so its output is saved only once it scrolls past one screen.

**Trimming:**

- Drop trailing blank lines.
- **Remove the old prompt only with evidence:**
  - If the shell is idle (wrapper change 3) and the text has an OSC 133 prompt-start mark (VT path), cut from the last prompt-start mark.
  - Otherwise keep everything. Dropping the last line blindly can delete real output, and a prompt can span several lines.
  - Without that evidence, each relaunch adds one old prompt above the new one. That is accepted for the first version.
- Keep the newest 2,000 lines, capped at 256 KiB, cutting at a line boundary. The cap counts stored bytes and excludes the prelude's framing.
- If the text is blank after trimming, keep the checkpoint.

### Sanitizer

The sanitizer is a pure function, `TerminalHistorySanitizer.sanitize(_:) -> String`. It tokenizes first and filters second. It fails closed: anything it can't parse as a whole, allowed token is dropped. Plain-text capture runs it too, as a safety net.

- **Tokenize.** Split the input into printable text and whole control tokens: C0, C1 (8-bit, as UTF-8 code points U+0080–U+009F), `ESC` plus one byte, CSI, OSC, DCS, APC, PM and SOS. String sequences end at BEL or ST (`ESC \`). An unterminated sequence at the end of input is dropped whole.
- **Keep:** printable text, `\t`, `\n`, SGR (`CSI … m`) whose parameters are only digits, `;` and `:`, and OSC 8 hyperlinks whose URI is `http`, `https` or `file`.
- **Drop everything else.** That includes:
  - every other CSI (cursor motion, erase, mode sets, queries);
  - every other OSC, including palette and default colors (4, 10–19, 104, 110–119), title (0–2), working directory (7), notification (9, 777), clipboard (52) and prompt marks (133);
  - DCS, APC, PM and SOS;
  - other `ESC` forms and lone `ESC`;
  - `\r` and the other C0 and C1 controls.
- **Bracket.** Start the output with `ESC [ 0 m`. End it with `ESC [ 0 m` and an OSC 8 close if any hyperlink was opened. The prelude adds its own framing after this too, which is harmless.
- **Trim on token boundaries,** so no cut splits a sequence or a multibyte character.

Dropping palette and default-color sequences means restored text follows the current theme. Dropping state-changing sequences means replay changes nothing live, such as the title, the working directory or the clipboard.

### Storage

| Item | Value |
|---|---|
| `AppPaths.terminalHistoryDirectory` | `applicationSupport/terminal-history`, mode 0700 (history can hold secrets), excluded from backups |
| `AppPaths.terminalHistoryFile(tabID:)` | `<dir>/<tabID>.txt`, written atomically, mode 0600, sanitized text only; its modification time is the capture time |
| `AppPaths.terminalHistoryReplayDirectory` | `<dir>/replay`, mode 0700, for the replay copies |

- **History files are not SwiftData.** Only the terminal unread flag below goes into SwiftData. It is a persisted skeleton field with a default value, like `unreadMessageID`.
- **Launch sweep:**
  - Empty `replay/`.
  - Delete anything not named `<tab ID>.txt`, such as the temporary file a crash during an atomic write leaves.
  - Delete a checkpoint whose tab ID no `TaskTab` has. Count archived tasks' tabs, because archive keeps history.
  - Delete checkpoints older than 30 days.
- Debug and worktree builds already get their own `applicationSupport` (`Plume.debug…/`), so builds never share history.

### Restoring

- `TabContentView`'s `.onAppear` builds the session options.
  - If the tab is eligible and has a non-empty checkpoint, it makes the replay copy.
  - It builds the command with a new `LoginShellCommand.loginShell(replaying: URL)` and adds `PLUME_RESTORE_HISTORY` to `envVars`.
  - `SurfaceManager.session(for:options:)` reads options only when it creates a session, so this affects only the first surface after launch.
- **When replay happens.** The selected task's tabs mount at launch. Other tasks' tabs create their sessions on first visit. A tab in an unvisited task therefore keeps its checkpoint untouched until the user opens it. Periodic capture never sees it, because it has no session.
- **Width.** A hidden tab can replay into a surface whose final size is not settled yet. Replayed lines end in hard newlines. A line longer than the new width wraps, and a shorter one stays as it was. **[likely]**

### Terminal unread state

The issue's comment asks for terminal tabs to restore their unread mark, as chat tabs do since 0.17.1.

- `UnreadStore` owns the marks. Its `onStoredMarkChanged` reports a message ID, and `nil` today means both "cleared" and "a mark with no message" (a terminal).
- Add a separate, central path in `UnreadStore` for marks that have no message, rather than wiring `TerminalAlerts` directly. One example is `onStoredTerminalMarkChanged(UUID, Bool)` plus `restoreTerminalMark(tabID:)`. Read `UnreadStore`, `UnreadPersistence` and `TerminalAlerts` before choosing.
- Persist it as a new `TaskTab` field with a default value, for example `var terminalUnread: Bool = false`.
- An archived task keeps the flag, and unarchive restores it. A deleted tab drops it with the row.

### Types touched

| Type | Change |
|---|---|
| `TerminalSession` | `recordsHistory` (set at creation) and `captureHistory() -> String?` on the main actor, via `state.surface?.readScreenText()` |
| `SurfaceManager` | List live sessions that record history, for quit and periodic capture |
| `TerminalHistoryStore` (new, `Plume/Sessions/`) | Trimming, hashing, the periodic scheduler, the serial write and delete queue, replay copies, the launch sweep and the termination wait |
| `TerminalHistorySanitizer` (new) | The pure tokenizer and filter, unit-tested |
| `LoginShellCommand` | `loginShell(replaying:)` |
| `AppPaths` | The three paths above |
| `AppDelegate` | The quit capture at the point named above |
| `TaskStore` | Capture at the top of `forgetTab`; delete only on a committed delete |
| `TabContentView` | Choose the replay command at session creation |
| `UnreadStore` / `UnreadPersistence` / `TaskTab` | The terminal unread flag |

Every `ghostty_*` call stays in the wrapper or in `Plume/Ghostty/`, under the rule in `CLAUDE.md`.

## Edge cases

- **Theme change between quit and relaunch.** Restored default-colored text uses the new theme, and explicit SGR colors stay.
- **Wide characters, emoji and combining marks.** Trimming happens on token boundaries, so no character is split.
- **Very long scrollback.** A capture reads only the newest rows, so its cost doesn't grow with `scrollback-limit`. In a Debug build, a read after `seq 1 60000` took about 20 ms, and one of 200-column lines took 86 ms. A read over 50 ms pauses only the 60 second pass for that tab, for 10 minutes. Command boundaries, quitting and closing still capture it.
- **A shell that prints at startup** (MOTD, `.zshrc` warnings) prints after the replay, which is the right order.
- **Crash mid-write.** Atomic writes mean a torn file never replays.
- **Debug next to release.** Separate application-support directories mean no shared files.
- **Privacy.** Files are mode 0600, contents are never logged, and files go with their tab. **Open decision:** a Settings toggle ("Restore terminal output") and its default.
- **Import.** Plume already imports cmux sessions (`Plume/Import/Cmux/`). Bringing their saved scrollback into this store is a possible follow-up, not part of this item. If it is done, treat that history as untrusted; the sanitizer already does.

## Tests

- **`TerminalHistorySanitizerTests`:** one case per keep or drop rule, C1 controls, unterminated sequences of every family, malformed SGR and OSC 8, hyperlink closing, and trimming inside each sequence family and inside a multibyte character.
- **`TerminalHistoryStoreTests`:**
  - trimming (blank lines, line cap, byte cap; the prompt cut only with evidence) and the hash-gated rewrite;
  - the launch sweep (orphans, archived tabs kept, age, `replay/` emptied);
  - history kept on archive and on failed worktree removal, and deleted on a committed delete;
  - a write queued before a delete does not recreate the file.

  Inject the clock and the directory.
- **`LoginShellCommandTests`:** `loginShell(replaying:)` quoting with spaces and quotes in the path, the `/bin/zsh` fallback, and the env var unset before `exec`.
- **Integration test** in the style of `SurfaceCommandTests`: write a checkpoint, create a session, and read the surface's text back. Check that:
  - the history sits above the first prompt;
  - `fc -l` doesn't contain it;
  - the checkpoint file still exists and the replay copy is gone;
  - a planted device-attributes query produces no input to the shell.
- **Manual check:** run `ls --color`, quit, relaunch, and confirm the colors (VT path only), the prompt at column 0, an unchanged clipboard, and shell integration as before (the verification gate).

## Open decisions for the user

1. **How the wrapper change lands:** an upstream pull request, a Plume fork, or the subclass delegate-proxy hack. Capture is blocked until this is decided. Replay needs no wrapper change.
2. **Plain text or colors.** Plain needs wrapper change 1. Colors also need change 2.
3. **What to do if the `/bin/sh` prelude loses Ghostty's shell integration** (verification gate).
4. **Agent tabs on the terminal transport.** Exclusion is recommended.
5. **The restored-output marker line,** and its style under `docs/ux-guidelines.md`.
6. **The Settings toggle,** and its default.
7. **Busy-shell skipping and prompt trimming** (wrapper change 3): required for the first version, or a follow-up.
