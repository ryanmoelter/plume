# Linear sync

Plume keeps a local copy of each connected Linear workspace and reads from it. Rows, the info pane and composer mentions ask `LinearStore`, which answers from the cache. Rows and the info pane never fetch. A mention query may also send a remote search, because the cache holds only recent issues (see [Mention search](#mention-search)).

Real-time push is not available to a desktop client. Linear pushes only through webhooks, which need a public HTTPS endpoint and a workspace admin. A webhook relay could feed the same cache later; nothing here assumes polling is the only source.

## Pieces

- **`LinearSyncCache`** (`Plume/Linear/LinearSyncCache.swift`) is a pure value per workspace. It holds issues, workflow states and users, each keyed by Linear id, plus an `updatedAt` cursor and an alias table for issues that moved teams. All merge, cursor and prune rules live here and are unit-tested.
- **`LinearCacheDisk`** is an actor that reads and writes the files off the main thread. Files live in `AppPaths.applicationSupport/linear/`: `catalog-<orgID>.json` (teams and their states) and `issues-<orgID>.json` (the sync cache). Debug and worktree builds get their own directory through `AppPaths`.
- **`LinearStore`** owns the caches, runs the syncs and lookups, and publishes per-identifier state to views.

## The delta sync

Every 45 seconds while Plume is frontmost, and when it comes to the front (at most every 15 seconds), each workspace runs one query:

```
issues(orderBy: updatedAt, includeArchived: true, filter: { updatedAt: { gte: <cursor - 30s> } })
```

Pages are 100 issues, newest first, up to 5 pages per sync. The cache merges each issue by id. A snapshot older than the one held is ignored, so the same row seen twice is harmless. The cursor becomes the newest `updatedAt` seen. Afterwards the store republishes every wanted identifier from the cache.

- **Clock edge.** The query starts 30 seconds before the cursor, with `gte`. A write that commits late with an earlier timestamp still falls inside the next window, and dedupe by id makes the overlap free. The cursor comes from server timestamps, never the local clock, except for the first sync's lower bound.
- **First sync.** It backfills issues updated in the last 14 days, capped by the page limit. Issues the user's tasks reference but the backfill missed are looked up by identifier (below). The cache never tries to hold the whole workspace.
- **Overflow.** If the page cap stops a delta early, the issues held but not covered may have missed an update. The cache drops them and keeps only what the delta fetched. Wanted identifiers that were dropped are looked up again.
- **Deletion and archival.** Archived issues stay in the cache and display as before. A trashed issue (`trashed: true`, Linear's delete) is removed. A permanent deletion never appears in any delta, so the store re-verifies wanted cached issues by identifier once they are older than `verifyInterval` (30 minutes). A lookup that finds nothing removes the issue.
- **Renames.** States and users are separate tables. A renamed state reaches every issue in it once the catalog or any issue payload carries the new name.
- **State order.** A workflow state carries Linear's `position`, which the info pane uses to sort issues within a state type. It also drives the started-state progress glyph (`LinearStartedProgress`) on every surface. A catalog saved before it existed has states with no position, so the store refetches it as soon as it loads. The issue cache takes the positions from that refetch.

## Lookups by identifier

A wanted identifier is looked up in batches of 50 only when one of these holds:

- the cache lacks it and its last answer has expired;
- a sync just dropped it;
- it is cached but unverified for `verifyInterval`;
- an agent wrote to it (an early refetch).

A lookup goes only to the workspaces whose catalog has the identifier's team key. Its answer merges into the cache, and the requested identifier is kept as an alias when the issue has moved.

## Mention search

An `@` mention in the composer reads the cache first. `LinearStore.mentionCandidates(matching:limit:)` ranks every cached issue, plus this session's search hits, with no request. It copies the caches on the main actor and ranks them off it. The composer's controller then calls `searchIssues(_:)`, after its own debounce, to find what the cache lacks:

```
searchIssues(term: <term>, first: 20, includeArchived: false, filter: { team: { key: { in: [<keys>] } } })
```

- **Team scope.** If the query has more than one word and its first word is a team key, or two or more letters starting one, that word becomes the team filter and the rest becomes the term. `dro layout` searches DROID for "layout". Each workspace gets only the keys its catalog has. A workspace with none of them searches the whole query as the term, with no filter. Without a team word, every workspace is searched with no filter.
- **A bare `@`.** An empty query sends no search. It lists only open issues assigned to the API key's user, newest first. The catalog records that user as `viewerID`, from the `viewer { id }` its teams query asks for. A workspace whose catalog predates that field lists nothing until the catalog refreshes.
- **Exact identifiers.** A query that is a whole identifier (`DROID-123`) sends no search. If no cache holds it, the store looks it up by identifier in the workspaces that own its team key.
- **Merging.** Hits merge into the cache through `upsert`, like any lookup, and the store then saves the cache if the merge changed it. A search waits for the workspace's disk cache to load before it merges, so a save never replaces the cache on disk with only the hits. A hit is current as of the moment it arrives, so the cursor rule still holds: the cache stays current as of its cursor, and the next delta catches any later change. A newer snapshot already held wins. A save prunes any hit untouched for longer than the retention period, which is most of what a search finds. For this reason the store also keeps up to 500 hits per workspace in memory for the session, and mentions read from both.

Search rules:

- A search skips any workspace that has a blocker (unauthorized or rate-limited), is low on budget, or has searches paused.
- The term must be at least 2 characters.
- The store remembers each search per workspace for 60 seconds and does not send it again in that time. A failed search is forgotten, so it can be retried.
- Each workspace has at most one search in flight. A search that arrives while one is in flight waits, and only the newest waiting search runs after it. `searchIssues(_:)` returns only once the search that carries its query has finished, so a caller that waited reads the hits right after.
- A key change or removal drops the answer of any search in flight, through the same generation check as other requests. It also clears the hits held in memory.
- A search failure never pauses the workspace or marks it failed, because Linear limits search apart from the general budget. A rate-limit response pauses only searches, until the reset Linear names. An auth failure stops the workspace, like any other request. Any other search failure is dropped.

Linear limits `searchIssues` to 30 requests per minute, apart from the general budget. The caller's debounce and the 60-second memory keep a typing user well under that.

## Issues browser

Issues reads the selected workspace directly. Current Cycle asks for issues whose cycle is active across the workspace’s teams. Assigned to Me asks for the API key owner’s issues, including completed work outside the cache’s retention window. Both lists exclude archived and trashed issues. Plume requests 100 issues per page, newest update first, and deduplicates by issue ID. A first visit shows each page as it arrives and stops after 3 pages (`IssuesState.pagesPerLoad`). Load More, at the end of the list, reads up to 3 more. A refresh keeps the old rows until it finishes, then shows the newest 3 pages. Sorting covers the loaded rows only.

Reading an issue updates its row in the list. It restarts a list request in progress only when the read adds the issue to the list or removes it. A saved change always restarts one, because the request may have read the issue before the change.

An issue tab loads the full description, labels, attachments, comments, change history, and the owning team’s workflow states, members, projects, and current and future cycles. The activity timeline combines issue creation, changes and comments by date. Plume reads both directions of issue relations and deduplicates related issues by ID. Each connection has its own cursor. Further requests skip connections that have returned their final page.

Plume uses the team’s [estimate settings](https://linear.app/docs/issue-property#estimates), following the parent if the team inherits them. T-shirt sizes map to Fibonacci points. Zero and the two extended values appear only when the team enables them. Clearing an estimate sends null. A team with estimates disabled offers no estimate choices.

The label menu combines team and workspace labels by ID. It includes child labels with their group names and excludes groups themselves. Plume sends only the ID to add or remove, so a concurrent change to another label survives. Due dates use Linear’s calendar day (`YYYY-MM-DD`) without a time zone. The returned cycle’s `isActive` determines Current Cycle membership, including when Linear assigns a cycle automatically.

Plume sends each change by issue ID to the selected workspace. It merges detail and update responses into the sync cache and shows new comments after Linear accepts them. The cache stores the description summary only. Comments and full descriptions stay in memory.

A write can succeed even though its reply never arrives, so Plume reads the issue again after a failed write too. Each comment carries an ID that Plume generates. Posting the same text again after a failure reuses the ID, so Linear can't store the comment twice. Changed text gets a new ID, because Linear would keep the old text under the old one. Linear documents no error code for an ID already in use. When Linear refuses a comment, Plume looks the ID up and treats a match as success.

`DraftStore` keeps an unsent comment, with the ID of its last attempt, per workspace, Linear user and issue. The draft outlives the issue's tab, its window and the app. Removing the account or connecting a different Linear user deletes it. Replacing the key of the same user keeps drafts and reloads the list and open issues. An account saved without a viewer ID gains one with its next key, and Plume then deletes its drafts, because it can't tell whether the user is the same.

Read access is enough to browse. To edit properties or post a comment, use a key that permits the operation on that team. An HTTP 403 on a write leaves sync and reads available.

### Offline scenarios

Enable Issues in Settings ▸ Labs or pass the Debug override below. Open Issues in the sidebar.

```sh
open -g -n --env PLUME_LABS_ISSUES=1 --env PLUME_ISSUES_FIXTURE=standard /path/to/Plume.app
```

The fixture replaces the browser’s client only. Other Linear features still use their configured accounts. The sample workspace starts fresh at launch. Changes persist across reads within that run.

- `standard` includes APP-123 with a timeline, related issues, a project, comments, labels and a link, an unassigned issue, another team member’s issue, a completed issue, and assigned work outside the cycle.
- `long-list` adds 40 issues with distinct update times so you can check sorting and scrolling.
- `standard` uses extended T-shirt sizes and allows zero. `fibonacci` uses five numeric values. `no-estimates` disables estimates. APP-123 starts in Cycle 24. Move it to Cycle 25 to see it leave Current Cycle.
- `assigned-history` adds 450 completed issues to Assigned to Me, enough for Load More.
- `empty` returns no issues. `error` fails the list request. `read-only` rejects writes.
- `PLUME_ISSUES_FAIL` takes a comma-separated list of operations to fail: `list`, `detail`, `update` or `comment`. `update-reply` and `comment-reply` save the change, then lose the reply. `PLUME_ISSUES_DELAY_MS=500` delays each operation.
- `PLUME_ISSUES_REMOTE_COMMENT="Please review"` adds another member’s comment after the first detail read. Refresh to see it.

Add scenarios to `LinearBrowserFixture.init` and cover them in `LinearBrowserFixtureTests`. The fixture uses Linear’s “Entity not found: Issue” message. Other refusals use local approximations.

The fixture's issues don't exist in Linear, so a `linear.app` link that `ChatLinkOpener` would send to the browser is logged instead ("Not opening a fixture's Linear link").

## Opening an issue link

Each project picks where its Linear issue links open (Settings ▸ Projects ▸ "Open Linear issues in"): Plume or Linear. The choice is `ProjectSettings.linearIssueDestination`, and nil means the user made none. The picker is `linear-issue-destination-picker`, with the value `plume`, `linear` or `auto`, and it shows only while the Issues lab is on.

- With no choice, the destination is Plume while the lab is on. With the lab off it is always Linear, and the stored choice stays for when the lab is on again. `LinearIssueRouting.effectiveDestination` holds the rule.
- `ChatLinkOpener.open` routes every issue link, from chat text, reference chips, info pane issue rows, issue tabs and pull request threads. The folder of the chat or tab that was clicked picks the project. Holding ⌘ always opens Linear.
- An issue row's menu offers "Open in Linear" whatever the setting. While the lab is on, it also offers "Open in Plume" for an issue Plume can show, and "Always Open Issues In…", which opens Settings ▸ Projects. An issue chip's context menu has the same items.
- An issue opens in Plume only when its workspace is connected, the cache holds it (`LinearStore.issueTabTarget`), and a task is on screen. Otherwise it opens in Linear.
- A link with a fragment, such as `#comment-…`, opens in Linear, which scrolls to the comment. An issue tab can't. Links to projects, documents and views also open in Linear.
- `IssueTabOpening` finds the task on screen the way `PullRequestOpening` does (`docs/review.md`). `TaskStore.openIssueTab` selects the issue's tab if one exists, and creates one otherwise.

## Budget and failures

- A workspace with under a tenth of its rate limit left skips syncs until the reset.
- A rate-limit response pauses all requests until the reset Linear names. An auth failure stops the workspace until its key changes.
- Any other sync failure backs off exponentially, from 30 seconds up to 15 minutes. Wanted issues from that workspace show as stale meanwhile.

## Retention

Each save prunes issues untouched for 30 days that no current view wants, and users no issue references. A cache file from another `formatVersion` is discarded, and the next sync backfills from scratch.
