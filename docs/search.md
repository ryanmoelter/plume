# Search across conversations

The sidebar's search field (⇧⌘F, Edit ▸ Find ▸ Search All Conversations…) finds text in every Claude agent tab's conversation, archived tasks included. A non-empty query replaces the task list with results grouped by task. Esc or the clear button restores the list.

## Scope

- Every `.agent` tab whose provider is Claude Code and that has a transcript (`sessionJSONLPath` or `agentSessionID`). Codex tabs are not indexed.
- The prose ⌘F in a chat searches, as `ChatBlockProse` names it for both: user and assistant markdown, slash-command lines, messages from other agents and side sessions, and messages this agent sent. Tool calls, thinking, notices and other injected content are left out.
- A `<details>` block contributes its summary only.
- Two gaps remain between the index and ⌘F. A reference chip shows a live title in place of its link text, so a raw key such as `PLUME-142` can find a message here that the chat's find bar cannot match. A collapsed message from another agent hides its tail from ⌘F, so a hit there lands on another match.

Live tasks come first, then an "Archived" section. Each task shows at most 3 hits, newest first, and a "N more matches" row that opens the newest hit.

## The index

`Plume/Search/` owns the index, a SQLite FTS5 database at `AppPaths.searchIndexFile` (`search-index/index.sqlite` under Application Support, so a debug build has its own).

- `ConversationSearchDatabase` holds the connection. Tables: `files` (one fingerprint per tab: path, size, mtime, inode), `entries` (one row per message), and `entries_fts`, an external-content FTS5 table kept in step by triggers. The tokenizer is `trigram remove_diacritics 1`, so a query matches any substring, case-insensitively and ignoring accents. Queries shorter than 3 characters match nothing; the sidebar says so.
- The query is quoted as one FTS5 phrase, so operators like `AND` or `*` are plain text.
- `PRAGMA user_version` holds `schemaVersion`. A mismatch drops and recreates the tables inside the open connection, and the next refresh refills them from the transcripts. Bump `schemaVersion` whenever the schema or the indexed text changes.
- Only a corrupt file (`SQLITE_CORRUPT` or `SQLITE_NOTADB`) is deleted and rebuilt. The connection waits up to 5 seconds for a lock, so a second instance of the same build can share the index. Any other failure to open leaves the files alone: search is unavailable, and the index tries to open again after 30 seconds.
- `ConversationSearchIndex` is an actor around the database. `ConversationSearchIndexer.refresh` reads and parses transcripts outside the actor, so a search runs while indexing is in progress.
- `ConversationSearchService.shared` owns the index and its refreshes for the whole app. Each main window holds its own `ConversationSearchModel`: query, results, selection, focus and navigation. ⇧⌘F focuses the key window's field, and a refresh re-runs every window's search.

## Refresh

A refresh compares each tab's transcript fingerprint with the stored one and re-reads only the transcripts that changed. It removes rows for tabs that no longer exist. A tab with no transcript content gets a missing record, a `files` row with an empty path, so it never counts as unindexed. It runs:

- 3 seconds after launch, at utility priority.
- 300 ms after the field takes focus.

Live tabs are indexed before archived ones, which run at background priority. While the first build runs, the sidebar shows "Indexing… n of m". `Log.search` logs each pass's time and counts.

A transcript path is resolved in order: the tab's stored path, the path the index last used, the path derived from the working directory and session ID, then `SessionJSONLReader.locateTranscript`. That last step scans every project directory, so a tab with a missing record skips it for an hour (`missingRescanInterval`) and checks only the cheap paths.

## Landing on a hit

`ConversationSearchLanding.open` selects the task and tab, unarchiving the task first if needed, then opens the tab's find bar with `ChatFindModel.open(query:focusingMessageID:)`. A chat that is not mounted yet keeps the landing pending until its transcript loads, then places the current match inside the hit's message. The landing stays pending until a match lands in that message, or a search over the transcript the mounted list pushed misses it; a transcript kept from before the tab was hidden does not count. A landing search in flight is never restarted by a streaming rebuild. Typing in the find bar, or closing it, drops the pending landing. A terminal-transport tab is only selected; it has no find bar.

## Keys and control-server IDs

↑ and ↓ move the selection through the result rows, Return opens it, Esc clears the query.

| plumeID | What |
|---|---|
| `sidebar-search-field` | The field; `setValue` sets the query |
| `sidebar-search-status` | "Indexing…", "No results" or the too-short notice |
| `sidebar-search-group-header` | A task header; value `live` or `archived` |
| `sidebar-search-result-row` | A hit; value is the message ID, plus `; selected` |
| `sidebar-search-more-row` | The "N more matches" row |
| `search-conversations-invoke` | The menu command |

## Measured

On a corpus of 312 transcripts (778 MB), a debug build indexed 290 tabs in 18 s, and a refresh with nothing changed took 0.6 s. The database was 12.5 MB. Queries took under 60 ms, the slowest being a common word ("the", 241 tasks).
