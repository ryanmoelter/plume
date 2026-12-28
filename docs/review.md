# Review

## GitHub data

`PullRequestDetailStore` (`Plume/Forge/Review/`) loads one pull request and makes every write a review tab needs. `PullRequestReviewRegistry` makes one store per `PullRequestReference` and keeps it for the app's lifetime.

### Transport

Every request is `gh api graphql --input <file>`. `GitHubGraphQLRequest` builds the whole body (`query` plus `variables`), and `GitHubGraphQL.ghRunner` writes it to a uniquely named file in the per-user temporary directory and removes it when the request ends, failed or cancelled. A file, not stdin, because `GHCommand` runs `gh` under an interactive login shell, and its startup files may read stdin. `gh` owns auth and the host. Plume holds no token.

Every query names the repository with `owner` and `name` variables, so the working directory picks only the host. `gh` runs in the task folder while it exists, and in the home directory otherwise. The folder comes from the latest tab that opened the pull request with one.

If GitHub answers with `errors[]`, `gh` prints `gh: <message>` and exits 1. `GitHubGraphQL.message(for:)` strips the prefix, so a banner shows GitHub's own words, such as "Can not approve your own pull request".

### The detail query

`GitHubPullRequestDetailQuery.detailQuery` fetches the whole pull request in one request:

- Core fields, author, labels (50), assignees (50), and the head commit's `statusCheckRollup` contexts (100), folded by `CheckContext.latestRuns`.
- `reviewRequests`, `latestOpinionatedReviews` and `latestReviews`, merged into `reviewers`.
- `mergeable`, `mergeStateStatus`, the repository's allowed merge methods, `viewerPermission` and the pull request's `viewerCan…` flags.
- `reviewThreads` (the newest 100), each with its first 100 comments.
- `timelineItems` (the newest 100), limited to the 17 types in `timelineItemTypes`.

Both connections page backward (`last:` and `before:`). If a thread list or a timeline has older pages, the store fetches them with `threadsPageQuery` and `timelinePageQuery` and puts each one in front. It stops at `maxPages` (10) per connection, so a longer list loses its oldest items, never the newest. `isTimelineTruncated` and `areThreadsTruncated` mark a list cut short, and the Overview then shows "Earlier activity isn't shown" above the timeline, with a link to GitHub.

### Assembly rules

`assemble` is pure: decoded response in, `PullRequestDetail` out.

- Consecutive commits become one `.commits` item. A hidden item between two commits does not split them.
- A thread belongs to the review of its first comment (`pullRequestReview.id`).
- A `COMMENTED` review with an empty body that started no thread is hidden. A reply made from the diff wraps itself in such a review, and GitHub's page hides it too. GitHub's `timelineItems` already leaves most of these out, so the rule is a safety net.
- A `PENDING` review shows only to its author.
- A requested reviewer stays `.requested`, even after an earlier review. Everyone else shows their latest opinionated review, or else their latest review. The pull request's author is never a reviewer.
- GitHub repeats `line` as `startLine` on a single-line thread. The model's `startLine` is nil for one.
- `viewer.canReview` means the viewer may approve or request changes, so it is false on the viewer's own pull request.

### Writes

`GitHubPullRequestMutations` builds each mutation as a pure function, with every argument in one `$input` variable. A review sends `commitOID` set to the head the viewer saw, so a push in between cannot move its threads.

- Labels and assignees are written as a diff from the current set: one add and one remove.
- Reviewers are replaced with `requestReviews(union: false)`. The store keeps the requested teams' ids so the call can name them again. A login that already reviewed is not asked again.
- Assignees and reviewers need node ids, so the store looks up logins first, one aliased `user` field per login.

After a write succeeds, the store applies its obvious effect to `detail` at once, then refetches. A refresh that started before the write is discarded. A failed write changes nothing in `detail`, sets `lastError` and throws `GitHubGraphQLError`.

A review, a merge, a conversation comment and a reply to one thread each run one at a time. GitHub would post a second copy, so the store refuses a second call while the first runs, whichever view sent it.

