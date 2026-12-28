# Terminal history: store and restore (PLUME-15)

This spec covers storing a terminal tab's output and showing it again when the tab comes back after a relaunch or an unarchive.

**Status: implemented** in `TerminalHistorySanitizer`, `TerminalHistoryStore` and `LoginShellCommand.replayingLoginShell`. The decisions behind it:

1. No wrapper change. Capture reads plain text through the public `readCells` of the 2.2.2026120701 pin.
2. Plain text only. The sanitizer still keeps SGR and OSC 8, so colors can follow without changing the store.
3. The prelude sets the package's documented injection variables itself (see "Shell integration"). `GhosttyShellIntegrationContractTests` guards them. It injects when the user's `shell-integration` is `detect` or names the shell that runs. `none`, or the name of another shell, turns it off.
4. Agent tabs are excluded.
5. A dim "Restored from <date>" line follows the restored output. The date is the checkpoint's capture time. A capture drops the line its own restore printed, so relaunching twice shows one marker, not two.
6. Settings ▸ General ▸ Terminals has the toggle, on by default. Turning it off deletes every checkpoint.
7. A capture is skipped while a full-screen program is in front (see "Full-screen programs"). Prompt trimming is a follow-up, so each relaunch adds one old prompt line.

Rules the code keeps:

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

**Provenance.** This spec was written clean-room with respect to cmux (GPL). A researcher studied cmux's source and docs to learn how it *behaves*. The researcher then deleted the copy and wrote this spec from notes, without the source open. The prior-art section describes behaviour only, in our own words, and has no cmux code, identifiers, file names or comments. Plume's design below rests on its own reasons. Where its choices match cmux's behaviour, the reason is given alongside, and its limits and constants are Plume's own. Never open the cmux source while implementing this.

A **[likely]** tag means inferred from code or docs but not run.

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

## Rejected alternatives

These were read in code, or inferred where tagged **[likely]**, on wrapper `libghostty-spm` 1.5.2 (Ghostty 1.3.1). Plume now pins a later wrapper, so recheck one before reviving it.

- **VT (color) export through `copy`.** `write_screen_file:copy,vt` writes the screen and scrollback, with styles, to a file and puts its path on the clipboard. The wrapper gives the host no way to take the path, so every capture would overwrite the user's clipboard, and clipboard managers would record it.
- **VT export through `open`.** The wrapper claims the action only when the surface's delegate adopts `TerminalSurfaceOpenURLDelegate`, and Plume's doesn't, so the user's text editor opens. A delegate proxy in a `TerminalView` subclass could break silently on a wrapper upgrade.
- **Select all, then read the selection.** It replaces the user's selection, can flash on a visible tab and loses colors. **[likely]**
- **The in-memory backend.** Plume would own the PTY with `forkpty`, which rewrites launch, resize, exit reporting and the foreground process for every terminal. It is far too large.
- **Replay with `ghostty_surface_write_buffer_replay`** instead of through the PTY. It suppresses query responses, but it races the child's first output, because Ghostty spawns the child when it creates the surface. **[likely]**
- **Replay with plain `ghostty_surface_write_buffer`.** It races too, and a replayed query makes the terminal answer into the PTY, where the shell reads it as typed input. **[likely]**
- **`ghostty_surface_needs_confirm_quit` as an alternate-screen test.** It relies on shell-integration prompt marks, and without them it probably always answers true. **[likely]**

If prompt trimming is added, cut the old prompt only with evidence: the shell is idle and the text has an OSC 133 prompt-start mark (VT path). Then cut from the last such mark.

## How it works

### Scope

`TerminalHistoryStore.recordsHistory(kind:)` decides which tabs record: `.terminal` tabs only. `TabContentView` sets `TerminalSession.recordsHistory` on the session it creates. A terminal that `AgentLauncher` or `RemoteDeviceCatalog` started to run a command already has its session, so it never records. Agent tabs on the terminal transport are excluded too: they resume with `--resume`, and their TUI redraws.

### Replay goes through the PTY

When a recording tab has a checkpoint, `TabContentView` launches `LoginShellCommand.replayingLoginShell` instead of `loginShell`. It is a `/bin/sh` prelude that:

1. Prints the replay copy with `cat`.
2. Deletes the replay copy.
3. Unsets `PLUME_RESTORE_HISTORY`, the variable that named the copy.
4. `exec`s the login shell, with `/bin/zsh` as the fallback.

- **Ordering.** The bytes reach Ghostty through the PTY as output before the login shell starts. They always land above the first prompt.
- **The checkpoint is never replayed directly.** `TerminalHistoryDisk.makeReplay` copies it to a uniquely named file in `replayDirectory`, and the prelude deletes only the copy. The checkpoint stays until a new capture replaces it.
- **Framing lives in the copy.** `replayFooter` appends an SGR reset, a hyperlink close and the dim marker line.
- **Newlines.** The checkpoint stores `\n`. The PTY turns each one into `\r\n`.
- **Responses.** `cat` doesn't suppress terminal answers, so the sanitizer keeps no sequence that asks the terminal anything.

### Shell integration

