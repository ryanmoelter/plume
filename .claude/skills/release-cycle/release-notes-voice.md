# Release notes voice

How Plume's release notes read. It comes from comparing agent drafts with the notes Ryan published (0.16.1 through 0.21.0-beta.1). Write the draft this way first, so Ryan edits less.

## Shape

- One `### New` list. There is no `### Fixes` section.
- The last bullet in `### New` is `Misc fixes`. It collects small fixes and polish as sub-bullets. It can carry a short qualifier, like `Misc fixes (Codex mostly)`.
- End with `### Recently`: the five headline items from the last few releases, each one line, newest first. A patch release that follows several patches can add a recap section, like `### 0.16.x recap`.
- Nest up to three levels when a group needs it.

## Order and grouping

- Lead with the biggest thing a user will notice. A bad bug fix can lead too ("Fix a bug that broke text field focusing on macOS 27").
- Group related changes under one theme bullet, and put the specifics in sub-bullets: `Better Codex support`, `Improve performance`, `Clean up the info pane`, `Revamp the conversation minimap`, `Make the composer easier to use`, `Improve Android device tabs`, `Drafts`. A list of ten same-level bullets about one area is a group waiting to happen.
- Prefix a Labs feature with `Labs:`, and say where to turn it on in a sub-bullet (`Turn on in Settings > Labs`).
- One change per bullet. Split "Do X, and do Y" into two bullets, or into a group.
- Leave out small items a user won't miss. A setting, a collapse toggle or a context-menu tweak can go into `Misc fixes`, or be left out.

## Wording

- Name what the user gets, not how it works. Write "Let agents start child sessions in new tabs", not "Run child sessions beside their parent". Write "Show images an agent sends", not "Show files sent with SendUserFile".
- No internal names: tool names (`SendUserFile`), types, "headless", "delta sync", "mounting after the first frame", "reap". Translate them: "Stop agents from outliving Plume after a crash", "Keep Linear issues current with a background sync", "Switch to a task with a long conversation much faster".
- Sub-bullets are short fragments, with no trailing periods: "More focus on prompts", "Cleaner presentation", "Make it less overwhelming". Not full sentences.
- Give the reason when it isn't obvious, in a short clause: "Move to the left side, to avoid conflicting with the info pane", "Refresh a conversation's Claude process from its tab to update MCP/skills".
- Quantify a performance win when there's a number: "Render emulators on the GPU, using about 95% less CPU". Otherwise "much faster" is fine.
- Say where a setting lives: "in Settings > Projects", or a sub-bullet "Turn off in Settings > General".
- Call out what matters to the user about a feature, such as "using local Apple intelligence" when privacy is the point.
- Plain, casual verbs are welcome: Revamp, Clean up, Polish, Misc.
- First person and thanks are fine: "(thanks @contributor!)", "(analogous to my `device-pool` tool)".
- Leave out internal work (refactors, tests, tooling) unless a user would notice it.

## Example

An agent draft:

```markdown
- Start child sessions from Codex chats, and Codex child sessions from Claude chats
  - A Codex child can message its parent and share notes with it
- Ask Codex a side question with `/btw`
- Answer MCP requests in Codex chats
- Test in macOS VMs, from a device tab (Settings > Labs)
```

As published:

```markdown
- Labs: Run macOS VMs, from a device tab
  - Turn on in Settings > Labs
- Better Codex support
  - Start child sessions from Codex chats, and Codex child sessions from Claude chats
  - Ask Codex a side question with `/btw`
  - Answer MCP requests in Codex chats
```