### Polling

Refreshes coalesce: a call during a running refresh waits for that one. The registry starts the first refresh when it makes a store. After that, the store polls every 60 seconds while some caller holds it active with `setActive(true)`, and every 10 minutes once the pull request is merged or closed. Calls to `setActive` must pair. A failed refresh sets `state` to `.failed` and keeps the last `detail`.

### Tests

The store takes a `GitHubGraphQL.Runner`, a closure from request to response data. Tests pass a fake that records each request and answers from a fixture, so no test runs `gh`.

The fixtures in `PlumeTests/Fixtures/Forge/pr-detail-*.json` are real responses to `detailQuery`. `GitHubPullRequestLiveTests` saves them and exercises every write against `ryanmoelter/stack-script-test#11`. It runs only with `TEST_RUNNER_PLUME_LIVE_GITHUB=1`. Run it after a change to the query, and commit the new fixtures it writes. Point writes only at `stack-script-test`.

### Fake GitHub backend

A Debug build can serve every pull request from a stateful fake instead of GitHub. Set `PLUME_PR_FIXTURE=<scenario>` and `PullRequestReviewRegistry` asks `FakeGitHub` first. `PLUME_REVIEW_QUEUE_FIXTURE` also routes the review queue's fixture rows here, each to its own scenario, with no `PLUME_PR_FIXTURE` needed (`docs/control-server.md`). Nothing runs `gh`, nothing touches the network, and no actor has an avatar to fetch. `docs/fake-backends.md` has the general rule. The code is in `Plume/Forge/Review/Fake/`, all `#if DEBUG`, and `PlumeTests/FakeGitHubTests.swift` covers it.

- `FakeGitHubServer` is GitHub's side. It holds the detail and changes it the way GitHub does: a review adds its review and threads, a reply joins its thread, a label change adds a labeled event, a merge sets the state and adds a merged event. Ids come from a counter, the viewer is the author, and the clock is injected.
- `FakePullRequestReviewing` is the client. It keeps the store's contract: a write with the same key as one in flight is refused, a failed write sets `lastError` and throws `GitHubGraphQLError`, and every write refetches. Others' activity reaches it only on its next fetch, which the poll or the Refresh button runs.
- `FakeGitHubRepository` builds a real git repository with `git fast-import`. It has a base commit, two head commits and a third "pushed" commit, with fixed authors, dates and config, so every build has the same oids. It lives in `<Application Support>/fake-github/<name>-<fingerprint>`, and a later launch reuses it. `PullRequestCheckout.useFakeClone` makes it the pull request's clone, so Files diffs it with no fetch. Thread anchors point at real lines in it.

The server refuses what GitHub refuses. These messages are GitHub's text: "Can not approve your own pull request", "Can not request changes on your own pull request", "Line could not be resolved", "Head branch was modified. Review and try the merge again.", and "Could not resolve to a node with the global id of '…'". The rest have the same shape but are approximations: a commit not in the pull request, a start line in another hunk, an already-merged or closed pull request, a conflict, a draft, a disallowed merge method, a missing permission, and a missing login.

**Scenarios.** `1` or an empty value means `rich`. An unknown name fails to load and lists the known ones.

| Scenario | What it shows |
|---|---|
| `rich` | The viewer's own pull request: a markdown description, four reviews with multi-line, resolved, outdated and old-side threads, labels, a team and a user requested, an assignee and mixed checks. |
| `theirs` | `rich`, but authored by someone else, so the viewer can approve. The viewer is a requested reviewer. |
| `minimal` | Only the commits. |
| `checks-failing` | Failing required checks, so merging is blocked. |
| `conflicts` | `rich` with conflicts. |
| `merged`, `closed`, `draft` | Those states. |
| `large` | `rich` plus 60 more files and 120 more timeline items, for paging. |
| `no-clone` | `rich` with no clone, so Files shows its no-clone state. |
| `loading` | The first fetch never returns. |
| `error` | Every fetch fails, as for a pull request that doesn't exist. |
| `read-only` | Someone else's pull request; the viewer can only comment and review. |
| `reviewed` | `theirs`, but the viewer already approved it and has no open request. |
| `media` | A description, comment and review full of attachments: `<img>` with a height, `![alt](url)`, a bare video attachment, a `<video>` tag, a bare attachment that resolves to an image, a before/after table of `<img>` cells, an animated GIF, an SVG, `<details>` with an `<h3>` summary holding an image and a table, `<details open>`, a nested `<details>`, an image that fails to load, and a linked badge from another host that waits for a click. |

