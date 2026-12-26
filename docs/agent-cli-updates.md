# Agent CLI updates

Plume checks installed copies of Claude Code, Codex and Antigravity at launch and every six hours. Open Settings → Agents to check again, including after an external upgrade. A failed check does not remove the agent from the model menu.

**Agent Updates** appears between the Plume update and Skill Updates in the sidebar footer. The count is the number of agents with a newer version. Open it to compare versions, then choose Update for one agent. Plume checks the version again after the command exits. Existing sessions keep running. Start a new session to use the new executable.

Plume never runs Homebrew upgrades. Copy the command and run it in an external terminal. If Plume cannot identify the installation, use the provider’s instructions. Plume leaves each provider’s own automatic update preferences alone.

## Choosing an update

Plume looks up each command in the login shell. It checks the installation again before running an updater. A changed path, version or update action requires a fresh check.

Plume checks only stable Codex releases. If you use a Codex prerelease, check for updates in your terminal. Plume skips the release feed and shows this guidance in Settings.

| Installation | Release source and action |
| --- | --- |
| Native Claude Code | Follow `autoUpdatesChannel` in the user's Claude settings. Run `claude update`. |
| Standalone Codex | Read OpenAI’s latest release tag. Offer `codex update` when the executable supports it. |
| Native Antigravity | Read Google’s platform manifest. Run `agy update`. |
| Global npm | Check the registry, verify the global package directory and target that prefix and version. |
| Homebrew | Check the matching cask and show its upgrade command. |

## Verify without upgrading a CLI

Use the [scratch instance recipe](control-server.md#driving-a-scratch-instance) with a Debug build. Add these arguments to `open` before the app path.

```
--env PLUME_FAKE_CLI_UPDATES=mixed --env PLUME_FAKE_CLI_UPDATE_DELAY_MS=800
```

The fake keeps its own installed versions. The popover and Settings read the same results. Relaunch to reset the scenario. Fake failures use simulated messages.

| Scenario | What to check |
| --- | --- |
| `mixed` | Update Claude Code and Codex separately. The count falls from two to one, then the row disappears. Antigravity starts current. |
| `current` | No sidebar row appears. Settings still shows versions. |
| `failure` | The first Claude Code update fails. Retry and check the new version. |
| `manual` | Check the external command and the fallback for an unknown install. |
| `offline` | The initial check fails. Refresh from Settings to recover. |

Inspect `sidebar-agent-updates-button` for the count. Invoke it and read `sidebar-agent-cli-row` with the provider label (`claude-code`, `codex` or `antigravity`). Invoke `sidebar-agent-cli-update` with the same label. Check `sidebar-agent-cli-progress` during the operation, then read the version or `sidebar-agent-cli-error`. For manual installs, inspect `sidebar-agent-cli-copy-command` and `sidebar-agent-cli-instructions`. Settings uses the same suffixes with the `settings-agent-cli` prefix and adds `settings-agent-cli-refresh`.
