# The Antigravity ACP protocol

How Plume talks to `agy acp`. Sibling of `docs/headless-protocol.md` (Claude Code stream-json) and `docs/codex-protocol.md` (Codex app-server).

> Status: built against the ACP v1 specification and verified end-to-end against Plume's stateful `#if DEBUG` fake ACP backend. Specific CLI error strings will be refined once verified against a live `agy` binary.

## Transport

`agy acp` speaks newline-delimited JSON-RPC 2.0 over stdin/stdout via `AgentProcess`. `ACPCommand.arguments(autoCompactOverride:additionalDirectories:)` builds `["agy", "acp"]` (appending repeatable `--add-dir <path>` flags for each non-empty linked folder), and `AgentProcess` wraps it in a login shell so `agy` resolves on `PATH` even when Plume launches from Finder. `ACPCommand.environment(taskID:tabID:autoCompactOverride:)` injects Plume's tab/task/socket environment variables, and when Settings ▸ Agents ▸ Antigravity (Beta) ▸ Auto-compact limit holds a valid override, sets `AGY_CLI_AUTO_COMPACT_OVERRIDE` for new sessions:

- Percentage (`<unsigned-decimal>%`): `0 < pct <= 100` (e.g. `80%`, `75.5%`, `100%`).
- Shorthand (`<unsigned-decimal>K`/`k` or `M`/`m`): decimal multipliers (`K` = `1_000`, `M` = `1_000_000`), floored integer in `1...4_294_967_295` (`UInt32.max`) (e.g. `300K`, `0.5M`, `1.25m`).
- Raw unsigned base-10 integer: in `1...4_294_967_295` (e.g. `700000`).

Blank or invalid values are omitted so Plume leaves `agy`'s default (or any inherited process environment variable) untouched.

Envelope handling lives in `ACPRPC` and `ACPClient` (`Plume/Agent/Antigravity/`):

- Outgoing messages always include `"jsonrpc": "2.0"`.
- Incoming decoding (`ACPRPC.decode(line:)`) is forgiving: it accepts lines with or without `"jsonrpc"`, routing by JSON-RPC shape (`method` + `id` -> server request, `method` alone -> notification, `id` + `error` -> failure, `id` + `result` -> response).
- Request IDs may be integers or strings (`ACPRPC.RequestID`). Plume mints integers; `stableKey` distinguishes numeric `5` from string `"5"`.
- `ACPClient` drains stdout and exit events through one sequential FIFO queue (`OrderedACPEvents`) onto `@MainActor` so wire order never reorders across actor hops.
- Every server request must receive a reply so a turn never stalls. If `onServerRequest` is unset or returns `false`, `ACPClient` automatically replies with JSON-RPC `-32601` (`Method not found`).

## Handshake

`AntigravitySession` runs the handshake sequentially on startup:

1. `initialize` — sends `protocolVersion: 1`, `clientCapabilities: {elicitation: {form: {}}}`, and `clientInfo: {name: "plume", title, version}`. Parses `agentCapabilities` (`loadSession`, `sessionCapabilities.list`, `sessionCapabilities.resume`, `sessionCapabilities.additionalDirectories`, `promptCapabilities.image`, plus snake_case `session_capabilities` fallback).
2. Session open or restore:
   - When resuming an existing `sessionID` and `loadSession` is advertised: snapshots and clears `AntigravityItemStore` (`beginReplay`), calls `session/load` (`{sessionId, cwd, mcpServers: [], additionalDirectories?}`), replays streamed `user_message_chunk` / `agent_message_chunk` updates, then commits (`commitReplay`) and finishes the replayed turn. On any error or disconnect it drops the partial replay and keeps the previous history (`restoreReplay`).
   - Else when resuming and `sessionCapabilities.resume` is advertised: calls `session/resume`.
   - With no `resumeSessionID`: calls `session/new` with `{cwd, mcpServers: [], additionalDirectories?}` and `_meta.antigravity.systemPrompt.append` populated from `ACPCommand.systemPromptAppend()` when Plume's bundled formatting rule exists.
   - If `session/load` or `session/resume` fails, or the agent supports neither, Plume never replaces a conversation that has had a turn. The chat keeps its history, session ID and queued messages and shows the start failure, on a cold launch, a Reconnect and a restart alike (`keepsConversation`). Reconnect tries the same conversation again.
   - A conversation Plume opened and has sent nothing to may never have been saved by the agent, so a server error there falls back to `session/new` and the queued messages go to the new conversation. `TaskTab.unusedAgentSessionID` names such a conversation and persists across a relaunch. The first prompt clears it, and so does a reload that brings back messages, since the conversation may have continued in the `agy` CLI. A successful `session/resume` clears it too, because it sends no history to judge by. A reload that comes back empty leaves the conversation unused. A conversation from the resume picker is never unused. `discardReplayAndClear` drops the old one's cache only once `session/new` succeeds and the session is still running. The replacement takes the settings any new chat launches with (`ConversationSettings`), the default effort included.
   - When the agent refuses the reload, the failure also offers Start New Chat beside Reconnect (`ChatStartFailure.offersNewChat`). It closes the dead session, drops the history and puts the messages Antigravity never answered back in the composer, queued ones included. When that deletes history Plume can still show, `StartNewChatConfirmation` asks first (`TaskStore.newChatDeletesHistory`).
   - A replay can lack a message Antigravity never answered. `AntigravityReplayMatch` finds those, reading the saved copy first on a cold launch, and `TaskStore.returnToComposer` puts them back in the composer. A message counts as held only when the replay has exactly what was sent, images included, after everything answered before it. The replay may join several messages into one. Any doubt returns the message, since nothing in the composer sends by itself.
   - A sign-in or connection problem offers only Reconnect, since a new chat would fail the same way. `-32002` is always a missing conversation (`ACPRPC.ErrorCode`). `-32000` is a missing sign-in unless the wording names a lost conversation. Any other code goes by the wording: a JSON error's message and codes, without paths and quoted names. Which codes the real `agy` sends here is unverified.
   - `additionalDirectories` is included on `session/new`, `session/load`, and `session/resume` only when `agentCapabilities.supportsAdditionalDirectories` is `true` and the normalized list (excluding `cwd`) is non-empty.