A fixture launch also swaps the media loader for `FakeRemoteMediaFetcher`, which draws each image and video from its URL rather than downloading it (see "Images, videos and details" below).

**Knobs.**

- `PLUME_PR_FAKE_DELAY_MS=<ms>` delays every call, media loads included.
- `PLUME_PR_FAKE_FAIL=<operation>,…` fails those operations every time. The names are `FakePullRequestReviewing.Operation`'s cases, such as `merge` or `submitReview`. `next-write` fails the next write once.
- `PLUME_PR_FAKE_POLL_S=<seconds>` sets the poll interval. It defaults to 10.
- The tab's ⋯ menu has a "Fake GitHub" section: Push New Commits (`pr-fake-push`), Incoming Comment (`pr-fake-incoming-comment`), Incoming Review (`pr-fake-incoming-review`) and Fail Next Write (`pr-fake-fail-next-write`). A push moves the head to the pushed commit and relocates or outdates each thread. Incoming items arrive on the next fetch.

**Launch.** Use a fresh `PLUME_APP_SUPPORT`. `PLUME_OPEN_PR` needs `PLUME_SEED_TASKS=1`, and its value can be any reference.

```
env -u CLAUDE_CODE_CHILD_SESSION -u CLAUDECODE open -g -n "$APP" \
  --env PLUME_APP_SUPPORT=/tmp/plume-fake --env PLUME_CONTROL_SOCKET=/tmp/plume-fake.sock \
  --env PLUME_SEED_TASKS=1 --env PLUME_LABS_REVIEW=1 \
  --env PLUME_PR_FIXTURE=rich --env PLUME_OPEN_PR=plume/greeter#12
```

**Adding a scenario.**

1. Add an entry to `FakeGitHubScenario.all`. Its closure edits a `Builder`, which already holds an open pull request by the viewer with the repository's commits on the timeline.
2. Start from `conversation(&builder)` to get the rich timeline, or add only what the scenario needs with `comment`, `review`, `thread`, `label`, `request` and `checks`. `thread` takes the text of a real line, so an anchor can't drift from the repository.
3. For different files, add a `FakeGitHubRepository.Content`. Its fingerprint changes with its text, so a changed content builds a new repository.
4. Add the name to the table above. `FakeGitHubScenarioTests` checks every scenario's threads against the real hunks.

### Images, videos and details

Descriptions, comments and reviews are markdown, rendered by the same `MarkdownBlockView` the chat uses, so everything here applies in the chat too.