Ghostty picks its shell integration from the surface's command, so a `/bin/sh` prelude loses it unless the prelude sets it up.

**Measured on the 2.2.2026120701 pin.** The probe pasted into each tab printed whether the zsh hooks loaded (`_ghostty_precmd` defined, `_ghostty_integration_loaded` set) or, for bash, how many `ghostty` functions exist and what `PROMPT_COMMAND` holds. `GHOSTTY_SHELL_FEATURES` stays set in every case, so it proves nothing about the hooks.

| Surface command | zsh hooks | bash hooks |
|---|---|---|
| `$SHELL -li` | loaded | loaded (Homebrew bash 5.3; injected as `bash --posix`) |
| `/bin/sh -c '…; exec $SHELL -li'` | **lost** | **lost** |
| `/bin/zsh -f -c '…; exec /bin/zsh -li'` | loaded | — |
| `bash --noprofile --norc -c '…; exec bash -li'` | — | **lost** |
| `/bin/sh` prelude that sets the package's documented injection variables before `exec` | loaded | loaded |

- The package's integration scripts are its own (MIT), and each documents an environment contract for "hosts that spawn the shell themselves": `ZDOTDIR=$GHOSTTY_RESOURCES_DIR/shell-integration/zsh` plus `GHOSTTY_ZSH_ZDOTDIR` for zsh, and `GHOSTTY_BASH_INJECT=1`, `ENV=…/bash/ghostty.bash`, `GHOSTTY_BASH_ENV` and `bash --posix` for bash.
- A `zsh -f` prelude works for zsh alone: libghostty sees `zsh` and sets the injection variables, and `-f` stops the prelude reading the `.zshenv` that would undo them, so the `exec`'d login shell inherits them.

The prelude sets these variables for zsh and for any bash but `/bin/bash`. Other shells get none. fish and nushell are untested and best-effort.

### Capture

`TerminalSession.newestOutput` reads plain text through `TerminalSurface.readCells`.

`TerminalHistoryStore` captures:

1. **On quit.** `AppDelegate.applicationWillTerminate` calls `captureForTermination`. It takes the oldest capture first, within 300 ms of main-actor time, then waits up to 1 s for the writes.
2. **Before a terminal closes.** `TaskStore.forgetTab` calls `captureBeforeClosing`, so archive and a failed worktree removal keep the output. Closing a tab and deleting a task skip the capture and call `deleteHistory`.
3. **Every 60 s,** so a crash loses little. A pass takes at most three sessions, oldest capture first, and stops after 50 ms. A session whose read takes longer is skipped by this pass for 10 minutes. A file is rewritten only when its text changed.
4. **At command boundaries** (see the rules above).

#### Full-screen programs

The wrapper has no public alternate-screen flag, so `TerminalSession.newestOutput` infers one. It returns nothing, and the checkpoint stays, when all of these hold:

- the whole screen fits in the grid, because the alternate screen has no scrollback;
- a program other than the tab's own shell is in front (`TerminalForeground.program(inFront:)`);
- the terminal's line mode (`ICANON`) is off.

The foreground process can be the shell while a picker has the screen: zsh and bash run `vim $(fzf)`'s substitution in their own process group. So another process in that group counts as in front when it holds the terminal open for reading. A prompt helper such as gitstatusd doesn't, so it never stops saving.

A short session in a REPL, `ssh` or a nested shell matches too. Its output is saved once it returns to the tab's shell or scrolls past one screen. A login shell that runs under an interpreter, such as xonsh under Python, is not recognized as a shell, so its output is saved only once it scrolls past one screen.

#### Trimming

`TerminalHistoryTrimmer.prepare` does this:

- Sanitizes the newest lines.
- Drops the marker line of an earlier restore, `login`'s lines at the top and trailing blank lines.
- Keeps the newest 2,000 lines, capped at 256 KiB, cutting at a line boundary where it can.
- Returns nothing for blank text, which keeps the checkpoint.

It doesn't remove the old prompt. Dropping the last line blindly can delete real output, and a prompt can span several lines.

### Sanitizer

The sanitizer is a pure function, `TerminalHistorySanitizer.sanitize(_:)`. It tokenizes first and filters second. It fails closed: anything it can't parse as a whole, allowed token is dropped. Captures are plain text, and it runs on them as a safety net.

