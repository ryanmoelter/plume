---
name: release-cycle
description: "Coordinate Plume’s queued Linear work into a reviewed release, with parallel packages, isolated worktrees, verification, and explicit release gates."
---

# release-cycle

## Shared workflow

Read [the canonical workflow](../../../.claude/skills/release-cycle/SKILL.md) in full before acting. Follow its steps, domain rules, and approval gates. Apply the host-adaptation section below that matches your runtime (Codex or Antigravity) to replace only host-specific instructions. Resolve repository-relative paths from the checkout root.

## Codex host adaptations

Read only the Codex host adaptations in [implement](../implement/SKILL.md) before delegating; do not load its canonical workflow. Its model roles, independent-review fallback, worktree lifecycle, checkout boundary, and tool substitutions apply here too. This workflow explicitly authorizes delegation. Create separate Codex worktrees for packages before spawning agents; select their base deliberately. Use codex/ as the default prefix.

If the user requests Claude reviews, follow [Claude reviews](../implement/SKILL.md#claude-reviews) for the requested stages. For plan review, send the release plan before seeking user approval. For code review, send each requested package diff against its assigned base before integration. Claude cannot approve a plan or package on the user's behalf.

Only the coordinator updates Linear. Before classifying a failure as environmental, confirm the failure and its documented prerequisite in `docs/testing.md`. Report exact output. Keep all required verification and user review.

Replace the Claude Artifact/artifact-design review-page step with a local review document containing one section per package, checklists, and captioned media links. Use a connected publishing tool only if available and authorized. Update the same document as packages land and show its link to the user. Do not drop the review surface because Artifact is unavailable.

Use collaboration completion notifications and bounded wait_agent calls to follow agents. Keep foreground build/test execution. A test chat's Haiku setting refers to Claude inside Plume, not the coordinating Codex model.

Run the release from the assigned checkout. Coordinate a handoff when the release scripts require the primary checkout. Preserve plan approval, changelog Draft approval, main-merge confirmation, signing checks, outward-facing publication/tap approval, beta branch restrictions, and the prohibition on installing. Confirm ownership and follow the worktree guidance in implement before cleanup. Never force removal of active or unfinished worktrees.

## Antigravity host adaptations

Read only the Antigravity host adaptations in [implement](../implement/SKILL.md) before delegating. Create isolated package worktrees via `plume wt` off the chosen base before spawning subagents with `invoke_subagent`, wait reactively for completion, and keep foreground build/test execution. Only the coordinator updates Linear (`linear_linear` MCP). Write the release review page as a user-facing Antigravity markdown artifact (copying any embedded media into the artifact directory per artifact rules) and update it as packages land. Preserve every approval gate, signing check, and primary-checkout boundary.