- **Media.** A paragraph of only images and videos parses to `MarkdownBlock.media`; prose mixed with them splits around them in source order. `MarkdownHTML` recognizes `<img>`, `<video>`, `![alt](url)` (a `<…>` destination may hold spaces, a bare one balanced parentheses, and either one backslash escapes and an optional title), a linked image (`[![alt](src)](link)`, `[<img>](link)` or `<a>` around `<img>`), and a bare URL alone on its line when it is a GitHub attachment or ends in a video extension. GitHub uses one attachment URL shape for images and videos, so a bare one is `.unknown` until the response's content type decides. A table cell of only images draws them, 200 points wide unless they carry a size. A `width` or `height` counts only as a finite number from 1 to 8192. The scan is linear in the paragraph's length, since a comment's text comes from anyone; it treats a tag as holding no other `<`, and a paragraph longer than 32K UTF-16 units reads as plain text.
- **What loads.** `RemoteMediaPolicy` decides. GitHub's own media loads on its own: `https://github.com/user-attachments/assets/…`, the legacy `https://github.com/<owner>/<repo>/assets/…`, and anything on `*.githubusercontent.com`. Media on any other `https` host shows a "Load image from <host>" card and fetches only when clicked, since fetching it tells that host who read the page; the choice lasts as long as the view, but media already in the cache shows at once. A protocol-relative `//host/path` is `https`. Plain `http` never loads, since App Transport Security refuses it, and shows the Open in Browser card. A URL whose path has `.` or `..` segments, or an encoded slash, dot or backslash, never counts as GitHub's. A local path (`/…`, `~/…`, `file://`) loads only where a view sets `markdownSourceTrust` to `.local`, as the chat does at `ChatListItemRoot`. The default is `.forge`, which refuses them. A raw path is read literally first and percent-decoded only when nothing is there, since a file name may contain `%20`. A local path must be a regular file, checked with `lstat`, and a path under `/net`, `/Network`, `/home` or `/Volumes` is refused before any file system call, since looking it up can mount a share. WebM never loads, since AVFoundation can't play it.
- **Loading.** `RemoteMediaStore` keeps decoded media in an `NSCache` capped at about 150 MB of pixels. A failure is retried after 30 seconds. A private repository's attachments 404 without auth, so a request carries the `gh auth token` only for a GitHub attachment URL. GitHub answers with a redirect to signed storage (`github-production-user-asset-*.s3.amazonaws.com`). `RemoteMediaPolicy.redirected` drops the token from every redirect that doesn't qualify on its own. It also keeps an automatic load on GitHub's hosts and that storage, judged against the request that started the load rather than the last hop. A 401, 403 or 404 on a request that carried the token drops the token and retries once, only if a fresh lookup returns a different token. A `gh` lookup's answer, found or not, stands for 60 seconds, so a refused token or a signed-out `gh` doesn't run `gh` for every attachment. Views loading the same media share one download, which is cancelled once no view waits on it; a cancelled download caches nothing. Downloads stream to disk and stop past 50 MB for an image or 500 MB for a video. An image whose header claims more than 100 megapixels is refused undecoded. A local file is checked again each time a view shows it, by device, inode, modification time and size, and reloads when any of them changed. A load's result never replaces one from a load started after it.
- **The disk cache** lives under `~/Library/Caches/<bundle id>/remote-media/`, one folder per URL hash. A file's extension comes from its bytes: ImageIO's type for an image, the response's MIME type for a video. Only known image and video extensions are stored. A download is staged in the cache's `.staging` folder and moved into its URL's folder once complete. After a download writes a new file, the cache trims itself to 1 GB, one scan at a time, least recently used first. It never removes an entry used in the last 10 minutes or among the last 4,096 loaded this session, and a memory hit counts as a use. Each entry is checked again just before it is deleted, so one stored or used since the scan stays. SVG is sniffed from its text, stored as `.svg`, and rasterized once off the main thread at twice its display size, its long side capped at 4,096 pixels. A click opens an image in the default image viewer, named explicitly, or follows a linked image's link. Media that fails to load shows a card with an Open in Browser button, since the browser has the user's GitHub session.
- **Animation.** A GIF or animated PNG animates in an `NSImageView`, unless its frames would take more than 100 MB, when it shows its first frame. It pauses while it is hidden, out of a window, or in an occluded window.
- **Video** downloads to the disk cache first and plays in an `AVPlayerView` with inline controls. It never autoplays. A video loads on its own only up to 50 MB; a larger one shows a "Play video (size)" card, and a click downloads it, up to 500 MB. In the `media` scenario, a video whose name holds `large` is 120 MB, and the fake fetcher draws an animated GIF for a name holding `gif` and an SVG for one holding `svg`.
- **Details.** `<details>` parses to `MarkdownBlock.details`, its body parsed recursively. `<details open>` starts expanded. The summary's tags are stripped; a missing or empty summary reads "Details". So does one longer than 32K UTF-16 units, or one that doesn't close within 20 lines or before the next `<details>` or `</details>` tag. A missing `</details>` runs to the end. Sections nest at most 8 deep; a deeper `<details>` reads as text. Tags inside code are ignored. In the chat, only the summary takes part in the reveal and the transcript's selection, and the body is not selectable.