- **Tokenize.** Split the input into printable text and whole control tokens: C0, C1 (8-bit, as UTF-8 code points U+0080–U+009F), `ESC` plus one byte, CSI, OSC, DCS, APC, PM and SOS. String sequences end at BEL or ST (`ESC \`). An unterminated sequence at the end of input is dropped whole.
- **Keep:** printable text, `\t`, `\n`, SGR (`CSI … m`) whose parameters are only digits, `;` and `:`, and OSC 8 hyperlinks whose URI is `http`, `https` or `file`.
- **Drop everything else.** That includes:
  - every other CSI (cursor motion, erase, mode sets, queries);
  - every other OSC, including palette and default colors (4, 10–19, 104, 110–119), title (0–2), working directory (7), notification (9, 777), clipboard (52) and prompt marks (133);
  - DCS, APC, PM and SOS;
  - other `ESC` forms and lone `ESC`;
  - `\r` and the other C0 and C1 controls.
- **Bracket.** `bracket` starts a checkpoint with `ESC [ 0 m`. It ends it with `ESC [ 0 m` and an OSC 8 close if any hyperlink was opened.
- **Trim on token boundaries.** `tail` never splits a sequence or a multibyte character.

Dropping palette and default-color sequences means restored text follows the current theme. Dropping state-changing sequences means replay changes nothing live, such as the title, the working directory or the clipboard.

### Storage

| Item | Value |
|---|---|
| `AppPaths.terminalHistoryDirectory` | `applicationSupport/terminal-history`, mode 0700 (history can hold secrets), excluded from backups |
| `TerminalHistoryDisk.file(for:)` | `<dir>/<tabID>.txt`, written atomically, mode 0600, sanitized text only; its modification time is the capture time |
| `TerminalHistoryDisk.replayDirectory` | `<dir>/replay`, mode 0700, for the replay copies |

- **History files are not SwiftData.** Only the terminal unread flag below goes into SwiftData.
- **Writes and deletes share one serial queue,** so an earlier queued write can't recreate a deleted file.
- **Launch sweep** (`TerminalHistoryStore.start`, before any view):
  - Empty `replay/`.
  - Delete anything not named `<tab ID>.txt`, such as the temporary file a crash during an atomic write leaves.
  - Delete a checkpoint whose tab ID no `TaskTab` has. Archived tasks' tabs count.
  - Delete checkpoints older than 30 days.
  - With the setting off, delete the whole directory instead.
- Debug and worktree builds have their own `applicationSupport` (`Plume.debug…/`), so builds never share history.

### Restoring

- `TabContentView` makes the replay copy before it creates the session. `SurfaceManager.session(for:options:)` reads options only at creation, so this affects only the first surface after launch.
- **When replay happens.** The selected task's tabs mount at launch. Other tasks' tabs create their sessions on first visit. A tab in an unvisited task therefore keeps its checkpoint untouched until the user opens it.
- **Width.** A hidden tab can replay into a surface whose final size is not settled yet. Replayed lines end in hard newlines. A line longer than the new width wraps, and a shorter one stays as it was. **[likely]**

### Terminal unread state

Terminal tabs restore their unread mark, as chat tabs do.

- `UnreadStore.onMarkChanged` reports it, and `UnreadPersistence` saves it on `TaskTab.terminalUnread`.
- `UnreadPersistence` brings it back through `UnreadStore.restoreTerminalMark(tabID:)`, at launch and on unarchive.

### Types

| Type | Role |
|---|---|
| `TerminalSession` | `recordsHistory`, `replay`, and `newestOutput(lines:maxBytes:)` on the main actor |
| `TerminalScreenTail` | Finds the end of the scrollback to read |
| `TerminalForeground`, `CommandBoundaries` | Full-screen detection and command boundaries |
| `SurfaceManager` | `recordingSessions`, `closeCount(for:)` and the title reports |
| `TerminalHistoryStore` (`Plume/Sessions/`) | When to capture |
| `TerminalHistoryDisk`, `TerminalReplay` (same file) | The serial write and delete queue, replay copies, the launch sweep and the termination wait |
| `TerminalHistoryTrimmer`, `TerminalHistorySanitizer` | The pure trimming, tokenizing and filtering |
| `LoginShellCommand` | `replayingLoginShell(shell:integration:)` |

Every `ghostty_*` call stays in the wrapper or in `Plume/Ghostty/`, under the rule in `CLAUDE.md`.

## Edge cases

- **Theme change between quit and relaunch.** Restored default-colored text uses the new theme, and explicit SGR colors stay.
- **Wide characters, emoji and combining marks.** Trimming happens on token boundaries, so no character is split.
- **Very long scrollback.** A capture reads only the newest rows, so its cost doesn't grow with `scrollback-limit`. In a Debug build, a read after `seq 1 60000` took about 20 ms, and one of 200-column lines took 86 ms. A read over 50 ms pauses only the 60 second pass for that tab, for 10 minutes. Command boundaries, quitting and closing still capture it.
- **A shell that prints at startup** (MOTD, `.zshrc` warnings) prints after the replay, which is the right order.
- **Crash mid-write.** Atomic writes mean a torn file never replays.
- **Debug next to release.** Separate application-support directories mean no shared files.
- **Privacy.** Files are mode 0600, contents are never logged, and files go with their tab.
- **Import.** Plume already imports cmux sessions (`Plume/Import/Cmux/`). Bringing their saved scrollback into this store is a possible follow-up, not part of this item. If it is done, treat that history as untrusted; the sanitizer already does.

## Tests

- **`TerminalHistorySanitizerTests`:** the keep and drop rules and the trimmer.
- **`TerminalHistoryStoreTests`:** checkpoints, replay copies, the launch sweep, the screen tail and full-screen detection.
- **`LoginShellCommandTests`:** the replaying prelude.
- **`GhosttyShellIntegrationContractTests`:** the integration variables, against the pinned package.
- **Manual check:** quit and relaunch with a shell tab, and confirm the output sits above a prompt at column 0, the clipboard is unchanged and shell integration works.
