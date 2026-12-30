# The headless `claude` wire protocol

Verified first-hand against Claude Code **2.1.258** (September 2026) by driving the real binary and by reading the protocol schemas embedded in it. Everything here was observed, not inferred. Re-verify against a new CLI version before trusting it — none of this is a published API.

`docs/agent-transport.md` argues *why* Plume moves off the TUI. This document is *how*.

## Invocation

```
claude -p --output-format stream-json --input-format stream-json \
       --include-partial-messages --verbose \
       --permission-mode <mode> --permission-prompt-tool stdio \
       --allow-dangerously-skip-permissions \
       [--resume <session-id>] [--model <model>] [--settings <path>] [--add-dir=<dir> …]
```

`--verbose` is required for `stream-json` output. Never pass `--bare`: it refuses the keychain and forces an API key.

**`CLAUDE_CODE_ARTIFACT=1` in the environment is what exposes the Artifact tools.** A `-p` run's entrypoint is `sdk-cli`, and the CLI withholds `Artifact`, `ArtifactComments` and `ArtifactData` from SDK entrypoints unless that variable is set. Measured against 2.1.293: without it `system/init` lists none of them. `HeadlessCommand.environment` sets it. A claude.ai subscription login and the org's artifact policy still gate the tools, and a user's `enableArtifact: false` still turns them off.

**`--permission-prompt-tool stdio` is the load-bearing flag.** Without it a headless run never asks — a tool needing approval is auto-denied with "no prompt available in headless mode", and the turn ends having done nothing. The flag's own help text says permission prompts reach the host over stdio. Its value is not validated at startup, so a wrong one fails only later, at the first tool call.

**`--allow-dangerously-skip-permissions` is what lets a session switch into bypass.** Measured against 2.1.280 in a trusted directory, with a Bash call that needs approval:

| launch | `--allow-…` | result |
|---|---|---|
| `--permission-mode bypassPermissions` | no | `init` reports `bypassPermissions`; no `can_use_tool`, the command runs |
| `--permission-mode default`, then `set_permission_mode` → `bypassPermissions` | no | the request fails: `Cannot set permission mode to bypassPermissions because the session was not launched with --dangerously-skip-permissions`. The next `init` still reports `default`, and the call still asks |
| same | yes | reply `{"mode":"bypassPermissions"}`, a `system/status` with the new mode, and no `can_use_tool` |
| `--permission-mode default` | yes | `init` reports `default` and the call still asks — the flag only unlocks the mode |
| `--permission-mode bypassPermissions`, then `set_permission_mode` → `default` | yes | the call asks again |

So launching in bypass works either way, but switching into it needs the flag, and without it the refusal arrives only as an error reply. `HeadlessSession` moves the picker before the reply, so on an error reply to the latest `set_permission_mode` it reverts to the last mode the CLI confirmed — the launch mode, `init`, or an accepted switch. A refusal of an older request is ignored, since a newer one has already superseded it. The error text names `--dangerously-skip-permissions`, but that flag *starts* the session in bypass; the `allow` variant is the one to pass. Plume passes it on every launch, and the picker's `showsBypassPermissions` setting stays the gate.

The TUI is different: there the flag shows the "Bypass Permissions mode" warning dialog at every launch, whatever the starting mode. A terminal tab therefore doesn't pass it. It never switches mode mid-session, and launching straight into bypass works there without the flag, behind that same dialog.

## The two message planes

Both directions are newline-delimited JSON on stdin/stdout. Two independent planes share the pipe:

- **Conversation**: `user` in; `system`, `assistant`, `user`, `stream_event`, `rate_limit_event`, `result` out.
- **Control**: `control_request` / `control_response` / `control_cancel_request`, in both directions, correlated by `request_id`.

A control request from either side is answered by a `control_response` from the other carrying the same `request_id`. The CLI's own ids are UUIDs; ids the host sends may be any string.

## Startup handshake

Send this before the first user message. It is what registers the host as a capable client:

```json
{"type":"control_request","request_id":"init-1","request":{"subtype":"initialize","hooks":{}}}
```

The reply carries the session's capabilities — `commands` (every slash command with `name`, `description`, `argumentHint`), plus skills, agents and output styles. **This is the slash-command discovery source**; nothing else needs parsing to build a command menu.

Other fields `initialize` accepts, all optional: `sdkMcpServers`, `sdkMcpServerConfigs`, `skills`, `agents`, `title`, `systemPrompt`, `appendSystemPrompt`, `planModeInstructions`, `toolAliases`, `forwardSubagentText`, `promptSuggestions`, `agentProgressSummaries`.

## Model on resume

A bare `--resume` restores the model the conversation already used; it does **not** fall back to the CLI's default. Passing `--model` on a resume overrides it. Observed by driving the real binary — the three `init` events, verbatim:

```
# fresh, --model sonnet
{"subtype":"init","session_id":"b13e49d1-23dc-4604-a37e-d24fabe683e9","model":"claude-sonnet-5","permissionMode":"plan"}
# --resume b13e49d1-…, no --model
{"session_id":"b13e49d1-23dc-4604-a37e-d24fabe683e9","model":"claude-sonnet-5"}
# --resume b13e49d1-…, --model opus
{"session_id":"b13e49d1-23dc-4604-a37e-d24fabe683e9","model":"claude-opus-5"}
```

The default is a separate value again: a *fresh* run with no `--model` reported `claude-opus-5[1m]`, from `model` in `~/.claude/settings.json`. So the conversation's model, the CLI's default, and any flag are three distinct things, and only the flag overrides.

**What Plume does with this.** On a resume `--model` is omitted unless the user picked a model on that tab since the conversation last ran. The tab's snapshot is a record of what the conversation used, not a choice, so passing it back would be a no-op at best and would override a model the user changed inside the CLI at worst. `HeadlessCommand.arguments` takes `isModelExplicitlyChosen` for exactly this.

## Effort at launch

Every launch passes `--effort`: the user's pick for the tab, or else Settings ▸ Agents ▸ "New agent tabs think at". `ComposerSettings.claudeLaunchEffort` resolves it. `tab.effort` without `isEffortUserChosen` only records what the last session ran at, so it is never passed.

`initialize` lists `supportsEffort` and `supportedEffortLevels` per model, and `get_settings` reports the level that runs as `applied.effort`. Measured on 2.1.358, without running a turn:

| Launch | `applied.effort` |
| --- | --- |
| `--model haiku --effort high` (Haiku 5.5) | `high` |
| `--model claude-haiku-4-5-20251001 --effort high` | null, with no error |
| `--model claude-haiku-4-5-20251001 --effort high`, then `set_model` to `claude-haiku-5-5` | `high` |
| `--model claude-haiku-4-5-20251001`, then `set_model` to `claude-haiku-5-5` | `medium` |
| `--model claude-haiku-5-5 --effort medium`, then `/effort low`, then `set_model` to Haiku 4.5 and back | `low` |
| `--model claude-haiku-4-5-20251001 --effort medium`, then `/effort high`, then `set_model` to `claude-haiku-5-5` | `high` |
| `--model claude-opus-4-6 --effort xhigh` | `high` |
| `--effort low` with `CLAUDE_CODE_EFFORT_LEVEL=max` | `max` |

The flag outlives a model that ignores it, so Plume passes the effort unchanged on every model and lets the CLI lower it. The composer shows the level the CLI lowers to, the highest supported one below, and hides its effort control on a model that takes none. The environment variable still beats the flag.

No control request sets effort, so Plume changes it on a running process by sending `/effort <level>`. The command runs in the CLI itself: its result has `num_turns` 0 and no cost, and it changes only that session. It survives `set_model` too, so Plume sends it once. A process forgets it on exit, so Plume records a typed `/effort <level>` as the tab's pick, as its effort menu does, and the next launch passes it. Other arguments, such as `auto` and `ultracode`, go to the CLI unrecorded.

Plume doesn't read the user's own Claude Code effort, and the flag overrides it. That effort isn't one value: `modelSettings` holds a level per model, project and managed files can set `effortLevel`, and the CLI ignores a user-level `effortLevel` on Opus 5.5, Sonnet 5.5, Haiku 5.5, Fable 5.2 and newer ([settings reference](https://code.claude.com/docs/en/settings-reference.md#effortlevel)).

## Model aliases

**Every current model is 1M at its bare ID. Only older models have a 200K form.** Measured against 2.1.355 from the `init` event's `model`, the `result` event's `modelUsage.<id>.contextWindow`, and `get_context_usage`:

| `--model` | `init` reports | Context window |
| --- | --- | --- |
| `opus`, `opus[1m]` | `claude-opus-5-6` | 1,000,000 |
| `sonnet`, `sonnet[1m]` | `claude-sonnet-5-6` | 1,000,000 |
| `fable` | `claude-fable-5-2` | 1,000,000 |
| `haiku`, `haiku[1m]` | `claude-haiku-5-5` | 1,000,000 |
| `opusplan` | `claude-sonnet-5-6` | 1,000,000 |
| `claude-opus-4-6` | `claude-opus-4-6` | 200,000, or 1,000,000 as `claude-opus-4-6[1m]` |
| `claude-haiku-4-5-20251001` | `claude-haiku-4-5-20251001` | 200,000 |

Full IDs of Opus 4.7 and later, Sonnet 5 and later, and Fable 5 and later are 1M without a suffix. `get_context_usage` caps a window at the user's `autoCompactWindow`, so unset that before measuring one.

**What an alias means can change without a CLI update.** The server supplies the catalog. During one afternoon 2.1.355 first resolved `opus` to `claude-opus-5-5`, with 5.6 not yet the default, and minutes later to `claude-opus-5-6`. Plume's static aliases are only a fallback for a missing catalog.

- **`set_model` is stricter than `--model`.** `set_model` with `haiku[1m]` fails with `alias_1m_unsupported`, though `--model haiku[1m]` runs Haiku 5.5. `HeadlessSession` moves the picker before the reply, so on an error reply to the latest `set_model` it returns to the last model the CLI accepted (`ModelRequests`).
- **The presets in More carry no `[1m]`.** `recognizing(_:)` strips the suffix before matching, so a stored `claude-opus-5[1m]` lands on the bare entry. `nominalContextWindow` holds the windows above.
- **The fallback picker sends `alias[1m]` for Opus and Sonnet** and plain `fable`/`haiku`. Its rows show the bare family name until a session reports the resolved model. The live catalog supplies both the selection token and the resolved version.
- **The reply to `initialize` carries the model catalog under `models`.** `list_models` returned the same catalog on 2.1.325. Each entry carries a `value` to send as the selection, a `displayName`, and an optional `resolvedModel` that names the version behind an alias. The picker loads the catalog in the tab's trusted working directory before the first turn, without session persistence, hooks, or configured MCP servers. A running session uses its own initialize reply.
- **The model menu shows the first catalog entry of each family, in the CLI's order.** Every other version goes in More. The CLI marks most older versions `overflow: true`, but it has also listed 5.5 inline beside 5.6, so Plume goes by family (`ClaudeModelCatalog.currentModels`).

### What a new chat starts on

**The catalog's `default` entry is the account's recommended model, not the user's configured one.** `set_model` with `model: "default"` switches to that recommended model too, whatever the settings say.

`get_settings` answers what a launch without `--model` runs. Its reply carries `effective.model`, the configured value, and `applied.model`, the ID that runs. On 2.1.355 `applied.model` matched `init` in every case below, highest precedence first:

1. `ANTHROPIC_MODEL`, from the shell or from a settings file's `env`.
2. `model` in the project's `.claude/settings.local.json`.
3. `model` in the project's `.claude/settings.json`. A subfolder doesn't inherit its parent's.
4. `model` in `~/.claude/settings.json`.
5. The recommended model.

