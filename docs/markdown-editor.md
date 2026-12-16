# Markdown tabs

A markdown tab (`TabKind.markdown`) edits one file on disk, `TaskTab.markdownPath`. It uses the composer's WYSIWYM editing: the text is always plain markdown, `MarkdownComposerStyler` styles it, and `ComposerDecorations` draws over hidden markers. It has no chat behavior.

## Opening one

- The + menu's "Markdown File…" and File ▸ Open… (⌘O) show the open palette (`MarkdownOpenPalette`), a Spotlight-style search field floating over the task's tabs. File ▸ Open… targets the focused pane; in a split task, the + menu targets its own pane. ⌘O is a fixed chord that `TerminalShortcutMonitor` claims ahead of a focused terminal, so terminal programs never see it. The palette lists only markdown files for now, and its placeholder says so; the menu item's name leaves room for other kinds.
  - **Scope.** The palette searches the project of the tab the target pane shows: the git repository holding that tab's folder (`TabDirectoryStore.directory(for:)`), or the folder itself outside git. It lists through `FileMentionIndex`, the mention menu's index, so ignored files stay out, and keeps only `.md`, `.markdown`, `.mdown` and `.mkd` files (`MarkdownFileKind`). Ranking is `FileMentionMatcher` with `matchesAnySubsequence`, so a scattered query like `shcs` finds `showcase.md`. With no query it lists the most recently modified files. The index may answer first with a listing it is refreshing; the list updates when the refresh lands, so a file made since the last listing still appears. Listing, ranking and creating all run off the main actor; a result for an older query never replaces a newer one, and "Searching…" shows only after 250 ms.
  - **Rows.** Each file row shows the name, with the matched characters bold, over its folder. While the query is non-empty and names no existing file, the last row is "Create “<path>”": the query relative to the project root, with `.md` appended unless it has a markdown extension, and a `/` making folders. An absolute path, a `..` or a `:` gets a "Can't create this file" row that says why instead. Choosing the create row writes the file empty, creating its folders, and opens it; a file already there opens untouched.
  - **Keys.** The field takes focus on open. ↑ and ↓ move the selection, which starts on the first row (the create row when nothing matches). Return opens the selected row, ⌘Return reveals a file in Finder, and Esc closes the palette and hands focus back. A click outside closes it too. A local key monitor (`MarkdownOpenPaletteMonitor`) handles these keys, not the field.
  - **Finder.** The folder button at the field's right end closes the palette and shows the open panel, starting in the project root. The panel accepts the markdown extensions and plain text.
- Save is ⌘S: the menu item is enabled only while the selected tab is a loaded markdown tab that needs saving, the same rule as the chip's Save (`MarkdownDocument.canSave`). In a terminal the chord falls through to the program. The `TaskCommands` that carry the item are rebuilt when `MainWindow`'s body reads a changed document, and `MarkdownTabActions.save` checks `canSave` again when it runs, so a stale enabled state saves nothing.
- A chat link to a markdown file opens it as a tab of the task on screen. Holding ⌘ reveals it in Finder instead, as do links outside a task window and links to a file that doesn't exist. `MarkdownTabOpening` routes the click. A window showing a surface such as Reviews suspends its entry rather than dropping it, so the window it recorded survives until the window shows a task again.
- `plume open <file.md>` opens it in the calling tab's task (`docs/cli.md`). It refuses an archived task.

Every route ends in `TaskStore.openMarkdownTab`, which reuses a tab already open on the same standardized path in that task, in whichever pane it is. A new tab lands right after the tab its pane shows, or past the end of the child-session group that tab is in, so it never splits a parent from its children.

## Where state lives

SwiftData holds only the path. Everything else is in memory, in `MarkdownDocumentStore.shared`, one `MarkdownDocument` per tab ID. `TaskStore.forgetTab` drops it, which closing the tab, archiving its task and deleting its task all go through.

A document owns its editor's AppKit views (`MarkdownEditorView`: a scroll view, a `MarkdownEditorTextView`, and a `MarkdownEditorCoordinator`). They are created once and handed back on every mount, the way `TerminalSession` holds its view. The tab unmounts while hidden, and a task switch keeps the text, undo stack, selection, scroll position and layout. A long file is never restyled again for a remount.

One editor can be in only one window. When the same tab shows in two windows, the first to mount it holds the editor (`MarkdownDocument.editorOwner`), and the other shows "Open in another window" with a Show Here button (`markdown-show-here-button`) that moves the editor over. When the holding slot unmounts, a waiting slot takes the editor.

The text lives only in the text view's storage. A keystroke never writes it to a binding or to `@Observable` state. The coordinator only flips `isDirty` on the first edit, writing the observable only when it changes. Undoing back to the saved text still reads as dirty.

## Disk

