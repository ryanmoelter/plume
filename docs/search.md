# Search across conversations

The sidebar's search field (⇧⌘F, Edit ▸ Find ▸ Search All Conversations…) finds text in Claude conversations and available headless Codex and Antigravity history, archived tasks included. A query of 3 or more characters replaces the task list with results grouped by task, and hides the Home and Reviews rows. A shorter query leaves the sidebar as it is. Esc or the clear button restores both.

## Scope

- Every `.agent` tab whose provider is Claude Code and that has a transcript (`sessionJSONLPath` or `agentSessionID`). Headless Codex and Antigravity tabs contribute their live root conversation or its saved snapshot. Search never starts a session to fetch missing history.
- The prose ⌘F in a chat searches, as `ChatBlockProse` names it for both: user and assistant markdown, slash-command lines, messages from other agents and side sessions, and messages this agent sent. Tool calls, thinking, notices and other injected content are left out.
- A `<details>` block contributes its summary only.
- Task titles and tab titles, as the sidebar shows them, for every tab of every task: terminals, Codex and Antigravity tabs without available history and agent tabs with no conversation yet included (`ConversationSearchTab.indexesMessages` is false for those). They are matched in memory against the tabs snapshotted for each search, with the same case- and diacritic-insensitive substring rule, so the index never holds them and a rename is found by the next search. A database that can't be opened or searched still shows title matches.
- Two gaps remain between the index and ⌘F. A reference chip shows a live title in place of its link text, so a raw key such as `PLUME-142` can find a message here that the chat's find bar cannot match. A collapsed message from another agent hides its tail from ⌘F, so a hit there lands on another match.

Live tasks come first, then an "Archived" section. Within each, tasks with a title match lead, most recently opened first, then the rest by their newest matching message. Each task's header shows its icon and status badge, as its sidebar row does, and highlights a match in the task's title. A title match is the group's first row: each tab whose title matches, highlighted, or the task's first tab when only the task's title matches. A task whose title matches shows even when no message does. Opening a title row selects its tab with no find bar, and closes a find bar a preview opened there. On a chat, Return still puts the keyboard in the composer; any other tab takes the keyboard as it does when selected. Each task shows at most 3 hits, newest first, and a "N more matches" row that opens the newest hit. A hit's time reads as the chat's message timestamps do (`ChatTimestampFormat`). A selected archived hit adds a "Return to unarchive and open" line under its time. "No results for ‘query’" shows only once the current query's own search has finished; until then the previous results stay. Opening an archived hit moves its task to the end of the live results at once, and the next search puts it in order.

Entering and leaving search swaps the task list, Home and Reviews for the results: the outgoing rows fade out before the incoming ones fade in (`AnyTransition.sidebarSearchSwap`), so the two never overlap.

## The index

`Plume/Search/` owns the index, a SQLite FTS5 database at `AppPaths.searchIndexFile` (`search-index/index.sqlite` under Application Support, so a debug build has its own).

- `ConversationSearchDatabase` holds the connection. Tables: `files` (one fingerprint per tab: path, size, mtime, inode), `entries` (one row per message), and `entries_fts`, an external-content FTS5 table kept in step by triggers. The tokenizer is `trigram remove_diacritics 1`, so a query matches any substring, case-insensitively and ignoring accents. Queries shorter than 3 characters match nothing, so the sidebar does not search them.
- The query is quoted as one FTS5 phrase, so operators like `AND` or `*` are plain text.
- `PRAGMA user_version` holds `schemaVersion`. A mismatch drops and recreates the tables inside the open connection, and the next refresh refills them from the transcripts. Bump `schemaVersion` whenever the schema or the indexed text changes.
- Only a corrupt file (`SQLITE_CORRUPT` or `SQLITE_NOTADB`) is deleted and rebuilt. The connection waits up to 5 seconds for a lock, so a second instance of the same build can share the index. Any other failure to open leaves the files alone: search is unavailable, and the index tries to open again after 30 seconds.
- An I/O error or a corrupt file met while the index is open closes the connection, and the next call opens it again. A corrupt file is deleted first. A full refresh then refills the index, at most once every 30 seconds. A store that fails isn't counted as indexed, and the next refresh tries that tab again.
- `ConversationSearchIndex` is an actor around the database. `ConversationSearchIndexer.refresh` reads and parses transcripts outside the actor, so a search runs while indexing is in progress.
- `ConversationSearchService.shared` owns the index and its refreshes for the whole app. Each main window holds its own `ConversationSearchModel`: query, results, selection, focus and navigation. ⇧⌘F focuses the key window's field, and a refresh re-runs every window's search.