`ANTHROPIC_DEFAULT_OPUS_MODEL` changes what `opus` and `default` resolve to. The CLI doesn't read `~/.claude/settings.local.json`. A configured `"model": "default"` comes back as the literal `default` in both `applied.model` and `init`.

**What Plume does with this.** Catalog discovery sends `get_settings` beside `initialize`, and `ClaudeStartingModel` resolves the Default row from the two. Choosing Default in a running chat sends that model's token through `set_model`, never `default`, and the tab keeps following the default. Settings ▸ Agents has no project, so it reads a catalog discovered in Plume's own folder. A tab with no folder, or an untrusted one, uses that catalog too.

### Plan mode swaps some aliases

**In plan mode the CLI runs `haiku` on Sonnet and `opusplan` on Opus, but `init` still reports the alias's normal model.** The CLI bundle holds the rule (names from 2.1.325): `F$` matches exactly `opusplan` or `haiku`, `H_e` maps them to `opus` and `sonnet`, and `gat` swaps that model in only while `permissionMode` is `plan`. Measured by reading `init`'s `model` and each `assistant` row's `message.model`. The `haiku` and `opusplan` rows in `plan` are from 2.1.355, the others from 2.1.325, before the aliases moved to 5.6:

| `--model` | `--permission-mode` | `init` reports | replies come from |
| --- | --- | --- | --- |
| `haiku` | `plan` | `claude-haiku-5-5` | `claude-sonnet-5-6` |
| `haiku` | `default` | `claude-haiku-5-5` | `claude-haiku-5-5` |
| `claude-haiku-5-5` | `plan` | `claude-haiku-5-5` | `claude-haiku-5-5` |
| `opusplan` | `plan` | `claude-sonnet-5-6` | `claude-opus-5-6` |
| `opusplan` | `default` | `claude-sonnet-5-5` | `claude-sonnet-5-5` |

Only the bare alias swaps; a full ID plans on itself. `result.modelUsage` names the plan model too, but it also counts subagents, so it can't say which model the main thread used.

**What Plume does with this.** The composer's model chip reads "Sonnet → Haiku 5.5" in plan mode, with the help text "Plans with Sonnet, then runs Haiku 5.5", and the plain model outside plan mode or when the two match. `PlanModeModel` owns the rule. `HeadlessSession` records the `message.model` of each main-thread reply while in plan mode, keyed to the run model at the time, and that observation overrides the prediction from the alias that `--model` or `set_model` last carried (`requestedModelID`). A different run model makes the observation stale.

## Sending a turn

```json
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"…"}]}}
```

`content` is always an array of blocks, even for one line of text.

### Images in a turn

An image rides as a base64 block beside the text, in the same `source` shape the transcript records it in:

```json
{"type":"user","message":{"role":"user","content":[
  {"type":"text","text":"what's wrong with this?"},
  {"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0…"}}]}}
```