Control ids: `markdown-details-toggle` (label is the summary, value `expanded` or `collapsed`, invoke toggles), `markdown-media` (label is the alt text or the URL's last path component, value `loading`, `blocked`, `loaded`, `video`, `large-video` or `failed`; invoke loads a blocked one or a large video, opens a loaded image or its link, or opens a failed one in the browser) and `markdown-media-open-in-browser`.

## Opening a pull request

Each project picks where its pull request links open (Settings ▸ Projects ▸ "Open GitHub pull requests in"): Plume, GitHub or Linear Diffs. The choice is `ProjectSettings.pullRequestDestination`, and nil means the user made none.

- With no choice, the destination is Plume while the Review lab is on, and GitHub otherwise. `PullRequestRouting.effectiveDestination` holds the rule. The setting itself lives in `Shared/`, where the CLI also reads it and treats Plume as GitHub.
- An explicit choice wins. An explicit Plume with the lab off opens GitHub.
- `ChatLinkOpener.open` routes a `github.com/<owner>/<repo>/pull/<n>` link, with any `/files` suffix or `#discussion_r…` fragment, to a pull request tab in the task on screen. The tab ignores the suffix and fragment.
- Each `TaskDetailView` registers its task with `PullRequestOpening.shared`, along with the window it sits in. Chat rows are hosted in AppKit and inherit no environment, so a global handler reaches them where an environment value would not. A link opens in the key window's task, or else the main window's (`PullRequestOpening.owner`). With neither, such as on Home, it opens the browser.
- Holding ⌘ while clicking always opens the browser. The info pane row's menu offers "Open in Plume" and "Open on GitHub" whatever the default, plus "Always Open PRs In…", which opens Settings ▸ Projects.
- While a pull request tab is on screen it tells its store it is active, and the store polls. The tab keeps showing the last detail when a refresh fails, with a "Couldn't refresh" strip and Retry.
- Tab ▸ Show Overview and Show Files switch the mode of a pull request tab. Neither has a default chord.
- With the lab off, nothing about review shows: the Tab menu hides its review commands, links open in the browser, the sidebar has no Reviews entry, and a review or review queue tab left from before shows a placeholder. The placeholder mounts no store, and `ReviewQueueStore` refuses to fetch, so nothing polls GitHub or fetches from git.
- The review queue groups its pull requests, in order: "Requested from you" (`user-review-requested:@me`), "Yours" (`author:@me`), "Requested from your team" (`review-requested:@me`) and "Reviewed by you" (`reviewed-by:@me -author:@me -review-requested:@me sort:updated-desc`). `ReviewQueueQuery` runs one search per group per repository, and the reviewed search asks for the 20 most recently updated per repository rather than 50. `review-requested` matches team requests as well as direct ones, so the reviewed search leaves out your own pull requests and any requested of you or your team again, even when another search fails. A pull request still shows only in the first group that holds it (`ReviewQueue.sectioned`). An empty group hides. A pull request you reviewed that is requested of your team again shows only under the team group, so while that group's rows are hidden (because `requested` was refused) or cut off at its limit of 50, it shows in no group.
- A review queue row opens its pull request in the review tab some task already has for it, else in the Reviews surface's second pane, beside the queue (`TaskStore.openReviewBesideQueue`). Creating that split starts the queue at the narrowest fraction, `TaskStore.splitFractionRange.lowerBound`, which the layout clamps up to `WindowMetrics.paneMinimumWidth`. The surface is one hidden `WorkTask` (`surfaceKindRaw`, created by `TaskStore.reviewsSurface(in:)`), left out of every task list (`WorkTask.listedPredicate`, `TaskStore.listed`). Its queue tab is pinned (`TaskTab.isPinned`): `TaskStore` refuses to close or move it, or to land a tab before it, and the surface takes no tab from another task. `ReviewQueueOpening` holds the routing.

## Diff document

The diff is one view-based `NSTableView` (`ReviewDocumentController`). Line rows draw with Core Text. Only drafts, threads and the host's leading row above the first file host SwiftUI.

### Sources

A `ReviewSource` names a folder and a range: `.workingTree` or `.commits(base:head:)`. Get a model with `ReviewStore.shared.model(forKey:source:)`, then embed `ReviewDocumentView(model:)`. Call `retain()` when the view appears and `release()` when it goes.

- The working tree is watched and has a base picker. Its key is the folder.
- A commit range is fixed. It never watches the folder and lists again only on `refresh()`. It reads the new side from `head`, not from disk.
- `.commits` diffs the two commits directly. For pull request semantics, pass the merge base as `base`.
- A second call with the same key and a different source replaces the model.
- Every source diffs with GitHub's hunk shape: 3 lines of context, the myers algorithm, and no external diff or textconv, whatever the user's `diff.*` config says (`GitDiffEngine.hunkOptions`). A review comment counts in GitHub's hunks.

### Layouts

`AppSettings.reviewDiffLayout` picks unified or split for every document. `ReviewLayoutSwitch` is the control. In split, `DiffSplitPairing` pairs a run of removals with the run of additions after it. Each half wraps, and the row takes the taller half's height. A changed pair marks the part between its common prefix and suffix. A switch keeps the top line by its numbers.

A wrapped line breaks at spaces and after `.,;:([{` (`ReviewTokenBreaks`, which inserts zero-width spaces and maps span offsets past them). `AppSettings.reviewShowsFileList` shows or hides the file list beside the document, and `ReviewFileListToggle` (`review-file-list-toggle`, value `shown` or `hidden`) is its control. Both settings persist, so a driver sets them with launch arguments (`-reviewDiffLayoutRaw split -reviewShowsFileList NO`) rather than clicking.

### Images

A changed image shows its before and after in place of the diff, in either layout. `GitDiffEngine.imageContent` loads both sides into a `DiffImagePair`, and `ReviewImageLayout` places them. The row's height and the cell's frames both come from that layout.

- An image is any file `FileTabContent` calls one, except SVG, which keeps its text diff. The name decides, not git's binary flag, because a Git LFS image diffs as pointer text.
- An added image shows only its after, and a deleted one only its before. A rename that kept every byte shows the image once, as "Unchanged".
- A side shown alone takes the row's whole width. A pair's halves stack when each would be narrower than 240 pt. A caption that doesn't fit its half drops the file's size first, and keeps the state and the dimensions. An image's natural size follows its resolution, as in a file tab (`ImageNaturalSize`). Both images take one scale on top of that, so a change in size shows. The scale fits the halves and a 480 pt height, and never enlarges. The width always leaves room for a scroller (`ReviewDocumentController.imageWidth`), so one appearing never changes a row's height.
- Each image sits on a checkerboard inside a 1 pt edge, as in a file tab (`ImageBackdrop`).
- When an image is rewritten on disk, its row fades to the new version over 0.15 s (`ImageCrossfade`), or cuts under Reduce Motion. The table keeps the row's cell for that. A first show, a reused cell and bitmaps loading again don't fade.
- When an image row at the top of the viewport changes height, the scroll keeps its place as a fraction of the row.
- The new side of a working tree comes from disk, and only from a regular file. Everything else comes from `git cat-file`.
- A side over 32 MB, or over `RemoteMediaLimits.maxImagePixels`, shows its size instead. A side that is a Git LFS pointer or doesn't decode shows a note. When neither side is an image, the file loads as any other does.
- Bitmaps are downsampled as they decode, and a GIF shows its first frame. Past 256 MB, `ReviewModel` drops the bitmaps the reader scrolled past, keeps their sizes, and loads them again when they come near.
- Its control is `review-image-diff`, labelled with the path. Its value is each side's pixel size or state, such as `before 1200x800, after 1200x900`, `after too-large` or `unchanged 64x64`.

### Context

`DiffContextExpander` finds the unchanged runs between hunks, above the first and below the last. An expander row stands for each run still hidden. It shows 20 more lines from either end, or all of a run of 20 or fewer. A run shown in full joins the hunks beside it.

The model reads a file's new side only when it needs it: on the first expand, or when a draft or thread sits outside the hunks. Until then the gaps come from the hunk headers. The trailing gap's length is unknown, so its expander reads "More lines below" and offers only down and all. It is left out when the diff already ends at the file's last line: an added file, or a hunk ending in "No newline at end of file". `release()` drops the new side. Deleted and binary files have no new side, so they get no expanders.

Expansions and highlighted context live per file, keyed by the file's content identity: the range's revisions plus its hunks. They survive `release()`, lifting the size cap and a reload of the same diff, and reset only when that identity changes. An expand counts from what is already open, including lines a draft or thread opened.

### Comments and threads

A gutter click drafts a comment on one line. A drag drafts on a range, and shift-click extends the last one. In split, the half clicked sets the side. A draft opens in an editor: ⌘↩ saves and Esc cancels. Drafts persist per review key under `review-drafts/` in Application Support.

`ReviewDrafts` owns a key's drafts in memory, one per key from `ReviewStore.drafts(forKey:)`. A model that replaces another for the same key shares its `ReviewDrafts`, so a draft saved just before a reload is never lost.

`ReviewModel.setInlineThreads(_:)` places threads from elsewhere. Each one shows after the line it ends at. A thread inside a hidden run opens enough of it to show the thread with three lines around it. The host draws a thread through `ReviewModel.threadContent`. Call `invalidateThreadHeight(_:)` when its content changes size.

`ReviewCommentBar(model:sink:)` sends drafts through a `ReviewCommentSink`. A sink's `deliver` clears what it sent, with `markDelivered(_:)` or `clearComments()`.

## Pull request files

A pull request tab's Files mode shows the pull request's diff in the same document as a local review tab, with GitHub's threads inline and a pending review built from drafts. `PullRequestFilesView` draws it, and `PullRequestFilesSession` (one per pull request, from `PullRequestFilesRegistry`) loads it.

### Finding the diff

GitHub's API gives no diff Plume can expand, so the diff comes from a local clone.

- `PullRequestCheckout.locateClone` tries the tab's folder first, then the task's other tabs, and every configured project. A folder matches when one of its remotes names the pull request's repository. The match ignores case and accepts https, `ssh://` and scp-style URLs.
- The head is fetched into `refs/plume/pr/<n>/head` from `refs/pull/<n>/head`, with no checkout. Branches, the index and the working tree are never touched. A head or base already present skips its fetch.
- The diff runs from the merge base of the base and head commits, as GitHub's Files tab does.
- Every fetch has a 60-second timeout and runs with `GIT_TERMINAL_PROMPT=0` and the askpass helpers turned off, so a credential prompt fails instead of hanging. The timeout kills git but not its children, which is why the prompts must be off.
- With no clone, the view says so and offers Open on GitHub. A failed fetch shows its message and Retry.

### Drafts and a new head

The model's key is `pr:<owner>/<repo>#<n>`, with no commit in it. A new head replaces the model's source under the same key, so drafts carry over. When the pull request's head moves past the diff on screen, a strip offers Reload. Submit refuses until the diff is reloaded, since a review names the head commit it was written against.

A draft's anchor is a commit, a path, a side and a line range. `ReviewComment.headOid` is the head it was written on, and `baseOid` the merge base its old-side lines count in. On Reload, `PullRequestFilesSession` moves the drafts before it shows the new diff, and `PullRequestDraftReanchoring` places each one:

- Its lines follow git's diff from its commit to the new one, following renames: the head for a new-side draft, the merge base for an old-side one. An unchanged merge base leaves old-side lines where they are. A line keeps its place shifted by the changes above it. A range that a change edits, deletes or inserts into is stale.
- The lines it lands on must still read as its quote, and must sit in one hunk of the new diff, since GitHub refuses a comment outside a hunk. Otherwise it is stale, with a reason (`ReviewComment.StaleReason`).
- If its commit is gone from the clone, as after a force-push and a gc, it falls back to matching its quote in the new diff, nearest the old line. No match, or a tie, is stale.

Drafts change only once no newer Reload has started, right before the model swaps to the new head. If the new diff can't be read, no draft moves, the older head stays on screen, and the new-commits strip shows the error, so Reload tries again.

A panel lists stale drafts at the top of the diff, as its first row (`ReviewModel.leadingContent`), so it scrolls away with the files. The toolbar counts them, and clicking the count scrolls back to the panel. The review form lists them too. Each shows the lines it was written on, read from its own commit with three lines around them, plus the short commit and the reason. Each offers Post on Original Commit, Copy text and Delete. Post on Original Commit sends that draft alone as a `COMMENT` review whose `commitOID` is the draft's head, and GitHub shows it as outdated. If GitHub refuses the commit, as after a force-push, the error shows on the draft and the draft stays. Submit refuses while any stale draft remains, or while a draft is still on another head (`PullRequestFilesLogic.draftBlocker`).

### Threads

Threads show at their places in the head on screen. While a newer head waits for Reload, GitHub's `line` already counts in that head, so the session keeps a snapshot of each thread's place from the last fetch on the shown head. A thread started since then shows only if it was started on the shown head, at its original line. Threads that are not outdated and have a line show inline through `ReviewModel.threadContent`, which draws `PullRequestThreadView` in its compact form. The row reads the thread from the live detail, so a reply or a resolution shows without rebuilding the row. Resolved threads start collapsed, and Hide resolved drops them. A thread header in the Overview opens Files at that thread: `PullRequestFilesFocus` carries the thread ID, and `ReviewModel.reveal(threadID:in:)` scrolls to it and highlights it briefly. Revealing a hidden resolved thread turns Hide resolved off first.

### Diff-only drafts

GitHub refuses a review comment on a line outside the diff's hunks with "Line could not be resolved". `ReviewModel.commentsStayInDiff` is on for a pull request, so a line shown only by expanding context takes no draft: it shows no `+` on hover, a click on it does nothing, and a drag stops at it. GitHub also refuses a comment whose lines span two hunks, so a drag or shift-click stops at a hunk header or an expander.

### Submitting

"Submit review…" opens a form with a summary and a choice of Comment, Approve or Request changes. The form disables the last two when the viewer can't review, as on their own pull request, and says why. Comment and Request changes need a summary or at least one draft. A draft becomes a `DraftThread` whose `line` is its last line, with `startLine` set only for a multi-line draft. An open editor's text goes with its draft, and Submit first saves every open editor into its draft. An editor emptied over a saved draft refuses Submit, and so does Send to agent. Success marks the drafts delivered. The Files segment counts the unsent drafts (`Files · 2`), and the draft editor's button reads "Add to review".

### Control ids

`pr-files`, `pr-files-state` (`loading`, `loaded`, `no-clone` or `failed`, with the failure as its label), `pr-files-summary`, `pr-files-retry`, `pr-files-open-on-github`, `pr-hide-resolved-toggle`, `pr-new-commits-reload`, `pr-show-files` (the Overview's changed-files row), and `pr-submit-review-button`. The form registers `pr-review-form`, `pr-review-summary-field`, `pr-review-event` (labels `comment`, `approve` and `request-changes`, value `selected` on the chosen one), `pr-review-submit-confirm` (value is why submit is blocked) and `pr-review-error`. Stale drafts register `pr-stale-drafts`, the toolbar's count `pr-stale-drafts-reveal` (value is the count), and each row `pr-stale-draft`, `pr-stale-draft-post` (value `posting` while it sends), `pr-stale-draft-copy`, `pr-stale-draft-delete` and `pr-stale-draft-error`. A Reload that couldn't move the drafts sets `pr-new-commits-error`. The Overview's truncation link is `pr-timeline-truncated`. The diff's own ids (`review-diff-gutter`, `review-expand-*`, `review-comment-*`) work unchanged.