3. Configuration hydration — parses `configOptions` (falling back to legacy `modes` / `models`), applies any launch-requested model, mode, or effort, marks `isReady = true`, and flushes queued messages.

## Linked folders (`--add-dir` & restart-when-idle)

`AgentProviderKind.antigravity.supportsAdditionalDirectories` is `true`, so Antigravity chats share Plume's linked-folder UI (`EmptyStateFolders`, info pane `FoldersSection`, and `/add-dir`).

- **Launch & session open**: `AgentLauncher.launchAntigravityHeadless` normalizes `tab.additionalDirectories` (excluding `workingDirectory`) and passes them to `AntigravitySession.start(...)`, which records `launchAdditionalDirectories`, forwards them as repeatable `--add-dir <path>` flags via `ACPClient.start(...)` -> `ACPCommand.arguments(...)`, and sends `"additionalDirectories": [...]` in `session/new` / `session/load` / `session/resume` when `agentCapabilities.supportsAdditionalDirectories` is advertised.
- **Mid-session edits**: ACP has no mid-session RPC or config option to mutate linked folders, so `AdditionalDirectoryStore` uses the same restart-when-idle flow as Claude Code's `HeadlessSession`. When `AdditionalDirectories.needsRestart(launched:stored:launchDirectory:)` is `true`, `AntigravitySession.restartWhenIdle(_:)` fires immediately if idle, or defers while `restartBlockers` is non-empty (in-flight handshake/turn, working subagents, or running background tasks) and retries on turn end or when blockers clear. Reverting to the launched folder set calls `cancelPendingRestart()`. `AgentLauncher.restartHeadless` stops the running process via `stopForRestart()`, waits for exit, and resumes the same `sessionID` (`session/load` / `session/resume`) with the updated linked folders and any queued messages preserved. The new session inherits whether the queue is paused and whether it goes out as one turn (`inheritQueueState`), so Stop during a pending restart still holds the queue.
- **Rejected restart**: a restart follows the rules in Handshake. A used conversation is kept and shows the start failure; one with no turns yet, such as when a folder is added while a new chat is still connecting, may be replaced, and its first message still sends.

## Turns and streaming updates

A user turn is a `session/prompt` request carrying `{sessionId, prompt: [...]}` (text blocks plus base64 image blocks when `promptCapabilities.image` is true). While the request is in flight, the agent streams `session/update` notifications:

| `sessionUpdate` | Handling |
|---|---|
| `agent_message_chunk` | Appended to the active live assistant markdown/image item in `AntigravityItemStore` |
| `agent_thought_chunk` | Appended to the active live thinking item in `AntigravityItemStore` |
| `user_message_chunk` | Appended as a user message during `session/load` replay. A live turn gets no echo, so `AntigravitySession.sendTurn` records the message itself (`OutgoingTurn.transcriptBlocks`). Plume's session notes are recorded as their wire text, so both draw the same. Text is also forwarded to `AntigravityBackgroundTaskTracker.receiveMessageText(tabID:text:)` to retire completed background tasks and fired timers |
| `tool_call`, `tool_call_update` | Created/merged by `toolCallId` (status, title, name, kind, `diff` -> `FileDiff`, command input, `args` fallback for `rawInput`, text/image output). `invoke_subagent` maps to `ToolCall.name == "Agent"`, `run_workflow` maps to `ToolCall.name == "Workflow"` with `workflowLaunch`, `ExitPlanMode` / `exit_plan_mode` maps to `ToolCall.name == "ExitPlanMode"` (preserving `plan` / `planFilePath` and recording `Transcript.planFilePath`), and `ask_question` / `AskUserQuestion` maps to `ToolCall.name == "AskUserQuestion"`. Subagents and workflows are forwarded to `AntigravitySubagentStore.receiveToolCall(tabID:update:)`; backgrounded `run_command`, `schedule`, and `manage_task` frames are forwarded to `AntigravityBackgroundTaskTracker.receiveToolCall(tabID:update:)`. |
| `plan` | Rendered as an in-place `## Plan` checklist in `AntigravityItemStore` and, during live turns (not `session/load` replay), parsed into `AntigravitySession.turnProgress` (`CodexTurnProgress(acpEntries:)`) to drive the composer progress strip, sidebar row summary, and (when enabled) info pane Progress section. Cleared on turn end, new turn start, stop, or exit. |
| `available_commands_update` | Replaces `AntigravitySession.slashCommands` |
| `current_mode_update` | Updates `currentModePreset` and `permissionMode` |
| `config_option_update`, `config_options_update` | Re-applies `SessionConfiguration` |
| `session_info_update` | Updates tab title via `TitleStore` |
| `usage_update` | Updates `contextUsedTokens` (from `used` / `contextUsedTokens`, current context window occupancy), `contextWindow` (`size`), and `sessionCostUSD` |

When `session/prompt` resolves, `stopReason` drives state transitions:
- `end_turn` -> `.awaitingReply`, flushes next queued message.
- `cancelled` -> `.interrupted` (or immediately flushes a merged turn when triggered by `sendNow`).
- `error` -> `.error`, pauses queue.

`session/prompt`'s `usage` object (`inputTokens`, `outputTokens`, `totalTokens`) sums token consumption across every LLM call in the turn rather than reporting current context window occupancy, so `finishPrompt` leaves `contextUsedTokens` to `usage_update` and only reads `cost` (`sessionCostUSD`) from the prompt response.