- **Only `type: "base64"` sources are modeled.** A URL source would need a fetch, which neither the composer nor the transcript parser may do.
- `media_type` is one of `image/png`, `image/jpeg`, `image/gif`, `image/webp`. `ComposerImageAttachment` re-encodes anything else (a screenshot's TIFF, a HEIC) as PNG rather than refusing it.
- The wire form and the transcript form are the same form, so an image Plume sends parses back through `TranscriptBlock` as the block that rendered it. `UserContentBlockTests` locks that round trip.
- A block over `ChatImage.maxBase64Length` is dropped rather than sent — it would exhaust the turn's token budget, and it renders as a placeholder anyway.

**One process serves the whole conversation.** Verified: three turns down one stdin kept a single `session_id`, and turn 2 recalled a number given in turn 1. There is no need to re-spawn or `--resume` between turns — `--resume` is for picking a conversation back up in a *new* process.

Each turn ends with exactly one `result` event. Treat `result` as the turn boundary, not the process boundary.

## Permission requests — `can_use_tool`

Whenever a tool needs approval the CLI sends:

```json
{"type":"control_request","request_id":"<uuid>","request":{
  "subtype":"can_use_tool",
  "tool_name":"Write",
  "display_name":"Write",
  "input":{"file_path":"/tmp/x.txt","content":"hello\n"},
  "description":"/tmp/x.txt",
  "permission_suggestions":[
    {"type":"setMode","mode":"acceptEdits","destination":"session"},
    {"type":"addDirectories","directories":["/tmp"],"destination":"session"}],
  "decision_reason":"Path is outside allowed working directories",
  "decision_reason_type":"workingDir",
  "tool_use_id":"toolu_…",
  "requires_user_interaction":true
}}
```

Optional fields seen in the schema: `agent_id` (set when the call came from a subagent), `matched_ask_rule`, `classifier_approvable`, `blocked_path`, `suppress_always_allow_rule`, `default_to_no`.

For an MCP tool, `display_name` is only the last `__` segment in title case (`List Teams` for `mcp__claude_ai_Linear__list_teams`), with no server. The request also carries `"mcp_server":{"name":…,"source":…}`, where `name` is the raw configured name (`claude.ai CircleCI`, `plume-linear`). Plume builds its "Server · Tool name" label from that name.

Answer it:

```json
{"type":"control_response","response":{"subtype":"success","request_id":"<same id>",
 "response":{"behavior":"allow","updatedInput":{…}}}}
```

- `behavior: "allow"` must echo an `updatedInput` — normally the request's `input` unchanged. It is also the hook for editing a tool call before it runs.
- `behavior: "deny"` takes a `message`, which the model receives as the tool result. This is deny-with-reason.
- Leaving a request unanswered stalls that tool call indefinitely. The turn does not time out on its own.
- `control_cancel_request` withdraws a request the CLI no longer needs; drop any UI for that `request_id`.

An auto-denial that never reaches the host (a deny rule, `dontAsk` mode, the auto-mode classifier) is reported afterwards in the `result` event's `permission_denials`, which the CLI calls the authoritative record.

### Permission suggestions — `updatedPermissions`

`permission_suggestions` lists the grants the CLI would apply with an allow, the same ones its TUI offers as "Yes, and don't ask again". Measured on **2.1.321** in `default` mode:

| call | suggestion |
|---|---|
| `Bash` `npm --version` | `{"type":"addRules","rules":[{"toolName":"Bash","ruleContent":"npm --version"}],"behavior":"allow","destination":"localSettings"}` |
| `Write` inside the cwd | `{"type":"setMode","mode":"acceptEdits","destination":"session"}` |
| `Write` to `/tmp/…` | `{"type":"addDirectories","directories":["/tmp","/private/tmp"],"destination":"session"}` |

`destination` is `session`, `localSettings` (`.claude/settings.local.json`), `projectSettings` (`.claude/settings.json`), `userSettings` (`~/.claude/settings.json`) or `cliArg`. The schema also has `replaceRules`, `removeRules` and `removeDirectories`.

Accept one by echoing it unchanged in `updatedPermissions` beside `updatedInput`:

```json
{"behavior":"allow","updatedInput":{…},"updatedPermissions":[{"type":"addRules", …}]}
```

Verified: the `localSettings` rule wrote `"Bash(npm --version)"` to `.claude/settings.local.json`, and the same command ran again with no request. The `setMode` turned the next `init`'s `permissionMode` into `acceptEdits`, and a second `Write` ran unasked. The CLI accepted the `addDirectories` grant without error; whether it lists the folders in the next `init` is untested.

**What Plume does with this.** `PermissionSuggestion` decodes `addRules` with `behavior: "allow"`, `setMode` and `addDirectories`, and drops the rest. `suppress_always_allow_rule: true` drops the rules too. Each becomes a button on the permission row that allows the call with that one suggestion. The CLI reports neither a mode nor a folder change until the next `init`, so `HeadlessSession` records both itself: the mode shows in the composer at once, and granted folders join the tab's folder list and `launchAdditionalDirectories`. Without that, a later restart would drop them, because `--resume` restores no directories.

### Tools that always ask

`requires_user_interaction: true` marks a call that reaches the host **even when an allow rule matches**, so `--allowedTools` cannot route around it. `AskUserQuestion` and `ExitPlanMode` are both in this class.

### Answering an `AskUserQuestion`

The request's `input.questions` is the familiar array of `{question, header, multiSelect, options:[{label, description}]}`. Answer by allowing the call with an `answers` map added to `updatedInput`, keyed by **question text** and valued by the chosen **option label** (multi-select: comma-separated labels):

```json
{"behavior":"allow","updatedInput":{"questions":[…],"answers":{"Tabs or spaces?":"Tabs"}}}
```

Verified: the model received `Your questions have been answered: "Tabs or spaces?"="Tabs"` and acted on it. Allowing *without* an `answers` map returns the question unanswered — the model is told nothing was chosen, which is the natural encoding of "dismissed".

### Approving an `ExitPlanMode`

Same shape. `input` carries `plan` (markdown) and `planFilePath`. `allow` approves the plan and leaves plan mode; `deny` with a `message` rejects it and hands the model the reason.

### Plan mode the model enters itself — `EnterPlanMode`

Probed against 2.1.321, launched with `--permission-mode default`. `EnterPlanMode` needs no permission: no `can_use_tool` arrives for it. Between the `tool_use` and its result the CLI writes a `status` line that carries the new mode:

```json
{"type":"system","subtype":"status","status":null,"permissionMode":"plan","uuid":"…","session_id":"…"}
```

`HeadlessSession` reads `permissionMode` off any `status` line and treats it as confirmed, the same as `init`. Without that, the picker and anything reading the session's live mode would keep showing the mode it launched in.

### A message mid-turn

A `user` line written while a turn runs takes an optional `priority`, which says when the model sees it. The field sits in the CLI's own SDK user-message schema beside `uuid` and `shouldQuery`, as `priority: "now" | "next" | "later"`, and it is not marked `@internal`. Measured on **2.1.304** with Plume's flags, in a trusted directory. The probe turn ran `sleep 3` four times through Bash, and the second line arrived just after the first tool result:

```json
{"type":"user","message":{"role":"user","content":[{"type":"text","text":"Also, before you say DONE, reply with the word PINEAPPLE."}]},"parent_tool_use_id":null,"priority":"next"}
```

| `priority` | what happened |
|---|---|
| absent | Same as `next` on this build. The CLI picks the default behind a feature flag, so never rely on it. |
| `next` | Joined the running turn. The model answered `PINEAPPLE\nDONE` in the same turn, and only one `result` came. |
| `later` | Waited. The turn answered `DONE` and sent its `result`, then a fresh `system/init` began a second turn that answered `PINEAPPLE`. |
| `now` | Cut the turn at once: a `result` with `stop_reason: "tool_use"` 20 ms later, then a new turn that carried on with the message. This is an interrupt in all but name. |

What a `next` message looks like on each side:

- **stdout echoes nothing.** No `user` line, no `system` event. The only sign is the next `system/status` `requesting`, which is the API request that carries it.
- **The transcript records it as an attachment, not a `user` line**, written when that request goes out. In a probe that sent the message 1 s into a 12 s `sleep`, the row reached disk 12.7 s later. So for as long as a tool call runs, the message is in neither the chat nor Plume's queue. The row:

  ```json
  {"type":"attachment","parentUuid":"…","attachment":{"type":"queued_command","prompt":[{"type":"text","text":"Also, before you say DONE, …"}],"source_uuid":"9b9f9a6a-…","delivery_id":"a3422f20-…","commandMode":"prompt","timestamp":"…"},"uuid":"1ec22e07-…"}
  {"type":"queue-operation","operation":"remove","content":"Also, before you say DONE, …","reason":"absorbed_mid_turn","commandUuid":"…","deliveryId":"…"}
  ```

  The model reads it as a system reminder: "The user sent a new message while you were working: … Address the message above as you continue this turn."
- **A message that arrives after the turn's last request runs as its own turn.** In the probe it arrived while the final reply streamed. The first turn ended with its `result`, then 0.1 s later came `system/init`, `status` `requesting`, the reply and a second `result`. Here the transcript writes an ordinary `user` row.
- **`prompt` is a block array for a stream-json host and a plain string for the TUI.** A typed TUI message also carries `"origin":{"kind":"human"}`. Agent messages, harness reminders and task notifications ride the same attachment type. They carry `isMeta`, a non-human `origin`, or `commandMode: "task-notification"`.
- **`--replay-user-messages` echoes the line once the CLI takes it in**, with `isReplay: true` and a `uuid` equal to the attachment's `source_uuid`. The echo comes before the `result` when the message joins the turn, and after it when the message runs as its own turn. Plume does not pass the flag. The `requesting` signal already answers the same question.

**Background subagents survive it.** A turn launched a background `Agent` (a `sleep` that then replied `BGDONE`) and went on with four `sleep 3` calls. A `next` message joined that turn. No `task_updated` reported `killed`. The subagent replied `BGDONE` and ended with `task_updated` `completed` and a `task_notification` `completed`, and its wake turn followed as usual. Written between turns while a subagent ran, the message started a turn of its own (`init`, reply, `result`), and the subagent completed about 22 s later in the same way.

**What Plume does with this.** Send-now (a queued row's Send now, or the Send Now menu command) writes every queued message, then the composer's text, as one `priority: "next"` line, and never sends an interrupt. With no turn running, it writes an ordinary turn. A parent's `send_message` with `send_now: true` to a working child queues its note there and then sends now the same way, so it carries the child's whole queue (see `docs/child-sessions.md`). The "Deliver queued messages" setting (`QueuedMessageDelivery`) picks what an ordinary send does mid-turn: hold it until `result` (the default), or write it at once the way send-now does. Plan feedback always goes at once, on its own, and leaves the queue in place. So does a quota alert (`HeadlessSession.steer`, `docs/cli.md`). An alert is written only while a main-thread tool call is open, when another request should follow; with none open it waits for one, and goes back to the coordinator at `result` (`onHostMessagesMissedTurn`). The coordinator then wakes the agent, once the ended turn has reported, or holds a `--quiet` one. `HeadlessSession.deliveringMessages` holds a sent message until the next `requesting`, so the chat can show it as sending and withdraw it (see below). That `requesting` moves it to `sentMessages`, which draws it as a row until the transcript's attachment arrives (`docs/chat-list.md`, Sent messages). A `result` that arrives while that list is not empty means the CLI is about to run the message as its own turn. The session holds that turn's end for `deliveryGrace` rather than announcing it, and the following `requesting` continues the turn. When that `requesting` carries only messages from Plume or another agent, as when a tool call closes just after an alert was written, the held turn reports first and a new turn begins, so a child's report still reaches its parent. If the process exits or restarts instead, unread messages join the queue the resume submits, except a `--quiet` alert, which goes back to the coordinator because it may not start a turn. `TranscriptAttachment.userPrompt` renders a human `queued_command` as the user's message, between the replies it split.

### Withdrawing a mid-turn message — `cancel_async_message`

A `next` message can be withdrawn until the model takes it in. The user line has to carry a `uuid`, which the request then names:

```json
{"type":"user","uuid":"a383b9a3-…","message":{…},"priority":"next"}
{"type":"control_request","request_id":"c-1","request":{"subtype":"cancel_async_message","message_uuid":"a383b9a3-…"}}
```

Measured on **2.1.304** with Plume's flags, in a turn of `sleep 8` then `sleep 1`, with the message sent 1 s into the first sleep:

| withdrawn | reply | what happened |
|---|---|---|
| 1 s later, during the sleep | `{"cancelled": true}` | `command_lifecycle` `queued`, then `cancelled`. The model never saw the message, the turn answered `DONE` alone, and the transcript has no trace of it. |
| 0.5 s after the next `requesting` | `{"cancelled": false}` | `command_lifecycle` `started` had come with that `requesting`. The model answered `PINEAPPLE\nDONE`, and `completed` came just before the `result`. |

The reply is the race's answer: `true` means the message is gone, `false` means the model already has it. The binary describes `cancelled: false` as "not in the queue (already dequeued or never enqueued)". A message with a `uuid` also draws `command_lifecycle` events (`queued`, `started`, `completed`, `cancelled`) keyed by `command_uuid`. Plume does not read them yet.

**What Plume does with this.** Every delivering message carries a `uuid`, and its chip keeps Edit and Remove. Both send the request and show the chip as withdrawing. On `true`, Remove drops the message and Edit puts its text in the composer, as editing a queued message does. On `false` the chip says Claude already has it, until the `requesting` that carries it clears the chip. A withdrawal that empties the list while a `result` is held ends that turn at once. A quota alert whose watch ends, or that a newer one replaces, is withdrawn the same way and dropped (`rewriteUnreadHostMessages`). Never use `interrupt` with `cancel_queued` for this: it ends the turn and can stop background subagents.

### Approving a plan with feedback

There is no allow-with-message on this wire, and no plan-specific allow field. The documented allow surface is `updatedInput` and `updatedPermissions` and nothing else, and `ExitPlanMode` declares **no input fields at all** — it reads the plan from `planFilePath` — so an extra key on `updatedInput` is discarded with no diagnostic. Feedback therefore cannot ride the permission response.

Plume sends the approval unchanged and follows it with an ordinary user turn:

```json
{"type":"control_response","response":{"subtype":"success","request_id":"<id>",
 "response":{"behavior":"allow","updatedInput":{ …the request's own input, unchanged… }}}}
{"type":"control_request","request_id":"<n>","request":{"subtype":"set_permission_mode","mode":"auto"}}
{"type":"user","uuid":"…","message":{"role":"user","content":[{"type":"text","text":"<the typed feedback>"}]},"priority":"next"}
```

While a turn runs, the user line goes out at once as a `next` line, whatever "Deliver queued messages" says. It carries only the feedback: messages already queued stay queued and follow the setting. The main agent reads the note just after the `ExitPlanMode` result, as it starts on the plan; a subagent's plan never sees it. Blank feedback sends no third line.

## Interrupt

```json
{"type":"control_request","request_id":"int-1","request":{"subtype":"interrupt"}}
```

Answered with `{"still_queued":[…]}`, and the in-flight turn stops and emits its `result`. Verified mid-count: output truncated and the process stayed healthy for the next turn. **Prefer this to signals** — it keeps the process alive, where SIGTERM exits 143 and abandons the turn. Add `cancel_queued: true` to also drop queued messages.

**An interrupt does not stop a `next` message that the model has not read.** The CLI runs it as a turn of its own after the interrupted turn's `result`. For a quota alert that would wake an agent the user just stopped, so `HeadlessSession.interrupt` first sends `cancel_async_message` for each delivering message that only another agent or Plume wrote, and then the interrupt. The CLI reads its input in order. A withdrawn message goes back to the coordinator, which holds it for the user's next message. If the reply is `false` and a `requesting` then starts a turn that carries only such messages, Plume interrupts that turn too. The mark that does this expires `deliveryGrace` after the interrupted turn ends, since a `false` can also mean the interrupted turn itself read the message, and a later turn must not be stopped for it. Messages from the user or the parent session are left alone and still run. `cancel_queued` would drop those as well, so Plume never sends it.

Only the Stop button sends an interrupt. Send-now writes into the running turn instead — see "A message mid-turn" — because an interrupt can also stop background subagents.

Sent between turns while a background subagent runs, it kills that subagent instead: `task_updated` (`status: "killed"`), a `task_notification` with `status: "stopped"`, the reply, and the subagent's `[Request interrupted by user for tool use]` line. **No `result` follows**, because no turn was running. Verified on 2.1.280.

## Background subagents between turns

An `Agent` call with `run_in_background: true` returns at once, and the main turn ends with its `result` while the subagent works on. The subagent keeps streaming on the same stdout:

- `assistant` and `user` envelopes carrying `parent_tool_use_id` (the spawning call's id). No `stream_event` deltas and no `result` of their own.
- `system` events: `task_started`, `task_progress`, `background_tasks_changed` (the live list), `task_updated` and `task_notification`.

When the subagent finishes, its `task_notification` wakes the main agent: a fresh `system/init`, then a main-thread turn (envelopes with `parent_tool_use_id: null`) that ends in its own `result`. So only an envelope with no parent may mark a main turn as started. `HeadlessSession` reads it that way; a subagent's envelope opening one would never see a `result` close it. The woken turn's `system/status` `requesting` arrives about 0.1 s after the notification and seconds before its first envelope, and in the recorded runs only the main thread sent that event. `HeadlessSession` starts the turn there too.

## The live background-task list

`background_tasks_changed` carries the CLI's whole list of running background tasks, not only subagents. A backgrounded `Bash` and a `Monitor` both appear in it. Measured against **2.1.292** with the flags above, in a trusted directory: one turn started `sleep 40` with `run_in_background` and a `Monitor` on a `date` loop, then ended. The sleep finished between turns, and a later turn stopped the monitor with `TaskStop`.

```
{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b5b6p3ipm","run_id":"0muyhepps-9ba3eac4","task_type":"local_bash","description":"Sleep in background"}]}
{"type":"system","subtype":"task_started","task_id":"b5b6p3ipm","run_id":"0muyhepps-9ba3eac4","tool_use_id":"toolu_01F1…","description":"Sleep in background","is_backgrounded":true,"task_type":"local_bash"}
{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b5b6p3ipm",…},{"task_id":"bmzg7xfjs","run_id":"0muyheqxb-d628cb7a","task_type":"local_bash","description":"clock"}]}
… the turn ends with its `result`; 39 s later, between turns:
{"type":"system","subtype":"task_updated","task_id":"b5b6p3ipm","patch":{"status":"completed","end_time":1791400210755}}
{"type":"system","subtype":"task_notification","task_id":"b5b6p3ipm","tool_use_id":"toolu_01F1…","status":"completed","output_file":"…/tasks/b5b6p3ipm.output","summary":"Background command \"Sleep in background\" completed (exit code 0)"}
{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"bmzg7xfjs",…}]}
… TaskStop on the monitor:
{"type":"system","subtype":"task_updated","task_id":"bmzg7xfjs","patch":{"status":"killed","end_time":1791400236793}}
{"type":"system","subtype":"task_notification","task_id":"bmzg7xfjs","status":"stopped","summary":"clock"}
{"type":"system","subtype":"background_tasks_changed","tasks":[]}
```

Every event also carries `uuid` and `session_id`. What the run showed:

- **The list is the whole membership, sent on every change.** It arrives before `task_started` on a launch and after `task_notification` on an end, and fires between turns as readily as during one. An empty `tasks` array means nothing runs.
- **`task_id` is the id the tool's `tool_result` announces.** `Command running in background with ID: b5b6p3ipm.` and `Monitor started (task bmzg7xfjs, …` name the same ids `BackgroundTaskResult.parse` extracts, so a transcript entry and a list entry match by id.
- **A `Monitor` reports `task_type: "local_bash"`, the same as a backgrounded `Bash`.** The list cannot tell them apart; `task_started.tool_use_id` or the transcript can. The binary's other task types include `local_agent`, `remote_agent`, `in_process_teammate`, `local_workflow`, `monitor_mcp` and `dream`.
- **A Monitor event emits no `task_*` event.** Each event wakes a main-thread turn (`system/init`, then a `result`), and the list does not change.
- **The CLI exiting sends nothing.** A second run started `sleep 120` in the background, ended its turn, and then took a SIGKILL. Stdout closed with no further event. The `sleep` survived as an orphan of the dead CLI, so nothing on the wire can report it after that.

`HeadlessSession` therefore treats the list as the source of truth for its tab's background tasks, and clears them when its process exits.

**The list names no output file, but every `Bash` and `Monitor` task has one.** The CLI writes a task's output to `<tmp>/claude-<uid>/<project key>/<session id>/tasks/<task id>.output`, where `<tmp>` is `/private/tmp` unless `CLAUDE_CODE_TMPDIR` moves it and the project key is the transcript's folder name. A subagent's tasks write to the main session's folder too. The `Bash` acknowledgement names the path (`Output is being written to: …/tasks/b5b6p3ipm.output.`), and so do a `task_notification`'s `output_file` and a transcript `<task-notification>`'s `<output-file>`, but the `Monitor` acknowledgement and a stopped monitor's notification name none. Checked on **2.1.352** against real transcripts: each `Monitor` whose session folder still held that run's files had its `.output` there. The system's `/tmp` cleanup removes old files later, so a path can name a file that is gone. `BackgroundTaskScanner` keeps, per session id, the newest folder a transcript names, so a fork never borrows its parent's folder. `BackgroundTaskOutput.tasksDirectories` lists the candidate folders: that named folder, then the default folder for the transcript's current key and session, computed whether or not it exists yet. `BackgroundTaskTracker.inFlight` gives each entry its candidate files, best first: the path its own acknowledgement named, then `<folder>/<id>.output` for each folder. A workflow gets no derived path, and nor does a `monitor_mcp` task, whose output location is unmeasured, so it is reachable only through a path the transcript names. The info pane opens the entry in `BackgroundTaskOutputOverlay`, whose store picks the first candidate that exists, off the main actor, and checks again on each read until one does. Its "Open in Terminal Tab" runs `tail -F` on the file the store found, or else the first candidate. `-F` waits for a file that isn't there yet and follows one that is replaced.

**An entry names the subagent that launched it.** Measured on **2.1.349**, a foreground subagent ran a backgrounded `Bash` and a `Monitor`, and both entries carried two fields the earlier run lacked:

```
{"task_id":"bqkainu9p","run_id":"…","task_type":"local_bash","description":"probe sleep","start_time":1797445400095,"parent_task_id":"a2092756af6ecac4b"}
```

- `start_time` is milliseconds since the epoch.
- `parent_task_id` is the launching subagent's `task_id`, which is also its `agentId` and the `<id>` of its `subagents/agent-<id>.jsonl`. It is absent when the main thread launched the task. The CLI's own schema says the parent may be a foreground or already-ended agent, which never appears in the list, so treat an id that names no known subagent as no parent. `HeadlessSession` carries it onto `BackgroundTaskTracker.Entry.parentAgentID`, and the info pane nests the task under that subagent's row.
- The main transcript never records a subagent's calls, so a subagent's `Monitor` is named from its own `subagents/agent-<id>.jsonl`: `TranscriptStore` reads the subagent's `Monitor` call whose `tool_result` announces the entry's `task_id`, and `BackgroundTaskTracker` takes the kind and description from it. This names a listed entry only; it never adds one.
- When a foreground subagent ends, the CLI kills the background tasks it started, and the list drops them.

A background `Agent` appears in the list as `local_agent`, before the `result` of the turn that launched it. Measured on **2.1.296** with Plume's flags: the list named the agent 1.0 s before the `result`, and the subagent's first envelope came 1.3 s *after* it. The transcript scan cannot be relied on to see the subagent by then, so `HeadlessSession` reports the list's subagents to `StatusEngine.setLiveSubagentActivity`, and a turn ending with one listed reads `waitingOnSubagents` rather than `awaitingReply`. When the subagent finishes, the list drops it 0.06 s before the woken turn's `status` `requesting`. The session holds that drop for a short grace between turns, so the gap never reads as a finished turn.

## Workflow runs on disk

A `Workflow` call launches a run in the background. Its files sit beside the session transcript, in a layout nothing documents. This is how it looked on **2.1.325**, from a two-phase, three-agent run:

- **The call's line names the run.** The tool_result text says `Workflow launched in background. Task ID: wij583rwd …`, and the line's structured `toolUseResult` carries `{"status":"async_launched","taskId":"wij583rwd","taskType":"local_workflow","workflowName":"fixture-demo","runId":"wf_2ee2eca6-562","summary":"…","transcriptDir":"…","scriptPath":"…"}`. The call's own `input` carries `script`, `scriptPath` or `name`.
- **`<session>/subagents/workflows/<runId>/`** holds an `agent-<id>.jsonl` and an `agent-<id>.meta.json` per agent. The sidecar's `agentType` is always `workflow-subagent`, `description` is the agent's label, and `workflowPhase` its phase.
- **`journal.jsonl` in the same directory is the live record.** It holds `{"type":"launched"}`, then `{"type":"started","agentId","label","phase","key"}` as each agent starts and `{"type":"result","agentId","result",…}` as each returns.
- **`<session>/workflows/<runId>.json` appears when the run ends.** It holds `status` (`completed`), `workflowName`, `summary`, `taskId`, `agentCount`, `phases` (`[{title, detail}]`) and a `workflowProgress` per agent.
- **`<session>/workflows/scripts/<name>-<runId>.js` is the script.** It opens with `export const meta = { name, description, phases: [{ title, detail }] }`.
- **The end also reaches the parent** as a `<task-notification>` naming the run's `taskId`, with `<status>completed</status>`.

`WorkflowRunReader` reads this layout, and `TranscriptStore` publishes each run apart from the tab's subagents. Phase order comes from the run record, then the script's `meta`, then the order the journal first names each phase. An agent the journal started before its file exists shows as working. If a run's directory is missing, the reader shows nothing extra and the call renders as a plain tool row; on a live tab, a watch on the run's journal path reads it once the directory appears. Only a known record status settles a run (`completed`, a failure, or a stop). An unknown one leaves the run going, so a changed layout keeps it watched. A run that neither a notification nor a run record settles reads as interrupted 30 minutes after its last write to the journal, the directory or an agent file, since a CLI killed mid-run writes neither. On a headless tab, that cap does not apply while the CLI's live task list names the run's `taskId`, because one agent's long tool call writes nothing for as long as it runs. `WorkflowRunCache` keeps each tab's reads. For a minute after a run settles, it still watches and stamps each agent's transcript and sidecar, since an agent's last write can land after the record. After that, only the run's directory, journal, record and notification are checked.

## Other host-to-CLI control requests

Read from the CLI's own dispatcher; `interrupt`, `set_permission_mode` and `set_model` were exercised, the rest are listed as available:

| subtype | payload | effect |
|---|---|---|
| `set_permission_mode` | `mode` | Sets the mode outright — no Shift+Tab cycling |
| `set_model` | `model` | Switches model mid-session |
| `remote_control` | `enabled`, `name` | Publishes the conversation to claude.ai/code — see below |
| `set_max_thinking_tokens` | | Thinking budget |
| `set_cwd` | `path`, `trust_accepted`, `trusted_directory` | Moves the working directory — see below |
| `get_settings` / `update_settings` | | Read and write session settings. `get_settings` also names the model a launch runs — see "What a new chat starts on" |
| `rewind_files` | `dry_run` | Undo file changes |
| `generate_session_title` | `description` | Ask the CLI to title the session — see below |
| `get_context_usage` | `detail` | What fills the context window, by category — see below |
| `mcp_message` | `server_name`, `message` | Host-provided MCP servers |
| `hook_callback` | `callback_id`, `input` | In-process hooks, no shell scripts |

`set_permission_mode` and `set_model` replace what Plume does today by pasting `/model` or sending Shift+Tab.

**Probe an untried request against the real binary before designing around it.** A short Python harness spawns `claude -p --output-format stream-json --input-format stream-json --verbose`, sends `initialize`, then the request under test. Probe the failure modes too, not only the happy path, and record what you find here with the CLI version. `generate_session_title` below came out of one such probe.

**Every message id sent to the CLI comes from the transcript.** The chat's optimistic rows carry Plume's own ids, such as `plume.optimistic.first-message`, which the CLI has never seen. Sent as `last_seen_user_message_uuid`, it gets `rewind_conversation` refused as `stale_target`. Gate any id-taking action on `Transcript.messages` containing the id, and log the CLI's own refusal reason.

Two more were measured against 2.1.280 and are used by Plume: `side_question` and `rewind_conversation`.

## Side questions — `side_question`

Serves `/btw`. The CLI has no `btw` command in its `initialize` list — sending the literal text is a visible no-op, the same situation as `/rc` — so Plume supplies the command and intercepts it.

```json
{"type":"control_request","request_id":"sq-1",
 "request":{"subtype":"side_question","question":"what model are you?"}}
```

A `control_request_progress` line always arrives first, then the answer:

```json
{"type":"system","subtype":"control_request_progress","request_id":"sq-1","status":"started", ...}
{"type":"control_response","response":{"subtype":"success","request_id":"sq-1",
 "response":{"response":"…","synthetic":false}}}
```

Measured behaviour:

- It **reads** main context — it recalled a codeword set in an earlier main turn.
- It **writes nothing**. Transcript line count was unchanged across two side questions, so there is no branch to read one back from. This is why Plume holds them in memory on `HeadlessSession` and does not persist them.
- It **does not chain**: a second side question could not see the first.
- It works **mid-turn**. Fired during a live 3-tool-call turn, it answered in 1.3s and the main turn then completed normally and correctly.

## Rewinding — `rewind_conversation`

Cuts the conversation back to just before a message so it can be asked again. This is what Plume's "Roll back to here" uses, on a reply: it targets the user message that followed the reply.

```json
{"type":"control_request","request_id":"rw-1",
 "request":{"subtype":"rewind_conversation",
            "target_message_uuid":"…","last_seen_user_message_uuid":"…"}}
```

`last_seen_user_message_uuid` is required in practice: omit it and the CLI refuses with `stale_target`, since a target chosen against a conversation that has moved on would cut in the wrong place.

A success carries `prefillText` — the target's own text, for putting back in the composer — and `precedingAssistantUuid`. A refusal is **not** an error response: it is `{"rewound": false, "reason": "…"}`. Known reasons: `commands_queued`, `prompt_pending`, `turn_running`, `target_not_found`, `stale_target`, `unseen_later_turn`, `poll_tool_result_target`, `target_splits_tool_call`, `delivered_poll_events_in_range`, `persist_failed`, `state_changed`.

**It deletes nothing.** Measured twice, including once with a scrubbed environment: the file stayed the same length through the rewind, the prefix was byte-identical, no uuids were removed, and the abandoned prompt stayed on disk. Later turns append.

**The new tip has no row of its own.** A rewind appends one `{"type":"last-prompt","rewound":true,"leafUuid":…}` row and nothing else; in a measured run its `leafUuid` named the reply being rolled back to. The row has no `uuid`, so a tree walk from the file's last uuid'd row still lands on the cut-off branch until the next turn appends under the new tip. Plume applies the cut itself from the success response: `HeadlessSession.rewoundBeforeMessageID` and `Transcript.rolledBack(before:)`. Measured against 2.1.289.

**It cannot switch branches.** Rewinding onto a message on an already-abandoned branch answers `target_not_found` *even though that uuid is still in the file*: the file is append-only but the CLI's in-memory chain is not. Rewind is a one-way ratchet backward along the current path, not navigation.

## Forking — `--fork-session` and `--resume-session-at`

The second way to branch, and what Plume's "Fork to a new tab" uses. Unlike a rewind it leaves both conversations live.

```
claude -p --resume <old-id> --fork-session --session-id <new-id> --resume-session-at <message-uuid>
```

- `--fork-session` writes a **new `.jsonl` under a new session id**, copying history verbatim with uuids preserved. The original file is untouched.
- `--session-id` lets the host choose the fork's id up front, so a tab can record it before the process exists.
- `--resume-session-at` resumes only up to a given entry. Leaving it out forks the whole conversation, and that works while the source is mid tool call: a child session forks its parent from inside the parent's `start_session` call this way.
- `--resume-session-at` cuts at the entry it names. Cut at the **parent** of the message being redone, not the message itself — cutting at the message keeps it, and the fork opens on two consecutive user turns.
- **A cut must name a row on the live branch.** A uuid on an abandoned branch, a uuid the file lacks and a made-up one all exit 1 with `No message found with message.uuid of: <uuid>` on stderr, and write no file. The CLI walks only the branch the file's tip hangs from.
- **A cut inside a tool call is accepted, but breaks the fork.** Cutting at an assistant `tool_use` row starts the fork, which then reads that call's result as "Tool result missing due to internal error". There is no `target_splits_tool_call` refusal here; that is a rewind reason only. Cut at a user row with no call open after it: a prompt, or the `tool_result` that answered the last open call.
- **Every row on the stream carries its transcript `uuid`.** A main-thread `user` row with a `tool_result` has the same `uuid` as in the file. The prompt a host sends with a `uuid` is written under that `uuid`, and the turn's first `assistant` row names it as `user_message_uuid`; a fork cut at it is accepted. A prompt sent without a `uuid` gets one the stream never reports, and `user_message_uuid` is absent, so Plume sends a `uuid` with every turn it starts. That is enough to know a cut point live, without reading the file.

Probed against 2.1.321 with `claude -p --model claude-haiku-5-5 --resume <id> --fork-session --session-id <new> --resume-session-at <uuid>`, on a session that ran `echo hi` through Bash and then replied. Cutting at the prompt row gave a fork that saw only the request. Cutting at the `tool_result` row gave a fork that knew `echo hi` printed `hi` and had not yet replied.

**`--resume-session-at` is undocumented**: the CLI parses it but `claude --help` does not list it, so an upgrade can withdraw it without warning. That is why forking is the secondary path and `rewind_conversation` is the default. Companion hidden flags: `--resume-drops-turn`, `--rewind-files`, `--reply-on-resume`.

`--resume` accepts only a session id; passing a message uuid fails with `No conversation found with session ID`. `fork_conversation` on the control plane is a *cloud* mechanism — it needs a Remote Control sdkUrl and answers `{"forked":false,"reason":"unsupported"}` locally.

**The fork owns its transcript path, and reads a file already there as proof the id is taken.** Starting with a file at `<new-id>.jsonl` — even an empty one — exits immediately with `Error: Session ID <uuid> is already in use`. Plume's own `FileWatcher` created the file it watched and killed every fork this way, which is why a transcript watch passes `createsFile: false` and polls for the file instead.

**A forked session writes nothing until its first turn produces content.** Plume forks with an empty prompt, so the process sits idle and no `.jsonl` exists until the user sends something. A missing transcript straight after a fork is the expected state, not a failed launch — and a tab that waits for one before enabling its composer can never get one.

**Resuming a session whose process is still running does not disturb the original.** Both processes stay alive and independent; measured across a fork with a per-second process watch.

## The host's own MCP server — `mcp_message`

Measured against 2.1.321. The host can serve MCP tools itself, over the control plane, with no process or socket of its own. Plume serves child sessions this way; `docs/child-sessions.md` covers the tools.

Name the server in `initialize`:

```json
{"type":"control_request","request_id":"plume-1","request":{"subtype":"initialize","hooks":{},"sdkMcpServers":["plume"]}}
```

The CLI then speaks JSON-RPC to it, one message per control request:

```json
{"type":"control_request","request_id":"…","request":{"subtype":"mcp_message","server_name":"plume","message":{"method":"tools/list","jsonrpc":"2.0","id":1}}}
```

- **The sequence is `initialize`, `notifications/initialized`, `tools/list`, then a `tools/call` per use.** The first three arrive about 0.3 s after the host's own `initialize`, before the CLI has replied to it. Answer them whatever state the handshake is in.
- **Reply with the JSON-RPC message under `mcp_response`:**

  ```json
  {"type":"control_response","response":{"subtype":"success","request_id":"…","response":{"mcp_response":{"jsonrpc":"2.0","id":1,"result":{…}}}}}
  ```

  A notification has no id and takes no JSON-RPC reply, but the control request still needs an answer: send `"response":{}`.
- **Plume serves `start_session`, `send_message`, `dismiss_task` and `close_session`** to each headless tab. A tabless subagent receives only `send_message`. `docs/child-sessions.md` documents each one.
- **In `tools/call`, `params.name` is the bare tool name** (`start_session`), and `params._meta["claudecode/toolUseId"]` carries the call's `tool_use` id. A tool's failure is a `result` with `isError: true`, not a JSON-RPC `error`, so the model reads the message.
- **The model knows the tool as `mcp__<server>__<tool>`**, and so does `can_use_tool`, which also carries `"mcp_server":{"name":"plume","source":"sdk"}`. Without a rule allowing it, every call asks like any other tool. Plume allows its own tools in the `can_use_tool` handler, except a `start_session` that starts a session in manual mode, or that would start one in bypass from a parent not in bypass, which it lets ask.
- **Plan mode does not stop an MCP call.** Probed against 2.1.321 in `--permission-mode plan`: `can_use_tool` still arrived for `mcp__plume__start_session`, and an `allow` ran it. Plume denies a `start_session` that starts a session or offers one there instead, with a message telling the model to exit plan mode (`PlumeMCPServer.decision`). A proposal (`own_initiative` without `proposal_id`) starts nothing without the user's click, so it is allowed.
- **The server's `instructions` reach the model**, but the tools themselves are deferred and load through ToolSearch, so the instructions must name each tool in full for the model to find it.
- **A `tools/call` may wait as long as the host likes.** Probed against 2.1.323 with a call left unanswered: the CLI sent no timeout and no cancel in 65 minutes of waiting. It emits a `tool_progress` event every 30 s while the call is pending. Plume's offer card relies on this to wait for the user.
- **An interrupt cancels the pending call with a JSON-RPC notification.** The CLI sends `mcp_message` with `{"method":"notifications/cancelled","params":{"requestId":<the tools/call id>,"reason":"AbortError: remote-cancel"}}`, answers the interrupt with `{"still_queued":[]}`, and writes its own `tool_result` ("The user doesn't want to proceed with this tool use. …") followed by `[Request interrupted by user for tool use]`. A late answer to the cancelled `mcp_message` is ignored without error. `PlumeMCPServer` cancels the matching call's task.

## MCP servers on the first turn

Measured against 2.1.325 on Haiku, with the user's own MCP servers and claude.ai connectors configured. **The first turn's `init` lists no MCP tools, but the connectors still work on that turn.** A message that arrives with the launch gets an `init` within about 0.25 s, before any server connects: `mcp_servers` reports every configured server as `pending`, and the claude.ai connectors are not listed at all. `tools` held 28 names and no `mcp__` entry. The next turn's `init` listed 282 tools, 251 of them `mcp__`, with 14 servers `connected` or `failed`.

The connectors reach the model through `ToolSearch` as they connect. On a turn-1 `init` with no MCP tools, "Search the Raindrop.io help docs …" called `ToolSearch` and then `mcp__claude_ai_Raindrop_io__search_help_docs`. "What is PLUME-454 about?", which names no service, called `ToolSearch` and then three `mcp__linear__*` tools. So the short list is a snapshot taken before the servers connect, not a missing capability.

The CLI's bundle names this behavior. A launch with streaming input, `ToolSearch` available and no `--mcp-config` gets the first-turn hold `lifted`, which does not wait for deferrable servers. **`CLAUDE_CODE_MCP_STARTUP_WAIT_MS` overrides it.** A positive value makes the first turn wait for the servers, up to that many milliseconds (`host_wait`), and `0` keeps the turn from waiting (`host_no_wait`). Set to 15000 or 3000, the first `init` arrived after about 2.7 s and listed all 282 tools. A message sent 15 s after the launch, with no variable set, also got the full list on turn 1.

Plume sets neither, since the tools work without the wait and the wait delays every first reply. The info pane's Tools section therefore shows the short list until the second turn.

## Context usage — `get_context_usage`

Feeds the context breakdown in the statusline's usage popover. Probed against 2.1.296 after `initialize`:

```json
{"type":"control_request","request_id":"r2",
 "request":{"subtype":"get_context_usage","detail":"summary"}}
```

`detail` must be `summary` or `full`. Plume sends `summary`. The reply:

```json
{"type":"control_response","response":{"subtype":"success","request_id":"r2","response":{
  "categories":[{"name":"System prompt","tokens":2145,"color":"promptBorder","kind":"used"},
                {"name":"System tools (deferred)","tokens":26459,"isDeferred":true,"kind":"deferred"},
                {"name":"Autocompact buffer","tokens":33000,"kind":"buffer"},
                {"name":"Free space","tokens":231330,"kind":"free"}, …],
  "totalTokens":35670,"maxTokens":300000,"rawMaxTokens":300000,
  "autocompactSource":"settings","percentage":12,"gridRows":[…]}}}
```

- `kind` is `used`, `deferred`, `buffer` or `free`. The `used` categories sum to `totalTokens`.
- `ContextUsageBreakdown` reads `name`, `tokens`, `kind` and `isDeferred`, and ignores everything else, including `gridRows` and `color`.
- The popover lists every category except `free` and `deferred`. Free space restates the meter's remainder, and deferred tools are not loaded into context.
- `HeadlessSession.requestContextUsage()` sends the request each time the popover opens, never on a timer. The last reply stays cached in `contextBreakdown` meanwhile.
- An error reply, or a reply with no readable category, clears `contextBreakdown`, and the popover shows no breakdown.

## Account usage — `get_usage`

Feeds the credit and Fable readings in the sidebar's quota row and the statusline. **The request is marked experimental**, so `ClaudeUsageRequest` decodes every field as optional. A reply Plume doesn't recognise is a failed poll: the last readings stay, and the next poll backs off. A reply saying usage is unavailable hides the credit and Fable readings with no failure shown. Verified against 2.1.328.

Plume never sends it to a chat's own process. `ClaudeUsageClient` launches a short-lived `claude -p --input-format stream-json --output-format stream-json --verbose`, through the login shell like every headless launch, writes two lines and ends the process when the reply arrives, when it exits, or after 30 seconds:

```json
{"type":"control_request","request_id":"initialize","request":{"subtype":"initialize"}}
{"type":"control_request","request_id":"usage","request":{"subtype":"get_usage","skip_behaviors":true}}
```

The CLI answers before any user message, so the request costs no inference. The reply, abridged:

```json
{"type":"control_response","response":{"subtype":"success","request_id":"usage","response":{
  "subscription_type":"team","rate_limits_available":true,"behaviors":null,"session":{…},
  "rate_limits":{
    "five_hour":{"utilization":37,"resets_at":"2026-11-18T23:30:00Z",…},
    "seven_day":{"utilization":64,"resets_at":"2026-11-22T03:00:00Z",…},
    "extra_usage":{"is_enabled":true,"monthly_limit":20000,"used_credits":4321,"currency":"USD","decimal_places":2,…},
    "limits":[{"kind":"weekly_scoped","percent":45,"resets_at":"…","scope":{"model":{"display_name":"Fable"}},…}, …],
    "spend":{"used":{"amount_minor":4321,"currency":"USD","exponent":2},"limit":{"amount_minor":20000,…},"enabled":true,"balance":null,…},
    "model_scoped":[{"display_name":"Fable","utilization":45,"resets_at":"…"}],
    …}}}}
```

- `utilization` and `percent` are 0–100. Amounts are minor units of `currency`.
- `ClaudeUsageParser` reads the 5h and 7d windows from `five_hour` and `seven_day` in `rate_limits`. `QuotaStore` keeps a newer stream reading if one arrived during the poll. The parser reads Fable from the `weekly_scoped` row of `limits[]` whose model is Fable, then falls back to `model_scoped[]` or `seven_day_overage_included`. It reads credit from `spend` or `extra_usage`.
- **A login that reports no usage gets `"rate_limits_available": false` and `"rate_limits": null`.** An API key, Bedrock, Vertex, or a login without the profile scope all do. Plume treats that as nothing to show, not as a failure, and asks again only hourly. Only that explicit `false` means unavailable; a reply missing `rate_limits` for any other reason is a failed poll.
- A refusal arrives as an error-shaped response (below).
- The run takes `--no-session-persistence`, `--strict-mcp-config` and `--settings '{"disableAllHooks":true}'`, and runs in `usage/` under Plume's Application Support folder. Without a user message the CLI writes no transcript even without the first flag (checked against `~/.claude/projects`), but the user's `SessionStart` hooks do fire, and MCP servers would start, so the run turns both off.
- `LoginShellCommand.childEnvironment(removing:)` drops `CLAUDECODE` and `CLAUDE_CODE_CHILD_SESSION`, so a Plume launched from inside Claude Code doesn't pass that session's markers on.

`ClaudeUsagePoller` polls every 20 minutes, with a doubling backoff after a failure, capped at an hour, and hourly for a login that reports no usage. While a 5h or 7d window is full, or the account is using overage, the end of any Claude turn polls too, at most every 2 minutes, since credits are being spent then. The Settings ▸ Agents toggle turns it off.

The poll also checks Claude Code’s cached `tengu_rate_limit_promo_notices` in `~/.claude.json`. The notice gives a multiplier and a Pacific deadline without a year. Plume accepts a deadline within the next 31 days and remembers when it first saw the notice. A missing, unrecognized or expired notice hides the promotion without affecting the usage reading.

For Claude’s 5h and 7d windows, Plume subtracts the window length from the reset time. If the window began before Plume saw the notice, it shows no promotion. If the window ends after the deadline, Plume says “Up to” and omits the notch. Otherwise the notch marks the normal limit. A full window shows neither the notch nor the message.

## Session titles — `generate_session_title`

Verified first-hand against 2.1.276 and 2.1.280.

**Claude Code auto-titles the interactive TUI. A headless conversation may not get an `ai-title` line on its own** — a sample of 87 recent headless (`entrypoint: sdk-cli`) transcripts had one on only 26, with no guarantee it will appear on the rest — which is why `SessionJSONLReader` falls back to the first user message, and why Plume asks for a title explicitly rather than waiting for one to show up.

```json
{"type":"control_request","request_id":"plume-7","request":{
  "subtype":"generate_session_title",
  "description":"Help me add OAuth2 login with Google to my Flask app."}}
```

**`description` is required and must be a string.** Omitting it is refused outright:

```json
{"subtype":"error","request_id":"plume-7","error":"generate_session_title: description must be a string"}
```

The title is generated from `description`, *not* from the conversation — the CLI does not read the transcript to write it. So the caller chooses what the title describes. A success:

```json
{"subtype":"success","request_id":"plume-7","response":{"title":"OAuth2 login with Google in Flask"}}
```

**The request is answered mid-turn without disturbing the turn.** `generate_session_title` rides the control plane, which is answered independently of whatever turn is running on the conversation plane. Against 2.1.280, a title request sent in the same breath as the first user turn was answered while that turn was still streaming, and the turn finished exactly as if it had not been asked at all.

**When the CLI does write an `ai-title` line for a session, only the first one lands in the transcript.** Asking again returns a new title in the control response, and the transcript keeps the original — measured by titling one session twice and finding two identical `ai-title` lines against two different replies. So the control response is the authoritative delivery path, not a shortcut past the watcher's debounce: a re-title reaches the UI only because `HeadlessSession` applies the reply itself.

`TitleStore` ranks each tab's title by `TitleSource` — `fallback` < `transcript` < `reply` — and only accepts a title whose source ranks at or above the one already recorded. This matters because `AgentTitleMonitor` gets re-watched (a relaunch, `EnterWorktree` relocating the transcript, an unarchive) and re-reads the transcript's `ai-title` fresh on every watch; since that line stays frozen at the first title, a re-watch after a reply has retitled the tab would otherwise clobber it right back to the stale first title. Ranking, not the watcher's own dedup, is what stops that.

**An empty `description` is answered with `{"title": null}`**, not an error. So a decline and a failure are distinct — null means the CLI had nothing to work with, an `error` subtype means the request was malformed — and neither ever yields a bad title string. Plume treats both the same way: keep whatever the tab is already called.

`SessionTitleRequester` decides when to ask, since every request is a model call: once as soon as the opening message reaches the agent, and again when a plan file names the work better than the opening message did. Never on the terminal transport, whose TUI titles itself.

## Remote Control — `remote_control`

Verified first-hand against 2.1.261.

**`/rc` is not reachable as a slash command here.** The CLI's `remote-control` command renders an interactive TUI component and ships no non-interactive variant, unlike `/usage`, `/advisor` and `/autocompact`, which each pair theirs with a `supportsNonInteractive` definition. An `initialize` handshake in this repo returns 76 commands and neither `rc` nor `remote-control` is among them. Sending the literal text does nothing. The control request is the only route, and Plume serves `/rc` itself (`PlumeSlashCommand`).

Enable:

```
{"type":"control_request","request_id":"<n>","request":{"subtype":"remote_control","enabled":true,"name":"laptop"}}
```

The reply carries the bridge:

```json
{"session_url":"https://claude.ai/code/session_01A…","connect_url":"https://claude.ai/code?environment=",
 "environment_id":"","bridge_epoch":1,"bridge_session_id":"cse_01A…"}
```

- **`session_url` is the link that works.** `connect_url` names an environment, which a session hosted on this Mac does not have — it arrives as a bare `https://claude.ai/code?environment=`. `bridge_session_id` is the same id as `session_url`'s with `cse_` in place of `session_`.
- `work_secret` and `reattach_session_id` select the worker-credential path, where a host that already owns a cloud session attaches this process to it as a worker. Omitting them authenticates the bridge as the user's own account, which is what the TUI's `/rc` does. Sending a secret with nothing to reattach to is refused.
- `bridge_epoch` increments per connect, so it tells a stale event from a live one.
- Since 2.1.348 the reply also carries `keeps_session_on_exit`, observed `false`. Plume ignores it.

Live state arrives on the **conversation** plane, not the control plane:

```
{"type":"system","subtype":"bridge_state","state":"ready","uuid":"…","session_id":"…"}
{"type":"system","subtype":"bridge_state","state":"connected","bridge_epoch":1,"uuid":"…","session_id":"…"}
```

Order on connect is `ready` (**carrying no `bridge_epoch`**), then the control response, then `connected`. Observed states are `ready`, `connected`, `reconnected`, `attach`, `failed` and `policy_disabled`; `failed` and `policy_disabled` carry a `detail`.

**Disconnecting emits no `bridge_state` at all** — `{"subtype":"remote_control","enabled":false}` is answered with a bare success carrying no `response` object, so the request itself is the only record of what happened. Re-enabling while already connected is idempotent and returns the live bridge.

**`claude -p` never starts a bridge on its own.** Claude Code has a user-scope setting, `remoteControlAtStartup`, set through `/config`; a repository's settings cannot turn it on. With it on, a stream-json process still waits for the host to send `remote_control`. Measured against 2.1.348.

The `initialize` reply reports the setting, with four related fields. Measured against 2.1.348, with the setting on:

```json
"remote_control_available":true,"remote_control_auto_enable":true,
"remote_control_auto_connect_default":false,"remote_control_auto_on_by_default":false,
"ide_rc_auto_enable_gate":true
```

With the setting off, only `remote_control_auto_enable` changes, to `false`. Plume reads that one field (`ClaudeRemoteControlDefault`). The other four stayed the same across both runs, and Plume ignores them.

`remote_control_work_secret` is a CLI-originated request for a fresher worker credential. It never fires when the host sends no `work_secret`; Plume answers it with a bare success regardless, since dropping a control request leaves the CLI waiting on its timeout.

A bridge dies with its process, so Plume persists an intent instead: `TaskTab.remoteControlIntent` (`on`, `off`, or nil when nobody has chosen) and `remoteControlName`. Turning Remote Control on or off records the choice. Only an unrecoverable failure records `off`, so a resume doesn't retry it: a `bridge_state` of `policy_disabled`, or an error reply to the user's own `remote_control` request. An error reply records `off` only if it answers the latest `remote_control` request the session sent, so a late reply never overwrites a newer choice. An enable Plume sends on its own, at launch or to follow Claude Code, records nothing when sent. A success reply to it records `on`, if it answers the latest `remote_control` request, so a user's later choice wins. An error reply to it records nothing, because the failure may be transient: a tab with no intent stays without one, and a tab already `on` retries on the next resume. A `bridge_state` of `failed` records nothing, because the CLI may recover and a resume retries if the process exits. A process exit records nothing, and Start Fresh clears both. A closed session, or one replaced by Start Fresh, no longer writes the intent. A session stopped for a restart keeps writing it until the resumed session takes over, so a toggle in that gap is kept, but no reply from the stopping process counts as an answer to the latest request. Every headless launch sends `remote_control` right after `initialize` when the intent is `on`. When it is nil, Settings ▸ Agents ▸ "Remote Control for new sessions" decides for a new conversation, a fork and an agent-started child session included. "On" sends `remote_control` right after `initialize`. "Off" never does. "Follow Claude Code", the default, waits for the `initialize` reply and sends `remote_control` only if `remote_control_auto_enable` is `true`. If the user turns Remote Control on or off before that reply, the user's choice wins. A bulk toggle's off counts too: it reaches every live Claude Code session, even one that reads off. A reply that says `false`, or lacks the field, leaves the intent nil. The last value any reply reported, the usage poller's own `claude -p` included, is kept in user defaults so Settings can show it beside "Follow Claude Code". A resume never takes the setting, and an `off` intent always wins. A fork or child tab starts with no intent, so it takes the setting. While the process is exited, the info pane row and the task context menu show an `on` intent as on, and turning it off there writes `off` to the tab. The bulk toggles, for every agent in a task or for an agent and its children, count such a tab as on, and turning them off writes `off` to it too. `/rc` on such a tab writes `off` the same way. Only a headless tab counts; a terminal tab's TUI owns its own Remote Control. A restart or relaunch of a session whose bridge is on, on a tab with no intent (after Start Fresh, say), writes `on` to the tab first, so the resume reconnects.

## Additional directories — `--add-dir`

Probed against 2.1.304 unless marked *(binary)*, which means read from the embedded schemas and never exercised.

**Plume passes one `--add-dir=<path>` per path.** The flag is variadic, so the bare form `--add-dir A` takes every following word up to the next flag. `--add-dir A B --effort low` parses as two directories and a flag, but a following positional prompt is swallowed: `claude -p --add-dir /x hi` fails with "Input must be provided either through stdin or as a prompt argument". The `=` form binds exactly one value and ends the option, so `claude -p --add-dir=/x hi` runs the prompt. Measured against 2.1.304. `HeadlessCommand.addDirectoryArguments` builds it for both transports. The terminal transport needs it most, since its argv ends with the first message.

**`system/init` reports `additional_directories`**, an array of path strings. It lists the launch-time `--add-dir` paths as passed, in launch order, and is `[]` when none were passed. Folders granted inside a session are presumed to appear there too, but that is untested. Plume adopts any entry it did not pass into the tab's own list, and counts it as launched so the adoption takes no restart. A folder the user removed from the tab is never adopted again until they add it back, because a resumed session can go on reporting it. Paths are kept as given, with no symlink resolution: `/tmp/…` stays `/tmp/…` and does not become `/private/tmp/…`.

```json
"additional_directories":["/private/tmp/…/A","/tmp/…/B"]
```

- **A settings entry did not appear.** A `.claude/settings.local.json` `permissions.additionalDirectories` entry was missing from the list, in a scratch directory outside the repo. Whether the CLI loaded that setting there is unverified.
- **A missing folder is dropped silently.** `--add-dir=/nonexistent` launches normally and is simply absent from the list, so a deleted folder never stops a tab from launching. Measured against 2.1.304.
- **Resume does not restore them.** `--resume <id> --add-dir A` after a launch with A and B reports `["…/A"]`. `--resume <id>` alone reports `[]`. The `session_id` is unchanged, so the host must pass every directory again on each launch.

**`add_directory` is cloud-only** *(binary)*. Its payload carries a `mount_path` under `/uploads/`, and it needs `CLAUDE_CODE_ADDITIONAL_DIRECTORIES_CLAUDE_MD`. A local session has no use for it.

**`register_repo_root {directory}` accepts only a strict subdirectory of the cwd or of a launch-time `--add-dir` root** *(binary)*. It replies `{directory}`.

**No control request removes a directory** *(binary)*. `removeDirectories` exists only as a permission-update type, and a launch-time directory stays until the process exits. Changing the set means relaunching with `--resume` and the new flags. `AdditionalDirectoryStore` waits for that until the session is idle: no turn, subagent, background task or side question running, a fork has finished its first turn (before then its id has no transcript to resume), and a rewind has had a turn since (before then the file's tip is still the abandoned branch). The wait never holds a message: one sent while the session is idle but for background work goes to the old process. One queued behind a running turn goes to the new process, because the restart fires at that turn's end, before the queue drains. When the last background task ends, the restart waits a further `subagentWakeGrace` for the `<task-notification>` turn it may wake. A message the CLI has not yet taken mid-turn also holds the restart; a forced restart resends it to the new process. The new process launches only once the old one has exited, so two processes never resume one transcript at once. Until then the old session stays registered, and a message sent in the gap queues for the new process. A restart that fails to launch stays pending and retries the next time the session goes idle.

A `remote_control` request written before the `initialize` reply is accepted: a probe that wrote it ahead of `initialize` itself got `success` for both. A restarted session can therefore re-enable Remote Control right after launch.

## Moving the session — `set_cwd`

Serves `/cd`, which Plume supplies and intercepts like `/btw` (`ChangeDirectoryCommand`). Measured against 2.1.348.

```json
{"type":"control_request","request_id":"c1",
 "request":{"subtype":"set_cwd","path":"../other"}}
```

**Send the path as typed.** The CLI expands `~`, resolves a relative path against its current folder, and follows symlinks. Every reply is `subtype: "success"` with a `status`, except a malformed request:

| `status` | payload | meaning |
|---|---|---|
| `ok` | `cwd`, `changed`, `transcript_relocated` | Moved. `cwd` is the realpath (`/tmp` becomes `/private/tmp`); `changed` is false when already there |
| `needs_trust` | `directory`, `trust_root` | The folder is untrusted. `directory` is its realpath. For a linked worktree, CLI 2.1.352 adds `trust_root`, the main checkout |
| `rejected` | `reason`, `message` | `not_found`, `not_a_directory`, `busy` (a turn is running), and others. `message` is a sentence for a person |

An empty `path` is an error-shaped response: `set_cwd: invalid request — path must be a non-empty string`.

**Accepting trust needs the directory echoed back.** Resend with `"trust_accepted": true, "trusted_directory": "<directory from needs_trust>"`. `trust_accepted` alone is an error-shaped response. On acceptance the CLI writes `hasTrustDialogAccepted` for the realpath into `~/.claude.json` itself, or for `trust_root` when the reply named one. Plume records the trust with `ClaudeTrustStore.grantTrust(to:)` first anyway, on the user's click, and the prompt names the folder that gets trusted: `trust_root` when there is one. A session started in a worktree can move to a sibling worktree or the main checkout this way; nothing about worktrees refuses a `set_cwd`.

A move emits `system/ui_invalidate` before the reply and `system/commands_changed` after it. If a turn has already run, a fresh `system/init` carrying the new `cwd` arrives before the reply.

**The transcript moves with the session.** The `.jsonl` relocates into the new folder's project directory and gains `{"type":"relocated","relocatedCwd":…,"sessionId":…}` rows, with no `uuid`. Later rows carry the new `cwd`. `EnterWorktree` and `ExitWorktree` write `relocated` rows too, and every kind repeats once per turn with the same path, so the chat draws a "Moved to" row only for one naming a folder the session isn't already in (`TranscriptParser`'s `applyRelocation`).

**A resume does not restore the move.** Resumed from the folder it was launched in, the CLI finds the session but starts there, and appends rows with the old `cwd`. Resumed from the moved-to folder, it starts there. Plume records the move on the tab (`TaskTab.movedDirectoryPath`, keyed by `movedDirectorySessionID`), and `AgentLauncher.claudeLaunchDirectory` resumes that session from the moved-to folder while it exists.

**`--resume <id>` finds the session from any folder.** Measured against 2.1.346 and 2.1.355, with the launch folder deleted. A transcript under another folder's project directory is found by id, resumed in place and not moved. The session starts in the folder it is resumed from, unless `EnterWorktree` left it in a worktree: then it returns to that worktree, and resuming from inside the worktree works too, as long as git still confirms it is one. So Plume resumes from the launch folder while it exists, and `claudeLaunchDirectory` falls back to the tab's current folder when it is gone. That fallback fails, with the worktree binding kept, in two cases. When the repository the worktree belongs to is deleted, the CLI reports `could not verify worktree <path> for this resume`. When a plain folder stands where the worktree was, it reports `This resume was started from inside <path>, a non-git directory`.

## How a turn ended — `terminal_reason`, limits and denials

Verified against 2.1.340. Every `result` carries these beside `subtype` and `is_error`; a plain completed turn reads:

```json
{"type":"result","subtype":"success","is_error":false,"stop_reason":"end_turn","terminal_reason":"completed",
 "permission_denials":[],"api_error_status":null, …}
```

- `stop_reason` is the API's, for the turn's last reply (`end_turn`, `tool_use`, `max_tokens`…).
- `terminal_reason` is the CLI's own reason for ending the turn. The values, read from the binary: `completed`, `blocking_limit`, `max_turns`, `api_error`, `model_error`, `image_error`, `aborted_streaming`, `aborted_tools`, `prompt_too_long`, `malformed_tool_use_exhausted`, `rapid_refill_breaker`, `hook_stopped`, `stop_hook_prevented`, `tool_deferred`, `background_requested`.
- `api_error_status` is the HTTP status of the API error that ended the turn, or null.
- `permission_denials` lists every call the CLI refused without the host answering — a deny rule, `dontAsk`, or the auto mode classifier — each `{"tool_name":"Bash","tool_use_id":"toolu_…","tool_input":{…}}`. The schema documents that shape; no real denial has been captured yet (below). A denial carries no reason, so it cannot tell a classifier refusal from a deny rule.

**There is no limit-reached `subtype`; `api_error: "usage_limit_reached"` names one.** Captured from 2.1.353 against a local server that answered 429 with the account's `anthropic-ratelimit-unified-*` headers, in the order they arrive. Real limit rows in transcripts from 2.1.346 and 2.1.353 carry the same error, status, `rate_limit_info` and text:

```json
{"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1797817564,"rateLimitType":"five_hour",
  "overageStatus":"rejected","overageDisabledReason":"out_of_credits","isUsingOverage":false,"unifiedWindows":{…}}}
{"type":"assistant","error":"rate_limit","is_api_error_message":true,"api_error_status":429,"api_error":"usage_limit_reached",
  "api_error_params":{"rate_limit_info":{…},"limit_kind":"session","plan_limit_line":"You've hit your 5-hour limit · resets 5:46pm (America/Los_Angeles)"},
  "message":{"model":"<synthetic>","stop_reason":"stop_sequence", …}, …}
{"type":"result","subtype":"success","is_error":true,"stop_reason":"stop_sequence","terminal_reason":"api_error",
  "api_error_status":429,"api_error_type":"rate_limit_error","api_error":"usage_limit_reached",
  "result":"You've hit your 5-hour limit · resets 5:46pm (America/Los_Angeles)", …}
```

A weekly limit reads the same with `rateLimitType: "seven_day"`, `limit_kind: "weekly"` and "weekly limit" in the text.

**A 429 alone is not a usage limit.** A 429 without those headers is the server throttling. Its `result` has no `api_error`, its text opens "API Error: Server is temporarily limiting requests (not your usage limit)", and its `rate_limit_event` is a bare `{"status":"rejected","isUsingOverage":false}`. Plume ignores that event and treats the turn as an early stop.

For a CLI that sends no `api_error`, Plume reads a usage limit from an `is_error` result with `api_error_status: 429`, or from an `is_error` result whose text names a limit while the stream's last `rate_limit_event` said `rejected` and overage could not take over (`QuotaStore.rejectedLimit`; the capture under `rate_limit_event` below shows a `rejected` window on overage, which is not a limit). The reset time is always that rejected event's `resetsAt`. **`terminal_reason: "blocking_limit"` is not a usage limit**: in the 2.1.340 binary it sits among the compaction strings (`compact_not_needed_at_blocking_limit`, `reactive_compact_retry`), and means the context window reached its blocking threshold. It is no early stop either, since continuing into a full context fails again. `TurnRecoveryReason.classify` holds the rule; an interrupted turn is never a limit. After a limit, Plume offers to send the CLI's own resume prompt, verbatim: "You can continue now. Continue the task you were working on when the usage limit was reached; do not repeat work that is already complete." At the reset it sends it on its own, through the ordinary user-turn path. The pending continue lives in memory only, so a relaunch drops it, as the CLI does. The transcript shows the prompt as a short "Continue" (`InjectedContent.limitContinue`).

**A tab due to continue on its own reads `monitoring`**, not `error`, and sends no notification: nothing is wanted from the user yet. Cancel keeps the banner without its countdown. Cancel, Dismiss and Switch to Manual all settle the tab to `awaitingReply`. Quitting drops the pending continue, so the tab comes back as `interruptedByRestart`. A relaunch that fails holds the continue for the next one.

**A reply that stopped early is read from the same fields.** `TurnRecoveryReason.stoppedEarlyCause` treats these as stops that continuing can get past: `stop_reason: "max_tokens"` on a completed turn, and a `terminal_reason` of `max_turns`, `api_error` with a 5xx status, a throttling 429, or no status (any other 4xx would fail again), `model_error`, `malformed_tool_use_exhausted`, `aborted_streaming`, `aborted_tools` or `rapid_refill_breaker`. The rest are deliberate or would only repeat: `completed`, `blocking_limit` (a full context window), `prompt_too_long`, `image_error`, `hook_stopped`, `stop_hook_prevented`, `tool_deferred` and `background_requested`. A user's interrupt is never an early stop, and neither is a classifier abort. Two more early stops come from outside the stream: `claude` exiting while a turn runs (`HeadlessSession.handleExit`), and Plume quitting or crashing mid-turn, which a marker file per running turn records (`TurnInFlightMarkers`, read by `TurnCutOff`). Quitting leaves the marker; closing a session on purpose removes it. An exit before `init` is a failed launch, not an early stop, so Plume never offers or sends a continue for one. See [An exit while starting](#an-exit-while-starting). A resumed session reports `init` only on its first turn, so a pending continue it inherited survives an idle exit once the CLI has said anything. Plume's continue for an early stop is its own, since the CLI's mentions a limit: "Your previous reply stopped before it finished. Continue the task from where you left off; do not repeat work that is already complete." It too shows as a short "Continue", marked as sent by Plume. When the process is gone, Continue queues the continue on the dead session and relaunches it with `--resume`, which carries the queue to the new process. If the user already queued a message, Continue sends that instead of the continue. Reconnect, and Refresh on an exited tab, carry the banner and its pending continue to the new session. A cut-off turn's transcript is found by session id (`SessionJSONLReader.locateTranscript`), never the tab's stored path. With Settings ▸ Agents ▸ "Continue replies that stop early" on, the continue goes out on its own 3 seconds after the stop, at most twice in a row before another message is sent. An aborted stream (`aborted_streaming`, `aborted_tools`) never continues on its own, because the stop may have come from outside Plume, such as Remote Control. A cut-off turn continues on its own only if it was active in the last 30 minutes, measured from the later of the marker's start and the transcript's modification time.

**Auto mode's classifier has no event of its own.** A refusal it hands to a person arrives as an ordinary `can_use_tool` with `decision_reason_type: "classifier"`. One it decides itself is a `tool_result` with `is_error: true` whose text, from the binary, reads "Permission for this action was denied by the Claude Code auto mode classifier. Reason: …", plus an entry in `permission_denials`. Plume marks that tool row "Blocked by auto mode" when the result is an error that opens with that text (`AutoModeDenial`), so the mark survives a relaunch. After repeated refusals a headless run gives up, and the `result` text reads "Agent aborted: too many classifier denials in headless mode". Plume answers that with a banner that offers to switch the tab to Manual.

Two attempts to provoke a classifier refusal on 2.1.340 with `--permission-mode auto` and `claude-haiku-5-5` failed: a `git push --force` to a nonexistent remote and a `curl … | sh` both ran, because the user's prompt asked for them explicitly. Neither produced a `can_use_tool`; both results had `"permission_denials":[]`.

## An exit while starting

Plume writes `initialize` before any message, and the CLI reads its input in order. It answers `initialize`, or sends the MCP requests that come before that answer, before it acts on a message. So output tells Plume whether a message can have been read. `HeadlessSession.settleUnread` applies this when a process exits, to what Plume wrote to that process:

| What the CLI printed | What happens to the message |
| --- | --- |
| Nothing | It goes back to the front of the queue. Reconnect or Try Again sends it. |
| Something, but no `init` | The CLI may have read it, so Plume never sends it again on its own. The user's part goes back in the composer, ahead of the draft. A message from another session, or Plume's own continue, waits in the queue for Reconnect or Try Again. |
| `init` | The conversation has begun, and the message stays in it. |

A message sent into the running turn follows the same table. After `init` it goes back to the front of the queue if the model hadn't taken it, and to the composer if it had.

If the user interrupted the message, their part goes back in the composer in the first case too. A `rate_limit_event` can come before `init`, so output without `init` doesn't prove the message was unread. No capture covers a CLI that crashes after it reads a message and before it prints anything.

Without `init`, nothing is saved under the session id the launch would have created, so a retry repeats that launch: the same `--session-id`, or the same fork (`HeadlessSession.unstartedLaunch`). If the transcript exists anyway, the retry resumes it. A `generate_session_title` request that the process never answered is sent again by the next one.

The retry launches with the tab's current model, mode and effort, the effort as `--effort`. A `/effort` command that Plume queued is dropped when the process exits, so it is never held, counted or returned as a message.

Quitting moves what a failed start holds into the tab's saved draft (`AgentSessionManager.moveHeldMessagesToDrafts`), images included. Switching the tab to the terminal does the same with everything the session would lose (`AgentLauncher.saveUnsentMessages`). The terminal has no composer, so the draft shows once the tab switches back.

## Resuming a deleted transcript

Claude Code deletes transcripts older than `cleanupPeriodDays`, which defaults to 30 ([settings reference](https://code.claude.com/docs/en/settings-reference.md)). `--resume` of a deleted session exits 1, prints `No conversation found with session ID: <id>` to stderr, and emits a `result` with `subtype: "error_during_execution"`, that line in `errors`, and no `result` text. `ChatStartFailure.isMissingSession` matches the line, and the chat says it is no longer saved and offers Start New Chat (`TaskStore.startNewChat`). It puts back in the composer what the user sent since the last turn that succeeded (`HeadlessSession.unansweredMessages`), what is still queued and the draft, with a sent shell command back as `!command`. Messages from other agents stay out of the composer: `ChildSessionCoordinator.chatStartingOver` returns the unread ones as from a failed send, so notes wait for the tab's next turn and a parent hears its message was not delivered.

**One sweep covers every project's transcripts, with the value of the folder the session runs in.** Measured on 2.1.358 with a scratch `HOME` and `CLAUDE_CONFIG_DIR`, two project folders each holding a 30-day-old and a new transcript, `3650` in the user's file and `7` in project A's `.claude/settings.json`. A session in project B deleted nothing (`retention_sweep` event, `period_days` 3650, `transcripts_deleted` 0). A session in project A deleted the old transcript of both projects (`period_days` 7, `transcripts_deleted` 2). The sweep runs without a sign-in.

`TranscriptRetention` reads the effective value and, on the user's confirmation, writes `cleanupPeriodDays` into the user's settings file. While the login shell sets `CLAUDE_CONFIG_DIR` elsewhere, or can't be asked, Plume shows no value. It refuses to write when:

- managed settings set the key, since they override the file. By default the highest managed source with any policy key supplies the whole policy; a lower source fills the key only under `managedSourcesBehavior: "merge"` ([managed settings](https://code.claude.com/docs/en/managed-settings.md)).
- the login shell sets `CLAUDE_CONFIG_DIR` to another folder, which Plume doesn't edit.
- the file is invalid, read-only, or no longer matches what the confirmation showed.

A project's shorter value can delete every project's older chats, so Plume names those projects and still writes. For each tab folder it takes the value that applies: `settings.local.json` in the main checkout's root, then in the folder, then the folder's `settings.json` ([settings](https://code.claude.com/docs/en/settings.md)).

## Error-shaped control responses

A refused request comes back with `subtype: "error"` and a bare `error` string beside `request_id` — there is no `response` object:

```json
{"type":"control_response","response":{"subtype":"error","request_id":"plume-2",
 "error":"Model \"not-a-real-model-xyz\" is not a recognized model id. Run /model to see available models."}}
```

Nothing times out a control request on either side, so a reply that is never decoded leaves its caller waiting forever. Remote Control's own failures read "Remote Control cannot be enabled from inside a remote session", "The conversation was cleared while Remote Control was being enabled; send the request again" and "Remote Control initialization failed".

## Output events

Observed in order, from a real run:

1. **`rate_limit_event`** — arrives **before** `system/init`, so quota can land before its session is known. `rate_limit_info` carries `unifiedWindows.five_hour` / `.seven_day`, each `{utilization, resetsAt}`, plus `overageStatus`, `overageResetsAt`, `isUsingOverage`. On a Fable turn only, `unifiedWindows` also carries `seven_day_overage_included`, the same shape: it is the Fable weekly window. It names no model, so nothing in the event says it is Fable's; that was verified against `/usage` on CLI 2.1.328, where it read 0.20 beside "Current week (Fable): 21%" with the same reset as `seven_day`. A turn on another model omits it, which never means the Fable window emptied. **`utilization` is 0–1**, where the statusline payload's `used_percentage` was 0–100. On CLI 2.1.340 `rate_limit_info` also carries the limit state: `status` (`allowed`, `allowed_warning` or `rejected`), `rateLimitType` (which limit it describes, such as `five_hour`), and `resetsAt` in epoch seconds; each window repeats its own `status`. `QuotaStore` holds a `rejected` state as `rejectedLimit`, in memory only, until an event says otherwise or `resetsAt` passes. **A `rejected` window does not hold a session on overage.** CLI 2.1.340 sent this while the session kept working on extra usage:

   ```json
   {"type":"rate_limit_event","rate_limit_info":{"status":"rejected","resetsAt":1797353400,"rateLimitType":"five_hour","overageStatus":"allowed","overageResetsAt":1798761600,"isUsingOverage":true,"overageInUse":true,"unifiedWindows":{"five_hour":{"utilization":1.01,"resetsAt":1797353400,"status":"rejected","surpassedThreshold":1},"seven_day":{"utilization":0.21,"resetsAt":1797735600,"status":"allowed"}}}}
   ```

   So `QuotaStore` records a `rejected` event as a limit only when `overageStatus` isn't `allowed` and `isUsingOverage` is false (`RateLimitInfo.isBlocked`); otherwise it clears `rejectedLimit`. `overageStatus` is decoded but never persisted. An injected `limitHit` always holds the account.
2. **`system` / `init`** — `session_id`, `cwd`, `model`, `permissionMode`, `tools`, `slash_commands`, `agents`, `skills`, `mcp_servers` (each `{name, status}`), `memory_paths`, `plugins`, `output_style`, `claude_code_version`, `apiKeySource`.
   `tools` is a flat list of names with no deferred marker. On the first turn it is taken before MCP servers connect (see MCP servers on the first turn). `HeadlessSession.toolNames` keeps the latest one in memory and logs it when it changes. In a Debug build the info pane's Tools section shows it, and the control server's `list` with `plumeID: "info-pane-tools-toggle"` returns the names, comma-joined, as `value`.
3. **`system` / `status`** — coarse activity (`"requesting"`).
4. **`stream_event`** — raw Anthropic streaming events under `.event` (`message_start`, `content_block_start`, `content_block_delta`, `content_block_stop`, `message_delta`, `message_stop`). Only with `--include-partial-messages`. This is the live token feed.
5. **`assistant`** / **`user`** — complete message envelopes, content blocks identical to the transcript's. `parent_tool_use_id` attributes a message to a subagent. Tool results arrive as `user` messages carrying `tool_result` blocks.
6. **`result`** — one per turn: `subtype` (`success` / error kinds), `is_error`, `result` (final text), `stop_reason`, `terminal_reason`, `num_turns`, `duration_ms`, `ttft_ms`, `total_cost_usd`, a full `usage` breakdown, `modelUsage` (per model: `costUSD`, `contextWindow`, `maxOutputTokens`, token counts — **including subagent models**), `permission_denials`, and `subagent_stats`. How a turn ended has its own section above.

Also defined in the schema: `attachment`, `prompt_suggestion`, and an auto-denial advisory event.

`total_cost_usd` is a **running total for the whole conversation**, re-sent on every `result` event — a session total must replace its tracked cost with each new value rather than accumulate. Replacing also keeps the figure correct across a `--resume`, since the first `result` after resuming already carries the true running total: a session at $0.247 after two turns reported $0.301 after one more turn in a resumed process. Plume still takes the larger of the old and new values, so the meter never steps back across a restart.

## What this buys over the TUI

Answering a running `AskUserQuestion`, approving a plan, approving or denying individual tool calls with a reason, setting permission mode and model directly, interrupting cleanly, live token streaming, and quota and cost as pushed events — replacing the statusline capture, which a headless run never fires at all.
