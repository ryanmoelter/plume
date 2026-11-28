## Diff document

The diff is one view-based `NSTableView` (`ReviewDocumentController`). Line rows draw with Core Text. Only drafts and threads host SwiftUI.

### Sources

A `ReviewSource` names a folder and a range: `.workingTree` or `.commits(base:head:)`. Get a model with `ReviewStore.shared.model(forKey:source:)`, then embed `ReviewDocumentView(model:)`. Call `retain()` when the view appears and `release()` when it goes.

- The working tree is watched and has a base picker. Its key is the folder.
- A commit range is fixed. It never watches the folder and lists again only on `refresh()`. It reads the new side from `head`, not from disk.
- `.commits` diffs the two commits directly. For pull request semantics, pass the merge base as `base`.
- A second call with the same key and a different source replaces the model.

### Layouts

`AppSettings.reviewDiffLayout` picks unified or split for every document. `ReviewLayoutSwitch` is the control. In split, `DiffSplitPairing` pairs a run of removals with the run of additions after it. Each half wraps, and the row takes the taller half's height. A changed pair marks the part between its common prefix and suffix. A switch keeps the top line by its numbers.

### Context

`DiffContextExpander` finds the unchanged runs between hunks, above the first and below the last. An expander row stands for each run still hidden. It shows 20 more lines from either end, or all of a run of 20 or fewer. A run shown in full joins the hunks beside it.

The model loads the new side with each diff load. Deleted and binary files have no new side, so they get no expanders. Expansion state lives per file and resets when the file's diff changes.

### Comments and threads

A gutter click drafts a comment on one line. A drag drafts on a range, and shift-click extends the last one. In split, the half clicked sets the side. A draft opens in an editor: ⌘↩ saves and Esc cancels. Drafts persist per review key under `review-drafts/` in Application Support.

`ReviewModel.setInlineThreads(_:)` places threads from elsewhere. Each one shows after the line it ends at. A thread inside a hidden run opens enough of it to show the thread with three lines around it. The host draws a thread through `ReviewModel.threadContent`. Call `invalidateThreadHeight(_:)` when its content changes size.

`ReviewCommentBar(model:sink:)` sends drafts through a `ReviewCommentSink`. A sink's `deliver` clears what it sent, with `markDelivered(_:)` or `clearComments()`.
