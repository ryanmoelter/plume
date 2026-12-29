# Plume — Antigravity Instructions

Read [`CLAUDE.md`](CLAUDE.md) in full before editing code or making architectural decisions. It is the canonical reference for Plume's architecture, conventions, build/test commands, commit style, and gotchas. (It exceeds Antigravity's single-rule byte limit, so read it directly rather than relying on an `@import`.)

## Core Guardrails

- **Build & test (Xcode 27, foreground only)**:
  ```sh
  xcodebuild -scheme Plume -destination 'platform=macOS' build
  xcodebuild -scheme Plume -destination 'platform=macOS' test -only-testing:PlumeTests
  ```
- **Worktrees**: Stay strictly inside your assigned worktree. Never run `git stash` (shared across all worktrees). Create worktrees off an explicit base via `git branch` + `plume wt co <branch> --no-tab` (or `plume wt cob <slug> --no-tab` when branching off `main`).
- **Commits**: Terse imperative one-line subject (<=50 chars, capitalized, no trailing period, no `feat:` prefixes). Optional body is only the issue ID (`PLUME-123`). Always include a `Co-Authored-By:` trailer naming the model. Don't sign commits while working; `CLAUDE.md`'s Commits section says when they get signed.
- **UI drivability & fakes**: Give every new/touched control a `plumeID(_:)` (never bare `.accessibilityIdentifier`), use `plumeHover` (never bare `.onHover`), and put a stateful `#if DEBUG` fake behind every external service (`docs/fake-backends.md`, `docs/control-server.md`).
- **Docs**: Never edit `docs/ux-guidelines.md` without explicit user approval before and after.
- **Processes**: Never run `pkill Plume`, `pgrep -x Plume`, or global `pgrep claude`. Always scope to your worktree's bundle path (`pgrep -f "^<app>/Contents/MacOS/Plume"`). Launch debug builds with `env -u CLAUDE_CODE_CHILD_SESSION -u CLAUDECODE open -g <app>`.

## Antigravity Host Mappings

Workspace skills live in `.agents/skills/*/SKILL.md` (shared with Codex, pointing to canonical `.claude/skills/*/SKILL.md`). When running in Antigravity, follow the `## Antigravity host adaptations` sections:

- **Subagents**: Use `invoke_subagent`, `send_message`, and `manage_subagents` (wait reactively rather than polling). Map `Sonnet` roles (exploration, mechanical edits, builds, tests, driving) to `research` or `self` (`Model: "flash"` or `"inherit"` as appropriate) and `Opus` roles (complex implementation, independent review) to `self` (`Model: "inherit"` or `"pro"`).
- **Linear**: Use the connected `linear_linear` MCP tools (`ListIssues`, `RetrieveEntities`, `CreateIssue`, `UpdateIssue`, `PostComment`, etc.) following the `roadmap` skill.
- **Artifacts**: Write structured plans and review pages to the conversation's artifact directory via `write_file` with `ArtifactMetadata`.
- **Screenshots**: Only capture when verifying UI changes (e.g. `drive-plume` step 4), and delegate capture + visual inspection to a subagent rather than loading images directly in the coordinator's main context unless asked.