## Refresh

A refresh compares each tab's transcript fingerprint with the stored one and re-reads only the transcripts that changed. It removes rows for tabs that no longer exist. A tab with no transcript content gets a missing record, a `files` row with an empty path, so it never counts as unindexed. It runs:

- 3 seconds after launch, at utility priority.
- 300 ms after the field takes focus.

Live tabs are indexed before archived ones, which run at background priority. While the first build runs, the sidebar shows "Indexing… n of m". `Log.search` logs each pass's time and counts.

While search is open, changes to Codex or Antigravity items also trigger a coalesced refresh of the affected tabs. The index ties each Codex hit to its thread and turn-qualified message ID, and each Antigravity hit to its session (`antigravity/<sessionID>`) and entry message ID. A refresh removes entries for unavailable snapshots. Codex search reads the same bounded history as Home’s unread reply previews; Antigravity search reads live `AntigravityItemStore` snapshots first and falls back to `AntigravityHistoryCache`.

A Claude transcript path is resolved in order: the tab's stored path, the path the index last used, the path derived from the working directory and session ID, then `SessionJSONLReader.locateTranscript`. That last step scans every project directory, so a tab with a missing record skips it for an hour (`missingRescanInterval`) and checks only the cheap paths.

## Landing on a hit

`ConversationSearchLanding.open` selects the task and tab, unarchiving the task first if needed, then opens the tab's find bar with `ChatFindModel.open(query:focusingMessageID:takesFocus:)`. The find bar never takes the keyboard from a landing. A chat that is not mounted yet keeps the landing pending until its transcript loads, then places the current match inside the hit's message. The landing stays pending until a match lands in that message, or a search over the transcript the mounted list pushed misses it; a transcript kept from before the tab was hidden does not count. A landing search in flight is never restarted by a streaming rebuild. Typing in the find bar, or closing it, drops the pending landing. A terminal-transport tab is only selected; it has no find bar.

## Keys and focus

- ↑ and ↓ move the selection through the result rows and preview it: the hit's task and tab come up with the find bar on the message, and the keyboard stays in the field. The preview waits for the arrows to pause for 120 ms (`ConversationSearchModel.previewDelay`), so holding ↓ switches tasks once. An archived hit is not previewed, because opening it unarchives its task; the current task stays as it is.
- A find bar a preview opened closes again, without moving the keyboard, when the query changes, a search finds nothing, or the search is cleared (`ConversationSearchModel.previewFindBars`). A bar Return or a click opened stays, and so does one the user had open before the preview, or whose query the user has since changed.
- Return opens the selected hit, and a click opens the clicked one. Either puts the keyboard in the tab's composer.
- Esc in the field clears the query.
- Clearing the query after a preview, by Esc or the clear button, puts back the task and tab selected before the first preview (`ConversationSearchModel.origin`). Opening a hit, typing in or sending from a composer, or the user moving to a tab no preview chose, drops it, and a task that no longer exists leaves the selection where it is.

A preview switches tasks under the focused field, so the panes must not claim the keyboard. The field conforms to `PaneFocusHolding`, and `claimsPaneFocus` skips its claim while the field is first responder and `holdsFieldFocus` is set. An open clears it, so the opened tab's composer claims the keyboard as usual.

After Return, Esc in that tab's composer puts the keyboard back in the field, with the query, results and selection unchanged. The composer's autocomplete still takes Esc first, and while Return's Esc is armed it comes ahead of interrupting a turn. In the find bar, Esc still closes the bar into the composer, and the next Esc goes back to the search. `ConversationSearchModel.returnTabID` holds the armed tab, per window and in memory. It is disarmed by any of these:

- Esc using it.
- Typing in or sending from that composer.
- Another task or tab taking focus. Home does not count.
- A click on a result.
- Clearing the search.

## Control-server IDs

| plumeID | What |
|---|---|
| `sidebar-search-field` | The field; `setValue` sets the query. Its label is `returns on escape` while Esc in a composer is armed |
| `sidebar-search-status` | "Indexing…" or "No results for ‘query’" |
| `sidebar-search-group-header` | A task header; value `live` or `archived` |
| `sidebar-search-result-row` | A hit; value is the message ID, or `title` for a title match, plus `; selected` |
| `sidebar-search-more-row` | The "N more matches" row |
| `search-conversations-invoke` | The menu command |

## Measured

On a corpus of 312 transcripts (778 MB), a debug build indexed 290 tabs in 18 s, and a refresh with nothing changed took 0.6 s. The database was 12.5 MB. Queries took under 60 ms, the slowest being a common word ("the", 241 tasks).
