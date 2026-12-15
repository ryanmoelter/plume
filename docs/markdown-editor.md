# Markdown tabs

A markdown tab (`TabKind.markdown`) edits one file on disk, `TaskTab.markdownPath`. It uses the composer's WYSIWYM editing: the text is always plain markdown, `MarkdownComposerStyler` styles it, and `ComposerDecorations` draws over hidden markers. It has no chat behavior.

## Opening one

- The + menu's "Markdown File…" and File ▸ Open Markdown File… (⌘O) show an open panel in the selected tab's folder. It accepts `.md`, `.markdown`, `.mdown`, `.mkd` and plain text.
- A chat link to a markdown file opens it as a tab of the task on screen. Holding ⌘ reveals it in Finder instead, as do links outside a task window. `MarkdownTabOpening` routes the click, the way `PullRequestOpening` routes a pull request link.
- `plume open <file.md>` opens it in the calling tab's task (`docs/cli.md`).

Every route ends in `TaskStore.openMarkdownTab`, which reuses a tab already open on the same standardized path in that task. A new tab lands right after the selected tab.

## Where state lives

SwiftData holds only the path. Everything else is in memory, in `MarkdownDocumentStore.shared`, one `MarkdownDocument` per tab ID. `TaskStore.forgetTab` drops it, which closing the tab, archiving its task and deleting its task all go through.

A document owns its editor's AppKit views (`MarkdownEditorView`: a scroll view, a `MarkdownEditorTextView`, and a `MarkdownEditorCoordinator`). They are created once and handed back on every mount, the way `TerminalSession` holds its view. The tab unmounts while hidden, and a task switch keeps the text, undo stack, selection, scroll position and layout. A long file is never restyled again for a remount.

The text lives only in the text view's storage. A keystroke never writes it to a binding or to `@Observable` state. The coordinator only flips `isDirty` on the first edit, writing the observable only when it changes. Undoing back to the saved text still reads as dirty.

## Disk

- **Reading.** The file is read off the main actor and applied on main. A file that isn't UTF-8 shows a failed state with Reveal in Finder. A missing file opens empty, marked deleted, so a save creates it.
- **Saving.** File ▸ Save (⌘S) and the chip's menu capture the text on main, then write it as UTF-8, atomically, off main. The write goes through a symlink to its target rather than replacing the link. Saving clears `isDirty` unless typing continued during the write, and records the text as the last known disk text.
- **Watching.** A `FileWatcher` with `createsFile: false` watches the file, debounced 250 ms, and reads off main. Disk text equal to the last known disk text is our own save, and changes nothing. Otherwise, a clean buffer reloads in place, keeping the selection (clamped) and the scroll offset; that costs one restyle. A dirty buffer keeps its text and shows a banner, "This file changed on disk.", with Reload (discard edits) and Keep Mine (adopt the disk text as last known, so the next save overwrites it). A deleted file shows "This file was deleted. Save to recreate it."

## Unsaved changes

`MarkdownUnsavedChanges` owns the alerts; `TaskStore.closeTab` stays free of UI.

- Closing a dirty tab, by its chip's close button or ⌘W, asks Save / Don't Save / Cancel. A failed save keeps the tab open and shows the error.
- Archiving or deleting a task with dirty tabs asks once, listing the files, before the existing removal flow.
- Quitting with any dirty document asks Save All / Don't Save / Cancel before the agents-and-VMs alert. Quitting saves on the main thread, since it can't wait on a task.

The chip shows a neutral dot while the tab has unsaved changes, and its tooltip is the full path.

## Layout

The editor sets `laysOutWholeText = false`: a restyle or a width change lays out only around what is visible, never the whole document. Typing near the top of a 3,000-line file therefore costs about as much as typing anywhere else. The opt-in keystroke benchmark (`MarkdownEditorTypingBenchmark`, gated on `PLUME_COMPOSER_BENCH` like the composer's) measures it.

The text column is centered and at most 720 pt wide, with at least 24 pt each side and 20 pt above and below. `MarkdownEditorTextView` recomputes `textContainerInset` on every width change, and the decorations follow through `textContainerOrigin`.

The editor obeys the composer's TextKit 2 rules: it never overrides `draw(_:)` and never reads `layoutManager`. `MarkdownDocumentTests.theEditorStaysOnTextKit2` guards this.

## Driving it from an agent

The open panel and the unsaved-changes alerts are modal, so an agent can't drive them. Use these instead:

- `plume open <file.md>` from a tab.
- The debug control server's `markdown.open`, `markdown.state` and `markdown.save` (`docs/control-server.md`). The editor is `markdown-editor`, with `value` `dirty` while unsaved; the banner is `markdown-disk-banner`, with `markdown-reload-button` and `markdown-keep-mine-button`.