## Permissions, Plan Approval & Interactive Questions

When a tool requires approval, the server sends a `session/request_permission` request containing `toolCall` and an ordered list of `options` (`allow_once`, `allow_always`, `reject_once`, `reject_always`).

- `AntigravitySession` joins `toolCall.toolCallId` against `AntigravityItemStore`'s cached tool snapshot for missing metadata, publishes a `PendingPermission`, and updates `StatusEngine` using `HeadlessSession.attentionStatus(for:)` priority (`.planApproval` > `.questionAsked` > `.permissionNeeded`).
- Answering sends `{outcome: {outcome: "selected", optionId}}`.
- Cancelling (or interrupting/stopping the session) sends `{outcome: {outcome: "cancelled"}}`.

### Plan Approval & Plan Artifacts

- `ExitPlanMode` / `exit_plan_mode` (or `kind: "switch_mode"` with inline plan markdown in `rawInput` or `content`) is surfaced as a `PendingPermission` with `toolName: "ExitPlanMode"`, `interactive: .plan(markdown:filePath:)`, and `decisions: []`.
- Antigravity `/plan` also writes plan markdown artifacts directly via `write_file` / `edit_file` (or `kind: "edit"`) into `<appDataDir>/brain/<conversation-id>/<plan_name>.md` (typically `~/.gemini/antigravity-cli/brain/<sessionID>/*.md`). `AntigravityItemStore` detects these tool calls and records `Transcript.planFilePath` (and `AntigravitySession` mirrors it to `latestPlanFilePath`) when the path is a `.md` file directly under `.../brain/<conversation-id>/` (excluding `scratch/`, `.system_generated/`, hidden files, and `walkthrough.md`) and either `ArtifactMetadata` has `RequestFeedback == true` or `UserFacing == true`, or (when metadata is absent, as on `edit_file` or stripped updates) the filename contains `plan` (case-insensitive) or matches the already-tracked `planFilePath`.
- When `AntigravitySession` opens or resumes a session and no `planFilePath` has been detected from tool calls, it runs an off-main-actor fallback scan of `<brainBaseDirectory>/<sessionID>/` (defaulting to `~/.gemini/antigravity-cli/brain`), ignoring directories, hidden files, non-`.md` files, and `walkthrough.md`, preferring filenames containing `plan` (case-insensitive) and breaking ties by most recent modification date, and publishes the result into `AntigravityItemStore` and `latestPlanFilePath` without overwriting any tool-detected path.
- `AntigravitySession` records `latestPlanMarkdown` and `latestPlanFilePath`, sets `supportsPlanApproval = true`, and `ChatTabView` displays the plan in the info pane, plan dock bar, and `PlanDocumentView` (even without a file on disk for inline proposals).
- `approvePlan(_:)` resolves with the first allowing option and transitions out of `plan` mode to the previous non-plan mode (defaulting to the first available non-plan mode). A mode the launch or the user asked for while connecting is the previous one, if the server advertises it. `approvePlan(_:feedback:)` also submits trimmed feedback as a follow-up user turn.
- Denying a plan resolves with the first rejecting option; if a non-empty rejection reason is supplied via `PlanResolution.denialMessage(reason:)`, the feedback is queued as a follow-up user turn (`"Revise the proposed plan with this feedback:\n\n<reason>"`).

### Interactive Questions (`elicitation/create`)

- Plume advertises `clientCapabilities.elicitation.form: {}` during `initialize`.
- Incoming `elicitation/create` requests are parsed by `ACPRPC.ElicitationForm` into `InteractiveToolPayload.AskedQuestion` items:
  - `qN` + optional companion `qN_other` properties are grouped and sorted numerically by `N`, followed by any non-`qN` properties sorted alphabetically.
  - `oneOf` -> single-select; `type: "array"` + `items.anyOf` -> multi-select; plain `type: "string"` (including standalone `qN_other` with no matching `qN`) -> free-form text.
  - Malformed or empty `requestedSchema` replies with JSON-RPC `-32602` (`"Invalid elicitation schema"`) so the server can fall back instead of stalling.
- Answering sends `{action: "accept", content: {...}}` with option titles mapped back to their `const` values and custom "Other" text placed in `<key>_other` when present.
- Declining sends `{action: "decline"}`; cancelling (on `interrupt()` / `stop()`) sends `{action: "cancel"}`.

## Config options & pre-launch catalog discovery

Model (`category: "model"`), mode (`category: "mode"`), and thought level (`category: "thought_level"`) are advertised in `configOptions` (or legacy `models` / `modes`) and mutated via `session/set_config_option` (`{sessionId, configId, value}`), whose response returns the refreshed `configOptions` array. If `session/set_config_option` fails for model or mode, `AntigravitySession` falls back to legacy `session/set_model` / `session/set_mode`.

- Static fallback lineup (`AgentModel.antigravitySelectable` / `AgentProviderKind.antigravity.efforts`):
  - Models: `gemini-4-neon` ("Gemini Neon"), `gemini-4-carbon` ("Gemini Carbon"), `gemini-helium` ("Gemini Helium"), `gemini-4-hydrogen` ("Gemini Hydrogen")
  - Thought levels: `low`, `medium`, `high`, `xhigh`
  - Modes, in the order `agy acp` 1.6.4 advertises them: `default` ("Default"), `accept-edits` ("Accept Edits"), `auto` ("Auto"), `plan` ("Plan"). A launch in a mode the server doesn't advertise keeps the server's current mode.
