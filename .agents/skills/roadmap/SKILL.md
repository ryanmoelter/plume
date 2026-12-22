---
name: roadmap
description: "Read and change Plume’s Linear roadmap: queue, priorities, issue intake, project routing, and shipped status."
---

# roadmap

## Shared workflow

Read [the canonical workflow](../../../.claude/skills/roadmap/SKILL.md) in full before acting. Follow its steps, domain rules, and approval gates. Apply the host-adaptation section below that matches your runtime (Codex or Antigravity) to replace only host-specific instructions. Resolve repository-relative paths from the checkout root.

## Codex & Antigravity host adaptations

Use the connected Linear MCP tools (`list_issues`, `get_issue`, `save_issue`, `save_project`, `save_comment`, etc.) for roadmap queries and updates. Keep the source's exact state, estimate, project-routing, and provenance conventions. Mark Done only after confirming the change has merged into `main`.
