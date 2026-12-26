---
name: implement
description: "Implement one Plume issue or described change through isolated development, independent reviews, verification, user review, and authorized landing."
---

# implement

## Shared workflow

Read [the canonical workflow](../../../.claude/skills/implement/SKILL.md) in full before acting. Follow its steps, domain rules, and approval gates. Apply the host-adaptation section below that matches your runtime (Codex or Antigravity) to replace only host-specific instructions. Resolve repository-relative paths from the checkout root.

## Codex host adaptations

### Delegation and review

Use collaboration.spawn_agent, send_message, and list_agents in place of Agent, SendMessage, and ListAgents. Follow running agents with bounded wait_agent calls. Use a fast available Codex model for mechanical work, exploration, builds, tests, and driving; use a stronger available model for complex implementation and independent review. Sonnet and Opus in the source specify these roles, not literal Codex model IDs. Supply an explicit available model when the host permits it.

Keep every prompt's checkout boundary, no-stash rule, foreground verification, unsigned-commit report, and distress-call instructions. A fresh reviewer reads the diff and requirements independently; if no built-in code-review command exists, perform that same correctness review through the reviewer agent. Keep the three-round limit and final review.

### Claude reviews

When the user requests Claude review, use the `claude-consult` skill in `consult` mode. Confirm the user has authorized sharing the relevant material with Anthropic. If the sandbox reports `no_credential`, check `claude auth status` with Keychain access before asking the user to sign in. Request the same access for the consultation if needed.

Use a fresh call for each review. For a plan, provide the requirements and proposed steps before implementation. Ask Claude to identify missing constraints and verification gaps. For code, generate the diff yourself because consult mode cannot run Git. Provide the requirements, base, and diff without the implementer's reasoning. Check findings against the checkout and follow the same review rounds and user approval gates. If Claude is unavailable, tell the user which review remains outstanding.

### Worktrees and landing

Check `git worktree list` for a suitable checkout first. Follow the host's worktree instructions. In Codex Desktop, use `git worktree add` with an explicit base and link the checkout with `attach_worktree`. Default branch prefix is codex/. Give each agent its absolute checkout path before dispatch. Codex subagents share the filesystem.

Do not leave the current worktree to merge or clean another checkout. If landing requires work in the primary checkout, hand it to a coordinator already assigned there or ask the user to perform that step. Only archive a Codex-managed worktree when the host supports it, all work landed and all verification agents stopped. Do not run the source's raw wt deletion recipe.

Use available PR tooling only when the user requests a PR; read the applicable PR-description skill first. Release-agent discovery uses available Codex chat coordination tools for user-owned chats, or collaboration tools for live subagents. Never create a new chat unless the user asks. Obtain authorization before messaging a separate user-owned chat.

Use available build/test/drive skills, with the source's exact Plume xcodebuild commands as the repository-specific recipe. Claude launch environment cleanup remains necessary for Claude tabs in Plume.

## Antigravity host adaptations

### Delegation and review

Use `invoke_subagent`, `send_message`, and `manage_subagents` in place of Agent, SendMessage, and ListAgents; wait reactively for completion notifications instead of polling. Use `research` for read-only exploration and `self` (`Model: "flash"` or `"inherit"` for mechanical work, builds, tests, and driving; `"inherit"` or `"pro"` for complex implementation and independent review).

Keep every prompt's absolute worktree path, checkout boundary, no-stash rule, foreground verification, unsigned-commit report, and distress-call instructions. For reviews, invoke a fresh `research` or `self` reviewer with only the worktree path, diff range (`main...HEAD` or base branch), and issue requirements — never the implementer's reasoning. Keep the three-round limit and final review.

### Worktrees and landing

Check `git worktree list` first, then create worktrees with `plume wt cob <slug>-plume-<n> --no-tab` (or `git branch <branch> <base>` + `plume wt co <branch> --no-tab` when targeting a specific base). Default branch prefix is `ryanm/` via `plume wt`. Tell every subagent the absolute worktree path and confine all reads, edits, builds, and commands to it.

Never cross the worktree boundary to touch the primary checkout without explicit user authorization. Only clean up the worktree, debug data (`~/Library/Application Support/Plume.debug-<worktreeName>/`), and exact-matching DerivedData after the work has landed and all verification processes for this bundle have stopped. Use the repo's exact `xcodebuild` commands and `env -u CLAUDE_CODE_CHILD_SESSION -u CLAUDECODE open -g <app>` launch recipe.