- Pre-launch discovery (`AntigravityCatalogStore`):
  - Before a tab launches a session, `ComposerSettings.refreshModels(installed:)` runs `AntigravityCatalogStore.shared.refresh(in:)` in parallel with Claude and Codex discovery.
  - `AntigravityCatalogStore` deduplicates concurrent probes per working directory (`pending[directory]`), spawns an ephemeral probe client (`ACPClient.makeProbeClient()`) with a 3-second timeout, runs `initialize` + `session/new` (`{cwd, mcpServers: []}`), parses `AntigravityCatalog(configuration:)`, and caches the result per directory while preserving any prior valid catalog on transient failures.
  - Once a live `AntigravitySession` hydrates or receives `config_option_update` / `config_options_update`, `AntigravitySession.applyConfiguration` updates `AntigravityCatalogStore` for both the tab and its working directory; `TaskStore.forgetTab(_:)` clears per-tab entries on close.

## Listing resumable sessions (`session/list`)

`ResumeSessionSheet` loads past Antigravity conversations through `AntigravityResumableSessions` (`Plume/Agent/Antigravity/AntigravityResumableSessions.swift`):

- Spawns a read-only `ACPClient` (`ACPClient.makeDefaultClient()`), runs `initialize`, and checks `capabilities.supportsList` (`agentCapabilities.sessionCapabilities.list` or `session_capabilities.list`). If unsupported, it returns `[]` cleanly.
- Resolves search directories via `ResumableSessions.searchDirectories(workingDirectory:worktreePaths:)` (the tab's directory first, then sibling git worktrees).
- Because ACP v1 `session/list` takes a single `cwd` string (`{cwd, cursor?}`), `AntigravityResumableSessions` issues `session/list` once per directory on the same initialized connection, following `nextCursor` (with repeated-cursor detection and a 50-page-per-directory cap).
- Decodes `{sessions: [{sessionId, cwd, title?, updatedAt?}], nextCursor?}` (`ACPRPC.SessionListResponse` / `ACPRPC.ListedSession`), parsing standard and fractional ISO8601 `updatedAt` timestamps (falling back to `.distantPast`).
- Deduplicates across directories/pages by `sessionId` (keeping the newest `updatedAt`), maps to `StoredSession` (`transcriptPath: ""`, `firstUserMessage: nil`), and sorts newest-first.
- Terminates the read-only client in `defer`, on task cancellation, and via `stop()` when `ResumeSessionSheet` disappears.

## Cancellation

Interrupting a running turn sends the `session/cancel` notification (`{sessionId}`), cancels any pending permission requests with `outcome: "cancelled"`, and waits for the in-flight `session/prompt` request to resolve with `stopReason: "cancelled"`.

## Offline History Caching (`AntigravityHistoryCache`)

`AntigravityHistoryCache` (`Plume/Agent/Antigravity/AntigravityHistoryCache.swift`) keeps a bounded local JSON snapshot of opened Antigravity conversations under `AppPaths.applicationSupport/antigravity-history/<tabID>.json` (with `isExcludedFromBackup = true` on the cache directory). All file I/O, JSON encoding/decoding, atomic replacement, and directory trimming run off the main actor inside the `AntigravityHistoryCache` actor.

- **Snapshot schema**: versioned JSON (`version: 1`) carrying `sessionID`, `updatedAt`, `order`, `entries` (all `Codable` `AntigravityItemStore.Entry` values normalized with `isLive = false`), and `planFilePath`. A user message's entry also carries `unanswered` until the turn that sent it ends; a later turn doesn't clear it. An error doesn't clear it, and neither does a `cancelled` turn that produced nothing. It holds the user's own text only when the message shows notes from other sessions too, and never repeats an image. `sentText` holds what Antigravity got, when the chat shows something else.
- **Bounds & debouncing**: writes debounce by 300 ms and retain the newest whole entries in order under per-file caps (`10_000` entries, `8 MB`) and directory caps (`100` files, `128 MB` total, evicting oldest cache files while ignoring non-UUID files). A snapshot over its file cap first gives up image data, then its oldest entries. Image data goes back where it fits, unanswered messages first and then the newest. Half the cap is held for the unanswered messages' images and the newest image, so a long history can't crowd them out. Such an image shows as "Image not saved", and after a relaunch only its message's text can go back to the composer. An entry that can't fit even alone is dropped. Start Fresh on a live session deletes the saved copy and stops saving until the tab opens a conversation again (`stopSaving`). `AntigravitySession` flushes pending writes on turn completion, turn failure, `stop()`, and process exit.
- **Restore & reconnect semantics**:
  - When a dormant Antigravity tab mounts, `ChatTabView` calls `AntigravityItemStore.shared.restore(tabID:sessionID:)` to render cached history immediately without a blank loading spinner, showing the `"Saved conversation — reconnect to refresh history."` banner while `isSavedCopy(forTab:)` is true.
  - A `sessionID` mismatch, corrupt JSON, or unsupported schema version is treated as a cache miss.
  - On `session/load`, `commitReplay` replaces the cached copy with authoritative server history and `historyHydrated` clears the saved-copy banner and persists the refreshed snapshot.
  - On `session/resume` (no server replay frames), `AntigravitySession` restores any cached copy if not already loaded and calls `historyHydrated`, clearing the saved-copy banner while keeping the cached history visible as new live turns append.
  - On a `session/load` or `session/resume` error, the cached history stays (see Handshake).
  - `AntigravityItemStore.forget(tabID:)` deletes the tab's cache file on close/delete/start-fresh; archiving keeps the cached file on disk so unarchiving can restore it.
- **Unread persistence & search**: `UnreadPersistence` reads the cached snapshot's `order.last` on relaunch (and on `onLatestMessageUnknown`) to confirm persisted unread marks across app restarts. Conversation search (`AntigravityRootHistory.read(tabID:sessionID:)`) reads live `AntigravityItemStore.boundSnapshotReader(tabID:sessionID:)` first and falls back to `AntigravityHistoryCache.load(tabID:sessionID:)`, extracting searchable user/assistant/plan prose via `AntigravityItemStore.proseMessage(_:)` and watching `AntigravityItemStore.contentRevisions` while search is active (preserving per-tab observation isolation for chat views).

## Background work & Stay Awake (`AntigravityBackgroundTaskTracker`)

Work that outlives an Antigravity turn is tracked per tab by `AntigravityBackgroundTaskTracker` (`Plume/Agent/Antigravity/AntigravityBackgroundTaskTracker.swift`) and published wholesale to `BackgroundTaskTracker.replace(tabID:entries:)`, which feeds Stay Awake (`KeepAwakeCoordinator`) and the chat info pane:

- **Backgrounded `run_command`**: tracks `CommandLine`, `toolSummary`, and `IsDaemon` across `tool_call` / `tool_call_update` frames (with `args` fallback and JSON-string unquoting). When output announces `Tool is running as a background task with task id: <id>`, records a `.backgroundCommand` entry with `description: toolSummary ?? CommandLine`, optional local `outputPath` decoded from `Task logs are available at: file://<path>`, and `derivesOutputPath: false`. Synchronous commands that exit inline without backgrounding are ignored.
- **`schedule` timers and crons**: tracks `DurationSeconds`, `CronExpression`, `Prompt`, `MaxIterations`, and `IsDaemon`. On successful completion, extracts the task ID from structured/text output (falling back to `toolCallId`) and records a `.monitor` entry with `expiresAt` set from `DurationSeconds` (or `nil` for recurring crons, bounded by `BackgroundTaskTracker.hardCap` at 30 minutes).
- **Retirement**: entries retire on `manage_task` `kill` completion, `manage_task` `status` reporting a terminal or not-found state, `manage_task` `list` reporting no running tasks or a safely parseable running list (unparseable output never drops entries), and completion/timer-fired notifications in `user_message_chunk` / `system_message_chunk` (`Task id "<id>" finished`, `Task "<id>" completed`, `Timer "<id>" fired`, etc.).
- **Lifecycle**: buffers `session/load` replays (`beginReplay` / `commitReplay` / `restoreReplay` / `discardReplayAndClear`) without premature publishing. A committed replay leaves nothing running, because the process that ran the work is gone. Clears entries on `AntigravitySession.stop()`, `stopForRestart()` and `handleExit` (`connectionClosed`), and forgets tab state in `TaskStore.forgetTab` / `startFresh`. Native subagents (`invoke_subagent`) and workflows (`run_workflow`) are intentionally excluded here because `AntigravitySubagentStore` already holds Stay Awake for them via `StatusEngine` subagent activity.

## Cross-provider child sessions (`PlumeMCPHTTPBridge`)

Antigravity supports full Claude ↔ Codex ↔ Antigravity child sessions (`AgentProviderKind.antigravity.supportsChildSessions == true`, `supportsFork == false`).

- **HTTP bridge (`Plume/Agent/Antigravity/PlumeMCPHTTPBridge.swift`)**: because `agy acp` advertises `mcpCapabilities.http: true`, each real Antigravity launch with an attached `PlumeMCPServer` starts a loopback-only (`127.0.0.1`, ephemeral port `0`) Streamable HTTP/1.1 MCP server exposing `/mcp`.
  - Every instance generates a 256-bit random `Bearer` token (`SecRandomCopyBytes`, hex-encoded), checked with constant-time comparison (`401 Unauthorized` on missing/wrong header or scheme). The check runs once the headers arrive, before the body is read.
  - Any local process can connect, so a connection has 10 seconds to send its request and at most 64 that sent the token may be open (`PlumeMCPHTTPBridge.Limits`); past either limit the bridge closes it without an answer. Connections that haven't sent the token count apart: a new one past 16 closes the oldest, so idle connections can't lock out the agent's calls. Once a request has arrived nothing times it out, because an offer or an approval waits on the user. If the client closes its side of the connection first, even only its sending half, the bridge cancels the call, which takes the approval down.
  - Handles `POST /mcp` (`200 OK` JSON-RPC reply or `202 Accepted` for notifications; `400` on invalid JSON; `413` above 4 MB body limit for `Content-Length` or `Transfer-Encoding: chunked`), `DELETE /mcp` (`200 OK`), and `GET /mcp` (`405 Method Not Allowed` with `Allow: POST, DELETE`). Other paths return `404 Not Found`.
  - `acpServerConfig()` emits `{type: "http", name: "plume", url: "http://127.0.0.1:<port>/mcp", headers: [{name: "Authorization", value: "Bearer <token>"}]}`.
- **Eager loading**: `ACPRPC.sessionNewParams`, `sessionLoadParams`, and `sessionResumeParams` accept `eagerMcpServers: [String]`, setting `_meta.antigravity.eagerMcpServers` (while preserving `_meta.antigravity.systemPrompt.append` on `session/new`). When `PlumeMCPServer` is created with `eagerForAntigravity: true`, every tool returned by `tools/list` includes `_meta["antigravity/alwaysLoad"] = true`. `tools/call` takes its tool use id from `_meta` (`claudecode/toolUseId` or `toolCallId`) and never invents one: an `offer` with no id is refused, since no transcript row could draw its card.
- **Instructions & turn lifecycle**: `ChildSessionCoordinator.attach(to:tab:)` attaches `PlumeMCPServer(parentProvider: .antigravity, eagerForAntigravity: true)` and `ChildSessionFormats.antigravityInstructions(for:)`, which `AntigravitySession` joins with `ACPCommand.systemPromptAppend()` in `session/new`. `AntigravitySession` tracks `QueuedMessage` parts, `hasPendingParentBrief`, `userMessagePreamble`, `onHostMessagesWritten` (fired synchronously via `ACPClient.request(..., onSent:)` when `session/prompt` hits the wire), `onTurnFinished` (with `replyText` and `replyID` extracted from new assistant markdown items in `AntigravityItemStore`), and `onHostMessagesReturned` (on queue removal, failed pre-write send, `stop()`, and exit).

## Usage quotas and polling (`agy usage --json`)

Antigravity account quota is polled out-of-band via `agy usage --json` in `AntigravityUsagePoller` (`Plume/Agent/Antigravity/AntigravityUsagePoller.swift`) and persisted in `AntigravityQuotaStore` (`Plume/Agent/Antigravity/AntigravityQuotaStore.swift`).

- **Command**: `AntigravityUsagePoller.fetchUsageJSON(timeout:)` invokes `agy usage --json` inside the interactive login shell (`LoginShellCommand.wrap("exec ...")`) that `AgentCLIInstallation` finds `agy` through, so a PATH set only in `.zshrc` still resolves. It runs under `-mc` process-group isolation with a 15-second timeout, killing the process group on timeout or cancellation. The timeout stays armed until both output pipes close, since a background process can hold one open after the shell exits.
- **Fake**: with `PLUME_ACP_FAKE` set, the poller fetches from `FakeAntigravityUsage` (`Plume/Agent/Antigravity/Fake/FakeAntigravityUsage.swift`) instead of running `agy`. Each `session/prompt` the shared fake ACP backend answers spends 10% of a 5h window, 2% of a 7d window and 25 of 1,000 credits; a window starts on its first turn and refills once it has run its length. The poller sees a turn only on its next fetch. Add `usage` to `PLUME_ACP_FAKE_FAIL` to make every fetch fail with a non-zero exit. Set `PLUME_ACP_FAKE_USAGE=credits-only` for an account that reports credits, a plan and an upgrade link but no quota windows.
- **Schedule**: reuses `ClaudeUsagePollSchedule` (20-minute interval, 2-minute turn-end throttle triggered from `AntigravitySession.finishPrompt`, exponential failure backoff capped at 60 minutes). `start()` is guarded by `QuotaPersistence.sharedDefaults() != nil` so tests never spawn live `agy`.
- **Schema**: `agy usage --json` emits a CLI envelope `{ "conversation_id": "", "status": "SUCCESS", "response": "...", "duration_seconds": 0, "num_turns": 0, "usage": {...}, "command": { "name": "usage", "data": { "description": "...", "groups": [...], "credits": {...} } } }`. The parser reads `command.data.groups` and `command.data.credits`, and also accepts legacy `{ "quota": { "groups": [...] }, "credits": {...} }` and top-level `{ "groups": [...], "credits": {...} }`, extracting the JSON object cleanly if wrapped by non-JSON preamble/trailing lines or preceding JSON lines:
  - Each group has `name`, optional `description`, and `buckets`.
  - Each bucket has optional `id`, `name`, `description`, `window` (e.g. `"5h"`, `"7d"`, `"24h"`, `"weekly"`, `"daily"`), `disabled`, `remaining_fraction` (`0...1`), `remaining_amount`, and RFC3339 `reset_time` (fractional or standard).
  - Buckets with `disabled == true` or omitted `remaining_fraction` are skipped (missing `remaining_fraction` is never treated as 100% used).
  - `usedPercent = Int(((1.0 - clampedRemaining) * 100).rounded())`, clamped `0...100`.
  - Duplicate bucket IDs are deduplicated (first wins); windows sort stably by shorter `durationMinutes` first (`5h` before `7d`).
  - Optional `credits` carries `remaining_credits`, optional `plan_name`, and optional `upgrade_uri`.
- **Persistence & refill**: persisted as `AntigravityQuotaSnapshot` under `UserDefaults` key `antigravityQuotaSnapshot`. On launch restore, windows whose reset time (or elapsed window length) has passed zero out (`usedPercent: 0, resetsAt: nil`) via `QuotaFreshness.hasRefilled`.
- **UI**: `AntigravityQuotaStrip` renders active windows (`usedPercent > 0`) in the sidebar footer (`SidebarAntigravityQuotaRow`) and in Antigravity chat tabs' statusline strip (wide + stacked layouts and `StatuslineUsagePopover`, including credits/plan summary). With no window in use but credits reported (`showsCreditsOnly`), the sidebar row and the wide statusline show a dash that opens the credits, plan and upgrade link (`AntigravityCreditsDash`).

## Remote Control (`agy remote-control`)

`agy acp` has no per-session remote control flag; Antigravity Remote Control is host-wide and controlled out-of-band via `agy remote-control` in `AntigravityRemoteControl` (`Plume/Agent/Antigravity/AntigravityRemoteControl.swift`).

- **Lifecycle (`--session`)**: `agy remote-control start --session [--name <name>]` registers and starts a login-scoped daemon on this Mac. It stays running until explicitly stopped (`agy remote-control stop`) or macOS logs out — closing Plume or an Antigravity tab does not stop it. `AntigravityRemoteControl.shared` is shared by every `AntigravitySession` (deduplicated to one representative tab in `AgentSessionManager.remoteControlledTabs` for Stay Awake) and calls `refreshIfNeeded()` (throttled to 5 seconds) after handshake completes. Under unit tests using the default live backend (`QuotaPersistence.sharedDefaults() == nil`), automatic startup refresh is disabled so tests never spawn live `agy`.
- **Commands**:
  - `agy remote-control status` — reads daemon status, instance name, and numbered connected/paired devices.
  - `agy remote-control start --session [--name <name>]` — starts the login-scoped daemon, then confirms authoritative state via `status`.
  - `agy remote-control stop` — stops and unregisters the daemon; the controller clears its pairing state, device list, and account-availability flags, then confirms via `status` (falling back to `.disabled` on clean stop), while the daemon retains its assigned instance name across restarts.
  - `agy remote-control pair --no-qr` — generates a one-time pairing link/code (Business accounts).
  - `agy remote-control unpair <number>` — unpairs a device by its 1-based number from `status` (Business accounts), then refreshes `status` so remaining numbering stays accurate.
- **Execution**: `LiveAntigravityRemoteControlBackend` runs `agy remote-control <args...>` off the main actor via `ChildProcess.run` (`/bin/sh -c` with `LoginShellCommand.wrap("exec ...")`, `newProcessGroup: true`, `killsGroupOnExit: false`, 15-second timeout), so a started daemon survives clean exit while timeout or cancellation kills the entire process group, and stdout, stderr, and exit code are captured together so non-zero exits surface the CLI's real error text.
- **Parser rules (`AntigravityRemoteControlParser`)**:
  - Strips ANSI escape codes and ignores glog/Go warning lines (e.g. `W1228 08:09:00.123456 12345 admin_settings.go:42] ...`) across status, pairing, and error extraction.
  - Parses `Daemon status:` (`not running`/`stopped`/`off` -> `.disabled`, `starting`/`connecting` -> `.connecting`, `running`/`active`/`online`/`connected` -> `.connected`, `error`/`failed` -> `.errored`), `Instance name:` (ignoring placeholders like `"not assigned yet; the daemon generates one on its first start."`), and numbered devices in `1. Name (Detail)`, `1) Name - Detail`, and `[1] Name — Detail` forms.
  - Parses `--no-qr` pairing output for URL, labeled or standalone pairing code, and optional expiry text (returning `nil` if neither URL nor code is present).
  - Recognizes Business-only account errors (`isBusinessOnlyError`) so personal accounts degrade calmly in `AntigravityRemoteControlPanel` instead of showing an alarming red error.
- **UI**: `AntigravityRemoteControlNotice` (5s toast, errors retained), `AntigravityRemoteControlPanel` (mirrors `CodexRemoteControlPanel` with QR code, copy link/code, device list, and personal vs. Business guidance), `RemoteControlRow`, `TaskRemoteControlToggle`, `RemoteControlEndpoint`, and `/rc [name]` via `PlumeSlashCommand` + `ChatComposer`.

### Stateful `#if DEBUG` Remote Control fake (`FakeAntigravityRemoteControl.swift`)

Enabled whenever `PLUME_AGY_RC_FAKE` **or** `PLUME_ACP_FAKE` is set (defaulting to `default` when only `PLUME_ACP_FAKE` is set, so driving Antigravity against the ACP fake never touches the real daemon). Backed by pure value-type `FakeAntigravityRemoteControlServer` inside actor-isolated `FakeAntigravityRemoteControlBackend`, with deterministic instance name (`macbook-fake-1`) and counter-based pairing codes (`AGY-FAKE-0001`, `AGY-FAKE-0002`, …).

| Scenario (`PLUME_AGY_RC_FAKE`) | Starting state |
|---|---|
| `default` (or `1`) | Stopped; connects with 1 paired device (`1. Pixel 9 Pro (Connected)`); Business pairing enabled. |
| `connected` | Already running (`macbook-fake-1`) with 2 paired devices (`1. Pixel 9 Pro (Connected)`, `2. iPad Air (Idle)`). |
| `empty` | Stopped; connects with 0 paired devices; Business pairing enabled. |
| `personal` | Stopped; connects cleanly; `pair` and `unpair` refuse with Business-only error text. |
| `error` | Stopped; `start` fails with authentication error text. |

Knobs: `PLUME_AGY_RC_FAKE_FAIL=<subcommand>[,...]` (`start`, `stop`, `status`, `pair`, `unpair`) and `PLUME_AGY_RC_FAKE_DELAY_MS=<ms>`. External start, stop, and device-paired transitions are exercised via `FakeAntigravityRemoteControlBackend`'s simulation helpers in unit tests (matching `FakeAntigravityUsage`, with no `#if DEBUG` UI menu items).

Launch example:
```sh
env -u CLAUDE_CODE_CHILD_SESSION -u CLAUDECODE open -g -n "$APP" \
  --env PLUME_APP_SUPPORT=/tmp/plume-ag-rc-fake \
  --env PLUME_CONTROL_SOCKET=/tmp/plume-ag-rc-fake.sock \
  --env PLUME_ACP_FAKE=default \
  --env PLUME_AGY_RC_FAKE=default
```

**Adding a scenario**: add a case to `FakeAntigravityRemoteControlScenario` and its starting state in `FakeAntigravityRemoteControlServer.make(scenario:failingSubcommands:)` (`Plume/Agent/Antigravity/Fake/FakeAntigravityRemoteControl.swift`), add coverage in `PlumeTests/AntigravityRemoteControlTests.swift`, and list it in the table above.

**Error & output provenance**: the stopped `status` shape (`Daemon status: not running` / `Instance name: not assigned yet; the daemon generates one on its first start.`) and Go warning line prefix (`W... admin_settings.go:...`) match observed `agy remote-control status` output. Exact running device-list formatting, `--no-qr` pairing output text, and failure strings (`"Device pairing is only available for Business accounts."`, `"Failed to register remote-control daemon: authentication required."`) are **approximations** until captured from a live Business/personal `agy` run.

---

## Stateful `#if DEBUG` fake backend

Per `docs/fake-backends.md`, Debug builds and `PlumeTests` include a stateful, strict, deterministic fake ACP backend under `Plume/Agent/Antigravity/Fake/` (compiled out of Release):

- `FakeACPScenario.swift` — scenario enum and `FakeACPKnobs` environment parser.
- `FakeACPServer.swift` — pure value-type ACP v1 protocol engine (`mutating func handle(line:) -> [String]` plus `nextStreamedLine()` for paced streaming) with counter-based IDs (`sess_fake_1`, `call_fake_1`, `req_fake_1`), deterministic `title` (from the first prompt when unset) and `updatedAt` timestamps, strict state checks, stateful config mutations (`gemini-4-neon`, `gemini-4-carbon`, `gemini-helium`, `gemini-4-hydrogen`; thought levels `low`, `medium`, `high`, `xhigh`), `session/list` (standardized `cwd` filtering, newest-first sorting, optional pagination), and `session/load` history replay.
- `FakeACPBackend.swift` — bridges `ACPClient(writeLine:)` onto `FakeACPServer` with asynchronous `@MainActor` delivery so `ACPClient.request` always registers its continuation before any response arrives. Environment-driven Debug clients (`makeClient(environment:)`) share committed session history, titles, timestamps, and config via `FakeACPDebugStore.shared` (keyed by knobs), so `Resume…`, `Refresh Conversation`, and `Reconnect` list and replay conversations offline through `session/list` and `session/load`. Ephemeral pre-launch probes (`makeClient(environment:ephemeral: true)` via `ACPClient.makeProbeClient()`) and direct test clients (`makeClient(knobs:seededSessions:)`) stay isolated with no shared store.

Two `#if DEBUG` hooks wire it in:
- `ACPClient.makeDefaultClient()` checks `debugClientFactory?() ?? FakeACPBackend.makeClient() ?? ACPClient()`, and `ACPClient.makeProbeClient()` checks `debugClientFactory?() ?? FakeACPBackend.makeClient(ephemeral: true) ?? ACPClient()`.
- `AgentCLIInstallation.installedProviders()` inserts `.antigravity` when `FakeACPBackend.isEnabled` is true, so the provider picker offers Antigravity even without `agy` installed.

### Scenarios

Select with `PLUME_ACP_FAKE=<scenario>` (`1` is an alias for `default`; an unknown name fails `initialize` and lists the valid scenarios):

| Scenario | Behavior |
|---|---|
| `default` | Multi-step turn: `available_commands_update`, `agent_thought_chunk`, `read` tool call + output, `edit` tool call + `FileDiff`, streamed markdown reply, `usage_update`, `end_turn`. |
| `permissions` | Emits a `execute` tool call + `session/request_permission` (`allow_once`, `allow_always`, `reject_once`, `reject_always`), pauses until answered, then runs & succeeds on allow, acknowledges denial on reject, or ends with `stopReason: "cancelled"` on cancel/`session/cancel`. |
| `questions` | Emits an `ask_question` tool call + `elicitation/create` form with single-select (`q1` + `q1_other`) and multi-select (`q2` + `q2_other`), pauses until answered, and echoes the received `action` and deterministic `content` JSON in the reply (or cancels on `action: "cancel"` / `session/cancel`). |
| `plan_approval` | Emits an `ExitPlanMode` tool call + `session/request_permission` carrying inline plan markdown (`allow_once` / `reject_once`), pauses until approved/rejected/cancelled, and echoes the chosen outcome in the reply. |
| `tools-and-diffs` | Emits `plan` entries, `read`, `execute`, and `edit` (with `FileDiff`) tool calls, completes the plan, and sends a final summary reply. |
| `subagents` | Emits an `invoke_subagent` tool call + completion update (`conversationId: "fake-subagent-1"`), a `run_workflow` tool call (`Scan` and `Verify` phases) + completion update, and a final assistant summary reply. |
| `error` | Fails `session/prompt` with `-32603` by default, or fails whichever method(s) `PLUME_ACP_FAKE_FAIL` names. |
| `slow` | Streams thought + 5 incremental chunks with a default 150 ms per-frame delay so `session/cancel` interruption can be exercised deterministically. |

### Environment knobs

- `PLUME_ACP_FAKE=<scenario>` — enables the fake backend and selects a scenario.
- `PLUME_ACP_FAKE_DELAY_MS=<ms>` — overrides per-frame streaming delay (defaults to `150` for `slow`, `0` for all other scenarios).
- `PLUME_ACP_FAKE_CONNECT_DELAY_MS=<ms>` — delays the reply to `initialize`, so a chat stays connecting that long.
- `PLUME_ACP_FAKE_FAIL=<method>[,<method>...]` — forces JSON-RPC errors on the named method(s), e.g. `initialize`, `session/new`, `session/load`, `session/prompt`, `session/set_config_option`.
- `PLUME_ACP_FAKE_FAIL_CODE=<code>` — the code those errors carry, `-32603` (internal error) by default. `-32000` is a missing sign-in and `-32002` a missing conversation.

### Launch command

```sh
env -u CLAUDE_CODE_CHILD_SESSION -u CLAUDECODE open -g -n "$APP" \
  --env PLUME_APP_SUPPORT=/tmp/plume-acp-fake \
  --env PLUME_CONTROL_SOCKET=/tmp/plume-acp-fake.sock \
  --env PLUME_ACP_FAKE=default
```

Add `--env PLUME_ACP_FAKE_DELAY_MS=100` or `--env PLUME_ACP_FAKE_FAIL=session/prompt` as needed.

### Adding a scenario

1. Add a case to `FakeACPScenario` in `Plume/Agent/Antigravity/Fake/FakeACPScenario.swift` (and update `defaultDelayMS` if it needs pacing).
2. Add a pure turn-builder method in `FakeACPServer.swift` and switch on the new case inside `handleSessionPrompt`.
3. Add coverage in `PlumeTests/FakeACPServerTests.swift` (including determinism) and document the scenario in the table above.

### Error message provenance

The fake enforces JSON-RPC 2.0 / ACP v1 error codes (`-32601` Method not found, `-32602` Invalid params, `-32603` Internal error, `-32002` Not initialized, `-32000` Turn already in progress). Exact human-readable error strings (`"Not initialized"`, `"Unknown session"`, `"Turn already in progress"`, `"Invalid config option"`, `"Simulated ACP prompt failure"`) are **approximations** until captured from a live `agy acp` binary.