- **Reading.** The file is read off the main actor and applied on main. A file that isn't UTF-8 shows a failed state with Reveal in Finder. A missing file opens empty, marked deleted, so a save creates it.
- **Saving.** File ▸ Save (⌘S) and the chip's menu capture the text on main, then write it as UTF-8, atomically, off main. Saves write one at a time, in the order they were asked for. Each save takes a generation number, and `MarkdownWriteGate` drops a write older than one already on disk. That covers quitting, which saves on main (`saveNow`) while an async save may still be queued or writing: the async write either finishes first or skips itself. `didWrite` likewise ignores a save older than the newest it recorded. An existing file is replaced through `FileManager.replaceItemAt`, which keeps its permissions. The write goes through a symlink to its target rather than replacing the link. A hard link is not kept: the save makes a new file. Saving clears `isDirty` unless typing continued during the write, and records the text as the last known disk text.
- **Watching.** A `FileWatcher` with `createsFile: false` watches the file, debounced 250 ms, and reads off main. Disk text equal to the last known disk text, or to any save still writing, is our own save, and changes nothing. A check during which a save finished drops its read, since that save's own watcher event checks again. Otherwise, a clean buffer reloads in place, keeping the selection (clamped) and the scroll offset; that costs one restyle. A dirty buffer keeps its text and shows a banner, "This file changed on disk.", with Reload (discard edits) and Keep Mine (adopt the disk text as last known, so the next save overwrites it). If the file returns to the last known text, the banner goes away. While the banner shows, a save the user asks for (⌘S, File ▸ Save, the chip's Save, or Save in an unsaved-changes alert) first asks "<name> changed on disk." with Save Anyway and Cancel. Keep Mine is the way to overwrite without that question. `MarkdownDocument.saveReplacesOutsideChange` decides; `MarkdownUnsavedChanges.confirmOverwrite` asks. A deleted file shows "This file was deleted. Save to recreate it." A file that exists but can't be read (not UTF-8, or no permission), whether the watcher or a Reload finds it, keeps the buffer editable and shows the error, with Try Again and Keep Mine; only a failed first load shows the failed state. Its content is unknown, so a save asks the same Save Anyway question until Keep Mine. Try Again checks the disk again the way the watcher does and never discards edits: a dirty buffer whose file now reads differently gets the changed-on-disk banner, a file back at the last known text clears the banner, and only a clean buffer reloads in place.

## Unsaved changes

`MarkdownUnsavedChanges` owns the alerts; `TaskStore.closeTab` stays free of UI. Each alert is a sheet on the window showing the tab's task, awaited from a task, so the main run loop keeps running while it waits. With no window it falls back to `runModal`. A second close or removal of the same tab or task while its question is up does nothing.

A document needs saving (`MarkdownDocument.needsSave`) when it is dirty, or when its file was deleted on disk and the buffer has text, since the buffer is then the only copy. A file that was missing when the tab opened and is still empty needs nothing. Every alert below and the chip's dot use this one rule.

- Closing a tab that needs saving, by its chip's close button or ⌘W, asks Save / Don't Save / Cancel. A failed save keeps the tab open and shows the error. Typing during the save asks again.
- Archiving or deleting a task with tabs that need saving asks once, listing the files, before the existing removal flow. `CLICommandHandler.deleteTask`, which app code calls without a user to ask, keeps such a task instead.
- Quitting with any document that needs saving asks Save All / Don't Save / Cancel before the agents-and-VMs alert. This alert alone is app-modal (`runModal`), and quitting saves on the main thread, since `applicationShouldTerminate` can't wait on a task.

The chip shows a neutral dot while the tab needs saving, and its tooltip is the full path.

## Layout

The editor sets `laysOutWholeText = false`: a restyle or a width change lays out only around what is visible, never the whole document. Typing near the top of a 3,000-line file therefore costs about as much as typing anywhere else. The opt-in keystroke benchmark (`MarkdownEditorTypingBenchmark`, gated on `PLUME_COMPOSER_BENCH` like the composer's) measures it.

The text column is centered and at most 720 pt wide, with at least 24 pt each side and 20 pt above and below. `MarkdownEditorTextView` recomputes `textContainerInset` on every width change, and the decorations follow through `textContainerOrigin`.

The editor obeys the composer's TextKit 2 rules: it never overrides `draw(_:)` and never reads `layoutManager`. `MarkdownDocumentTests.theEditorStaysOnTextKit2` guards this.

## Driving it from an agent

The open panel and the quit alert are modal, so an agent can't drive them. Use these instead:

- The open palette. Invoke the + menu's `new-markdown-tab-menu-item` (labelled with the pane in a split) or `open-markdown-command`, `setValue` the query on `markdown-open-field`, then `invoke` a `markdown-open-row` (labelled with its relative path) or `markdown-open-create` (labelled with the path it creates). `docs/control-server.md` has the details.
- `plume open <file.md>` from a tab.
- The debug control server's `markdown.open`, `markdown.state` (which returns the buffer as `text`), `markdown.save` and `markdown.alert`, which reads and presses the close, removal and overwrite sheets (`docs/control-server.md`). `markdown.save` never asks before overwriting an outside change; its result's `overwroteOutsideChange` says whether it did. The editor is `markdown-editor`, with `value` `dirty` while unsaved; the banner is `markdown-disk-banner`, with `markdown-reload-button` and `markdown-keep-mine-button`.
