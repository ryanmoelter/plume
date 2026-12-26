# Codex support (Beta)

> Sorry, this is an AI generated file. Please don't give it too much weight.

Plume supports Codex alongside Claude Code. Choose a Codex model in the composer
before starting a conversation. The model menu offers a download link when the
corresponding CLI is missing. Choose Dismiss to hide that section until the CLI
is detected. Missing-CLI download links remain available in Settings.

## Compatibility

- Requires macOS 26.2 or later and `codex` installed and logged in on your login
  shell’s PATH. Plume uses your local Codex installation and authentication.
- "Tested" with **Codex CLI 0.153.4** using ChatGPT authentication. This is the
  tested version, not a verified minimum; older and newer versions may differ.
- Codex’s app-server APIs include experimental features. Available models,
  permissions, skills, and remote access depend on the installed CLI and account.
- The default Headless transport provides Plume’s chat UI. Terminal mode runs
  the Codex TUI and has a different remote-access scope, described below.

## Chat controls

Type `$` to see skills and Plume commands. Use `$add-dir` to link a folder, `$btw` to ask about completed turns, `$rc` to toggle shared remote control, or `$compact` to free context in an idle conversation. If a skill has the same name, use `/` for the Plume command.

When Codex shares a checklist, expand the current step above the composer to see all steps. Search All Conversations includes live and locally saved Codex messages. Older history outside the cache becomes searchable when you reopen the chat.

## Generated files

Codex can write a report, image, or other file into the workspace and link to
it in the chat. Click the link to open a markdown, image or video file in a tab,
or to reveal any other file in Finder. For supported documents and media,
right-click the link and choose **Open File** to view it in its default macOS
app. Codex app-server 0.153.4 does not publish Claude-style hosted artifact
cards.

## Remote control

All connected headless Codex chats share one server and remote-control setting.
The toggle applies to the host and its conversations and tools, rather than
only the selected chat. Stay Awake counts that host once. Closing one connected
chat keeps remote access available while another is connected; closing the last
one or quitting Plume ends the host. Reconnect after restarting Plume.

Chats opened or created remotely appear in Plume, with approvals and activity
tracking. Phone pairing and loading new chats from iOS have been verified.

Only one server for the same Codex installation can serve remote access at a
time. If the Codex desktop app is already serving it, turn that connection off
before enabling Plume’s. Plume does not stop another application’s host.
Terminal-mode Codex tabs run on separate servers and are not included in the
shared headless remote connection.

## Known limitations

- If another app or terminal owns a conversation, headless resume keeps its
  saved history and unsent messages and explains how to retry after release.
  Continue in the owning app, or close the conversation there and choose
  Reconnect or Try Again in Plume. Codex does not identify the owning app, so
  Plume cannot open it directly. Terminal mode shows the refusal in the Codex
  TUI; Plume’s observer never takes ownership to test whether it is available.
- Headless chats support standard MCP form and URL elicitation. Plume declines
  forms whose fields or constraints it cannot render. Dynamic tools are
  available on threads Plume started with those tools registered.
- Stay Awake tracks Codex’s managed terminal sessions. With the default zsh
  environment, it also tracks background processes that survive their command
  shell and retain the tab’s marker until Plume detects them. Some shells and
  custom environment policies only support managed-session tracking.
- Generated titles are best-effort and use a separate, tool-free Codex request.
  If it fails or the CLI is incompatible, the conversation preview remains.

## Manual verification

Remote checks 1–2 are deferred to [PLUME-159](https://linear.app/plume-term/issue/PLUME-159/verify-codex-remote-control-end-to-end) for a later pass.

Use a disposable task/folder for tool approvals. Keep the other desktop remote
host off for the remote checks. Report any failure with the transport, what you
clicked or sent, and the approximate time.

1. **Remote approvals:** in a headless Codex chat using a restrictive permission
   profile, request a harmless action that needs approval. Approve it from iOS;
   check that the prompt clears on the Mac and the turn continues. Repeat with
   denial; it must not run the denied action or stay stuck. If it runs without
   prompting, that does not exercise this check.
2. **Remote reconnect:** keep two Codex chats open. Quit and reopen Plume,
   reconnect remote control, and open both chats on iOS. Send a follow-up in each;
   history and replies should stay in the correct chat. Close one Mac tab and
   confirm the other remains reachable. Stay Awake should list one remote host.
3. **Codex terminal UI:** create a Codex Terminal-mode tab and send a simple
   prompt. Switch tasks and back while it works. Check the TUI survives and
   activity returns to idle after the turn. Exercise an approval in the TUI and
   check that waiting for approval is not reported as actively working.
4. **Background work / Stay Awake:** test both a headless Codex chat and a
   Terminal-mode tab with this specific prompt: “Run `sleep 60` using
   `exec_command` with `yield_time_ms: 1000`, then finish your turn while its
   returned session is still running. Do not use `&`, `nohup`, or wait for it.”
   Check that the tool returns a running session, rather than an exit code. With
   the relevant Stay Awake option enabled, the background reason should remain
   after the reply and disappear when the command exits. Closing the tab should
   clear its reasons too. For a detached build, confirm the process is still
   alive after the reply before checking the background reason. Codex can reap
   a command launched with `&` as soon as its shell exits.
5. **Claude regression:** send a normal Claude chat message, approve a plan or
   tool request, and switch between Claude and Codex tabs. Claude’s controls,
   transcript, and remote-control behavior should remain independent.

Automated verification already covers shared initialization, chat/approval
isolation, reconnect state, remote thread adoption, and closing tabs during
startup. Live checks confirmed two Codex chats share a server and the surviving
chat can finish a new turn after its sibling closes. The broader test suite and
final branch review are still part of the merge pass.
