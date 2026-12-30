# Changelog

## 0.23.0-beta.4 (58)

- Maximize a split pane
- Smooth out transitions when opening/closing split panes and dragging tabs between panes
- Show buttons to answer Codex's async questions
- Suggest a provider to use with `plume quota`, based on usage and time until reset
- Ask before agents reach past their own permissions
  - Ask you before an agent starts a child session with more permissions than it
  - Hold messages to an agent that can act without asking until you next send one to it
- Better Antigravity support (beta)
  - Remote Control: connect to Antigravity on your Mac from another device
  - Start new chats in Auto mode, in Settings > Agents
  - Keep unread marks across restarts
  - Keep queued messages paused after you press Stop (Codex too)
- Make keeping your Mac awake with the lid closed more reliable
  - Fix it sometimes showing as unavailable while it was working
  - Fix uninstalling the sleep helper sometimes leaving your Mac unable to sleep
- Polish the sidebar and spacing across the app
  - Even out spacing and rounded corners
  - Show the provider beside each subagent's model in the info pane and chat
  - Highlight all of an agent's details on hover in the sidebar
  - Mark your normal limit on Claude's quota bars during usage promotions
- Terminal Claude tabs start in the tab's mode, model and effort
  - Keep a mode you change in the terminal
- Indent a new list item when the one above has items under it
- Misc fixes
  - Fix the sidebar flashing when you select a different agent within a task
  - Fix the text cursor being cut off at the composer's edges
  - Fix Codex chats stuck on "Waiting on subagents"
  - Fix unsent review comments being lost when a chat relaunches
  - Fix git status staying out of date after quick changes
  - Respect Manual as your Claude Code default mode
  - Wait until a remote device's reservation has really ended, and let you retry if it hasn't
  - Refuse to import a cmux workspace whose conversation is gone
  - Fix search needing a relaunch to recover from a damaged index

## 0.23.0-beta.3 (57)

- Improve drag and drop experience
  - Preview where a dragged tab or task will drop
  - Hold a task over a closed group to open it
- Pick task, group and accent colors from a color wheel
- Animate edits in the composer and Markdown tabs
- Open splits with a smooth slide
- Always show an agent that needs you in the sidebar, even when others are folded
- Keep old chats longer
  - Claude Code deletes chats after 30 days, and Plume can now raise that to 10 years, in Settings > Agents
  - Say when a chat has already been deleted, and offer a new one
- Labs: Open Linear issue links in Plume
  - Choose Plume or Linear for each project, in Settings > Projects
- Better Antigravity support (beta)
  - Find Antigravity chats in search, and resume old ones
  - Read a saved chat when Antigravity can't connect
  - Show plan progress in the info pane and sidebar
  - Link extra folders to a chat
  - Keep your Mac awake during background work
  - Choose the mode new chats start in, in Settings > Agents
  - Ask before a new chat deletes the old one's saved history
  - Tell a lost chat from a sign-in problem
  - Fix the context meter jumping when a turn uses several tools
- Misc fixes
  - Fix failed messages being lost when starting a chat
  - Fix Claude agents not running at the effort shown in the composer
  - Fix taps and typing in simulator tabs while Apple's Device Hub is open
  - Fix undo and redo not updating a draft
  - Fix missing bullets after outdenting a list item with items under it
  - Fix image sizes on non-Retina displays
  - Stop pasting an internal ID when you drop a tab, task or group on the composer

## 0.23.0-beta.2 (56)

- Fix a crash when a macOS VM shuts down
- Update Claude Code, Codex and Antigravity from Plume
  - Check for updates in the sidebar or Settings > Agents
- Open image links in a split beside the chat
  - Turn on for Markdown links too, in Settings > General
- Reveal any linked file in Finder from its context menu
- Fold and unfold iPhone Duo simulators
  - Use the buttons in the simulator's tab, or `plume devices fold` and `plume devices unfold`
  - Typing into a Duo doesn't work yet

## 0.23.0-beta.1 (55)

- Save terminal tab output across restarts
- Combine PRs, issues, and stacks, both in the sidebar and info pane
  - And show stacks visually
- Let agents message each other, even across providers
  - Agents can list the other agents open in Plume and message one, with `plume agent` or built-in tools in Codex
  - Show queued messages in a conversation
- Alert agents when your usage limits run low
  - Turn on alerts for a chat from its quota popover, or let an agent watch with `plume quota watch`
- View images and videos in their own tab
  - Find and open them with ⌘O, or click an image in the chat
  - Zoom, drag, and pan
  - Let agents open one with `plume open <file>`
- Show plain links as chips in the composer
  - Works for Linear issues, pull requests, artifacts, and files
  - Fade smoothly between a chip and its link when the text rewraps
- Show bare issue IDs, like PLUME-123, as chips in messages and drafts
- Snap split panes to halves and thirds when you drag the divider
- Rotate an iOS Simulator from its tab, or with `plume devices rotate`
- Search SF Symbols by name when you pick a task or group icon
- Labs: Browse and edit Linear issues in Plume
  - Turn on in Settings > Labs
  - See your current cycle and issues assigned to you
  - Open issues in tabs, update properties, and post comments
  - Start a session from an issue
- Labs: Show images side by side in Review when they change
- Better Antigravity support (beta)
  - Fix account quota sometimes not showing, or showing late
  - Hide Send Now, since Antigravity can't take a message mid-turn without interrupting
  - Fix scrolling hiccups, and jumps when resuming a chat
  - Link plan files automatically in the info pane and plan viewer
- Misc fixes
  - Resume a chat whose folder was moved or deleted
  - Show a folded message's images as thumbnails
  - Update the terminal to Ghostty 2.2
  - Fix refreshing a terminal agent tab not restarting its agent
  - Show notes from child sessions while they wait to be read
  - Keep a prompt you just queued in view
  - Keep following the chat after you close a folded section
  - Tell a parent agent when its message couldn't be delivered

## 0.22.0 (54)

- Collapse agents' work between turns
  - Summarize a finished turn using Apple Intelligence on your Mac (Settings > Visuals > Collapsed turn summaries)
- Search your conversations
  - Search a single conversation with ⌘F
  - Search all conversations from the sidebar with ⌘⇧F
- Switch tasks and tabs faster, with smoother transitions
- View and edit markdown files in their own tab
  - Find, open, and create markdown files with ⌘O
  - Let agents open a file with `plume open <file.md>`
- Offer to continue automatically
  - When a Claude usage limit resets
  - When a reply gets stopped early
- Support Opus 5.6 and Sonnet 5.6
- Start subagents on any supported provider from any other provider
  - Similar to child sessions
- Antigravity support (Beta)
  - Chat with Antigravity in Plume, with its quota in the sidebar and statusline
- Better Codex support
  - Bring Codex chats roughly up to parity with Claude chats
- Show iOS Simulators in a device tab, similar to Android devices
- Show branch/PR stacks in the info pane
  - Show the stacked PRs related to the current branch
  - Show which branches need a restack
- Nest child sessions under their parent
- Better show what's running in the background
  - Show when an agent is waiting on background work, like a build or test run
  - Show tabs that only have monitors running as Monitoring
  - Show what a running subagent is doing in its row
  - Show a background task's output
- Better Remote Control controls
  - Turn it on for every new session in Settings > Agents
  - Turn it on or off for an agent and all its children at once
  - Reconnect when resuming a conversation
- Clean up the chat's spacing
- Move a chat to another folder with `/cd`
- Labs: Open Claude artifacts and other web pages in a tab beside the chat
  - Turn on in Settings > Labs
  - Import your Claude sign-in from Firefox, since Google sign-in doesn't work in Plume
  - Let agents open a page with `plume open <url>`
- Show images, videos and collapsible sections in pull requests
- Show when auto mode blocked an action, and offer Manual mode when it blocks too many
- Trust a folder for Claude Code right from the error screen
- Let agents check your Claude usage with `plume quota`
- Misc fixes
  - Put new tasks at the top of their group
  - Fix "approve with feedback" not sending the feedback immediately
  - Show sent messages optimistically, immediately
  - Fix Claude child sessions starting on older Opus or Sonnet model versions
  - Fold long messages you send after 10 lines
  - Keep quota bars untinted when usage is behind pace
  - Highlight the selected agent in a task's sidebar row instead of the whole task
  - Show artifact links as chips with their titles, and list them in the info pane
  - Better size reference chips (e.g. PR or issue chip) in the composer and chat
  - Turn an accepted mention into a chip right away, without another keystroke
  - Match `@` file mentions fuzzily, so `@frst` finds `first.md`
  - Keep a draft's group, project and folder when you leave Home and come back
  - Open Home from a group's + button, instead of creating an empty task
  - Reset Home's model, effort and permission mode to the provider's defaults after starting a chat
  - Open the model menu more quickly
  - Keep the plan panel open and its feedback text when you switch tabs
  - Keep subagents working through a compaction
  - Show every tool call when an agent runs several at once
  - Find conversations in folders whose path has a space or accent
  - Close a device tab when its lease is released
  - Keep one `plume devices` lease per Android phone, whether it's on USB or Wi-Fi
  - Support bare repositories under any name in `plume wt`
  - Fix "No Folder" in the Review tab (Labs)
  - Use more consistent language and title case in menus

## 0.22.0-beta.5 (53)

- Tweak turn folding to show more info while an agent works
  - Show the agent's messages, with tool calls grouped into rows between them
- Offer to continue automatically
  - When a Claude usage limit resets
  - When a reply gets stopped early
- Antigravity support (Beta)
  - Chat with Antigravity in Plume, with its quota in the sidebar and statusline
  - Show a dash you can click for details when Antigravity only reports credits
- Better Codex support
  - Bring Codex chats up to par with Claude chats
  - Start subagents in either provider from either provider, and nest child sessions under their parent
- Labs: Open Claude artifacts and other web pages in a tab beside the chat
  - Turn on in Settings > Labs
  - Import your Claude sign-in from Firefox, since Google sign-in doesn't work in Plume
  - Let agents open a page with `plume open <url>`
- Show when auto mode blocked an action, and offer Manual mode when it blocks too many
- Misc fixes
  - Reset Home's model, effort and permission mode to the provider's defaults after starting a chat
  - Open the model menu more quickly
  - Keep quota bars untinted when usage is behind pace
  - Show background work in blue, and roll a child session's status up to its parent
  - Keep the plan panel open when switching tabs
  - Stay pinned to the bottom when expanding a running turn
  - Keep a child session's draft off its task's row
  - Fix ⌥⇥ and ⌥⇧⇥ model and provider cycling
  - Format currency in `plume quota` for your locale
  - Drop stale credit and Fable readings

## 0.22.0-beta.4 (52)

- Search all your conversations from the sidebar
- Move a chat to another folder with `/cd`
- Show a background task's output
- Make switching tabs and tasks faster
- Cycle models with ⌥⇥ and providers with ⌥⇧⇥ before a chat starts (WIP, rough)
- Let agents check your Claude usage with `plume quota`
- Misc fixes
  - Keep Home's draft project selection across relaunches
  - Keep images and videos visible in a collapsed turn
  - Close a device tab when its lease is released
  - Name skill subagents after their skill (e.g. "Review"), instead of a string of digits
  - Use more consistent language and title case in menus

## 0.22.0-beta.3 (51)

- Faster, smoother transitions between tasks and tabs
- Highlight the selected agent in a task's sidebar row instead of the whole task
- Better show subagent and monitor status
  - Show tabs that only have monitors running as Monitoring
  - Show what a running subagent is doing in its row
  - Nest a subagent's background work under it in the info pane
- Improve collapsed turns
  - Close a turn when it ends, even while subagents or background work keep running
  - Fold skills and messages between agents into the turn, but keep subagent rows visible
  - Keep a slash command's skill text with the message that ran it
- Undo in the markdown editor one word at a time, like the composer

## 0.22.0-beta.2 (50)

- Collapse turns into one row
  - Show what the agent is doing in that row while it works
  - Summarize a finished turn's work in one line or a few bullets, using Apple Intelligence on your Mac (Settings > Visuals > Collapsed turn summaries)
  - Describe each tool call in plain words, like "Read ChatList.swift", with the command dimmed below
- Open markdown files in their own tab, with the composer's live formatting
  - Find, open, and create markdown files with the file palette with ⌘O
  - Let agents open a file from CLI with `plume open <file.md>`
  - Reload a file that changed on disk, or keep your edits
- Find text in a chat with ⌘F
- Show iOS Simulators in a device tab, similar to Android devices
- Better child sessions
  - Keep a child's Linear issues and PRs on the child, not its parent
  - Turn Remote Control on or off for an agent and all its children at once
- Better Remote Control
  - Turn it on for new sessions in Settings > Agents
  - Reconnect Remote Control when a chat that had it on resumes
- Trust a folder for Claude Code right from the error screen
- Show when an agent is waiting on background work, like a build or test run
- Send plan feedback right away, instead of waiting for the next turn
- Misc fixes
  - Keep a draft's group, project and folder when you leave Home and come back
  - Open Home from a group's + button, instead of creating an empty task
  - Show artifact links as chips with their titles, and list them in the info pane
  - Find conversations in folders whose path has a space or accent
  - Ignore a blank worktree folder setting
  - Match `@` file mentions fuzzily, so `@frst` finds `first.md`

## 0.22.0-beta.1 (49)

- Show branch/PR stacks in the info pane
  - Show the stacked PRs related to the current branch
  - Show which branches need a restack
- Collapse finished turns behind a "Worked for" row, so a long conversation reads as its prompts and replies
- Show images, videos and collapsible sections in pull requests
  - GitHub images load on their own; ask before playing a large video
  - Collapsible sections work in chat markdown too
- Better size reference chips (e.g. PR or issue chip) in the composer and chat
- Keep subagents working through a compaction
- Support bare repositories under any name in `plume wt`
- Misc fixes
  - Show sent messages immediately
  - Turn an accepted mention into a chip right away, without another keystroke
  - Let a tool call's command fill its row, with "…" only where it runs out of room
  - Show every tool call when an agent runs several at once
  - Keep one `plume devices` lease per Android phone, whether it's on USB or Wi-Fi
  - Show a count on every info pane section, the same way
  - Put a nested child's bar above its parent's in the tab bar
  - Keep a child's unread mark off its parent's row
  - Match the dark background tint to light
  - Keep plan feedback text when you switch tabs

## 0.21.0 (48)

- Better child sessions
  - Collapse a parent's child tabs behind a chevron
  - Hear from a child when it sends a note, instead of waiting for all children to finish
  - Let a parent message a child mid-turn
  - Let a parent close a child it started
  - Start child sessions from Codex chats, and Codex child sessions from Claude chats
- Show messages between agents as bubbles
  - Name the other agent beside each message, with its live status, and open it from there
  - Place a parent above the message, and a child or subagent below it
- ⌘N now opens Home, ready to start a new task in the project you're on
  - New Terminal Task is on ⌘⌥N, and in the sidebar's + menu
  - New Task is now New Agent Task
  - You can rebind both shortcuts in Settings > Shortcuts
- Devices
  - Let agents lease iOS Simulators with `plume devices claim --kind=simulator`
  - Cap how many simulators, emulators, and VMs run at once in Settings > Integrations > Devices
  - Shut down an idle device Plume booted at the cap or after 5 idle minutes (devices you started yourself are never stopped)
- Summarize a task's multiple chats into a single task title using local Apple Intelligence
  - Turn off in Settings > General
- Drafts
  - Show an unsent draft in the sidebar
  - Keep drafts across restarts, including images
- Show Workflow runs in the chat and in their own info pane section
- Sort the info pane's pull requests and Linear issues by how the agent referenced them
- Show a pull request's review state on its link chip
- Animate status and title changes in the sidebar and info pane
- Show every release's changelog since the current version in the update window, not just the newest
- `plume stack undo`, `plume stack absorb` and `plume stack split --hunks`
- Better Codex support
  - Ask Codex a side question with `/btw`
  - Answer MCP requests in Codex chats
  - Switch between Code and Plan in the Codex composer
  - Fill the model menu from the models the CLI offers, and honor the CLI's default model
  - Show each chat's Claude or Codex icon when a task mixes the two
- Support GitLab merge requests, through `glab` (like GitHub pull requests)
  - See a merge request's status in the sidebar, Home, pins and chat links
  - Mention your merge requests with `!` (alongside the usual `@`) in the composer
  - Set up `glab` in Settings > Integrations > Code Hosting
- Labs (turn on in Settings > Labs)
  - Review GitHub pull requests in a Plume tab, a little rough for now
  - Reviews in the sidebar: open GitHub pull requests from your projects that need your attention
  - Run macOS VMs from a device tab
- Misc fixes
  - Turn bare Linear issue IDs like PLUME-123 into chips in the chat
  - Fix the Working indicator sometimes staying after a turn ends
  - Fix a crash when clicking a prompt in the minimap of a long chat
  - Resize the window more smoothly with a long chat open
  - Name the MCP tool in a permission prompt, not just "an MCP tool" (thanks Martin!)
  - Keep Home and Reviews visible at the top of the sidebar while scrolling
  - Show an I-beam over chat text
  - Stop showing a subagent as working forever after its session was interrupted
  - Show why an agent failed to start
  - Open files an agent generates from links in the chat
  - Keep a tab's chosen model alias, and give Haiku 5.5 its 1M context
  - Keep the Mac awake for Codex background work started from a shell
  - Collapse long messages between agents to about 3 lines

## 0.21.0-beta.4 (47)

- Labs: Reviews in the sidebar
  - Turn on the Reviews lab in Settings > Labs
  - See open GitHub pull requests from your projects that need your attention
  - Drag a review into any task to keep it with your work
- ⌘N now opens Home, ready to start a new task in the project you're on
  - New Terminal Task is on ⌘⌥N, and in the sidebar's + menu
  - New Task is now New Agent Task
  - You can rebind both shortcuts in Settings > Shortcuts
- Home and Reviews stay visible at the top of the sidebar even when scrolling
- Misc fixes
  - Name the MCP tool in a permission prompt, not just "an MCP tool" (thanks Martin!)
  - Tag a child's reply when it reached the parent
  - Show a child session's title more clearly on Home rows

## 0.21.0-beta.3 (46)

- Support GitLab merge requests, through `glab` (like GitHub pull requests)
  - See a merge request's status in the sidebar, Home, pins and chat links
  - Mention your merge requests with `!` (alongside the usual `@`) in the composer
  - Set up `glab` in Settings > Integrations > Code Hosting
- Labs: Review GitHub pull requests in a Plume tab
  - Be warned, this is a little rough right now
  - Turn on in Settings > Labs
  - Read the description, reviews, and checks in Overview
  - Comment on lines, reply to and resolve threads, and submit a review
  - Show a diff side by side, and expand the hidden lines around a change
  - Edit labels, reviewers and assignees, and merge, close or reopen the PR
- Better child sessions
  - Collapse a parent's child tabs behind a chevron
  - Hear from a child when it sends a note, instead of waiting for all children to finish
  - Let a parent message a child mid-turn
  - Let a parent close a child it started
- Show Workflow runs in their own info pane section
- Let agents lease iOS Simulators with `plume devices claim --kind=simulator`
- Cap number of device instances for agents
  - Cap how many simulators, emulators, and VMs run at once, and how many in total, in Settings > Integrations > Devices
  - Shut down an idle device Plume booted at the number cap or after 5 idle minutes
    - Devices you started yourself are never stopped
- Show each chat's Claude or Codex icon when a task mixes the two
- Misc fixes
  - Stop listing a Codex chat's own thread as a working subagent
  - Collapse long messages between agents even more (~3 lines showing)
  - Don't show "Searching..." over autocomplete suggestions with `@`, `#`, `!`, etc.
  - Show a message Plume sends an agent mid-turn as an event, not as your text
  - Highlight every `$skill` in the Codex composer

## 0.21.0-beta.2 (45)

- Show messages between agents as bubbles
  - Name the other agent beside each message, with its live status, and open it from there
  - Place a parent above the message, and a child or subagent below it
- Show Workflow runs in the chat
- Drafts
  - Show an unsent draft in the sidebar
  - Keep drafts across restarts, including images
- Summarize a task's multiple chats into a single task title using local Apple intelligence
  - Turn off in Settings > General
- Sort the info pane's pull requests and Linear issues by how the agent touched them
  - Linear issues: Pinned, Started, Created, Mentioned
  - Pull requests: Pinned, Edited, Mentioned
- Show a pull request's review state on its link chip
- Turn bare Linear issue IDs like PLUME-123 into chips in the chat
- Animate status and title changes in the sidebar and info pane
- `plume stack undo`, `plume stack absorb` and `plume stack split --hunks`
- Misc fixes
  - Show an I-beam over chat text
  - Resize the window more smoothly with a long chat open
  - Fix a crash when clicking a prompt in the minimap of a long chat
  - Stop showing a subagent as working forever after its session was interrupted
  - Show a gray dot for awaiting reply in the info pane
  - Show why an agent failed to start
  - Show a tab's last known branch when its folder is missing
  - Keep a tab's chosen model alias
  - Give Haiku 5.5 its 1M context
  - Warn about worktrees that overlap in `plume wt list`
  - Describe the emulator toolbar buttons in tooltips

## 0.21.0-beta.1 (44)

- Labs: Run macOS VMs, from a device tab
  - Turn on in Settings > Labs
- Better Codex support
  - Start child sessions from Codex chats, and Codex child sessions from Claude chats
  - Ask Codex a side question with `/btw`
  - Answer MCP requests in Codex chats
  - Switch between Code and Plan in the Codex composer
  - Fill the model menu from the models the CLI offers, and honor the CLI's default model
- Misc fixes (Codex mostly)
  - Open files an agent generates from links in the chat
  - Support linked folders in Codex chats
  - Detect Linear activity in Codex tabs
  - Keep the Mac awake for Codex background work started from a shell
  - Protect Codex resumes when another app opens the same thread
  - Report a child session that fails to start back to its parent
  - Keep symlinks in `plume tab new --directory`

## 0.20.0 (43)

- Let agents start child sessions in new tabs
  - Accept or dismiss sessions an agent proposes, from a card in the chat
  - Group a parent tab with its child sessions in the tab bar, and show them in the info pane
- Show each agent in a task in the sidebar
  - Jump directly to a tab from the sidebar
- Show Fable quota and usage credits
- Clean up the info pane
  - Show sections more clearly
  - Make it less overwhelming
  - Sort pull requests and Linear issues by status
  - Open a check's page when clicking it
- Revamp the conversation minimap
  - Move to the left side, to avoid conflicting with the info pane
  - More focus on prompts
  - Cleaner presentation
  - Differentiate prompts from questions/plans
  - Improve scrolling behavior on large conversations
- Show a merge conflict indicator on PRs
- Improve performance
  - Improve scrolling performance in long chats
  - Improve typing performance in the composer
  - Switch to a task with a long conversation much faster
  - Show a sent message much faster
  - Use much less CPU when an agent runs many subagents
- Show link chips for more links
  - Bare GitHub PR and Linear links
  - Linear Diffs PR links
  - claude.ai artifact links
- Let agents link a Linear issue to their task with `plume issue link`
- Show images an agent sends
- Compact a conversation from the context meter's popover
- Choose to open PR links in GitHub or Linear Diffs, in Settings > Projects
- Refresh a conversation's Claude process from its tab to update MCP/skills
- Rebind the composer's formatting shortcuts (Bold, Italic, Code, Link) in Settings > Shortcuts
- Page the transcript with Page Up and Page Down while typing
- Misc fixes
  - Animate text changes in the sidebar
  - Place a device tab's toolbar on the side that leaves the device the most room
  - Track folder, branch, and worktree at the tab level instead of task level
  - Order Home's Idle section by most recently opened
  - Link to the running version's release notes from Settings > About
  - Fix starting a worktree session in a Git LFS repository failing with "git-lfs: command not found"
  - A worktree that fails to create no longer leaves its new branch behind
  - A child's finished turn reports to its parent only when the parent started that turn
  - Show when plan mode runs a different model in the model chip, like when Haiku plans with Sonnet
  - Double-click the sidebar's edge to restore its default width, and cap how wide it gets
  - Group mentioned PRs in the info pane
  - Show Manual in the permission picker when Claude Code reports its "default" mode (which is manual)
  - Clear out stale window-size settings that piled up with each update
  - Use more clear icons for Linear's in-progress states
  - Click a subagent row in the chat to open its transcript
  - Offer "Always allow" choices on permission requests
  - Keep a task's branch row when another task in the same folder is deleted
  - Stop child processes from outliving Plume through inherited pipes

## 0.20.0-beta.2 (42)

- Let agents start child sessions in new tabs
  - Accept or dismiss sessions an agent proposes, from a card in the chat
  - Group a parent tab with its child sessions in the tab bar, and show them in the info pane
- Show each agent in a task in the sidebar
  - Jump directly to a tab from the sidebar
- Revamp the conversation minimap
  - Now on the left side, to avoid conflicting with the info pane
  - More focus on prompts
  - Cleaner presentation
  - Differentiate prompts from questions/plans
  - Improve scrolling behavior on large conversations
- Show Fable quota and usage credits
- Performance
  - Improve scrolling performance in long chats
  - Improve typing performance in the composer
  - Switch to a task with a long conversation much faster
  - Show a sent message much faster
- Show a red warning triangle on a PR chip when the PR has a merge conflict
- Compact a conversation from the context meter's popover
- Give each tab its own folder, branch and worktree
- Misc fixes
  - Show when plan mode runs a different model in the model chip, like when Haiku plans with Sonnet
  - Double-click the sidebar's edge to restore its default width, and cap how wide it gets
  - Group mentioned PRs in the info pane, and open their menu on click
  - Show Manual in the permission picker when Claude Code reports its default mode
  - Clear out stale window-size settings that piled up with each update

## 0.20.0-beta.1 (41)

- Clean up the info pane
  - Show sections more clearly
  - Make it less overwhelming
  - Sort pull requests and Linear issues by status
  - Open a check's page when clicking it
- Show link chips for more links
  - Bare GitHub PR and Linear links
  - Linear Diffs PR links
  - claude.ai artifact links
- Optionally open all PR links in GitHub or Linear Diffs, in Settings > Projects
- Show files an agent sends: images inline, other files as cards
- Restart a conversation's Claude process from its tab to clear transient bugs
- Rebind the composer's formatting shortcuts (Bold, Italic, Code, Link) in Settings > Shortcuts
- Page the transcript with Page Up and Page Down while typing
- Let agents link a Linear issue to their task with `plume issue link`
- Place a device tab's toolbar on the side that leaves the device the most room
- Order Home's Idle section by most recently opened
- Link to the running version's release notes from Settings > About
- Misc fixes
  - Show Linear's in-progress states as a progress pie, matching Linear
  - Click a subagent row in the chat to open its transcript
  - Offer "Always allow" choices on permission requests
  - Use far less CPU when an agent runs many subagents
  - Keep a task's branch row when another task in the same folder is deleted
  - Stop child processes from outliving Plume through inherited pipes

## 0.19.1 (40)

- Fix Beta updates

## 0.19.0 (39)

- Bundle Plume's agent skills, and offer to install them from Home
  - Teach agents to use `plume`, `plume devices`, `plume wt`, and `plume stack`
- Get Beta updates through Settings > Updates > Update source
- Update using the built-in updater, even when installed via Homebrew
- See subagents and background work on Home, as chips on each item
- Update rendering of plans and subagent transcripts to share the chat's renderer
  - This means all improvement to the main chat like copy/paste across items, link chips for GitHub/Linear, etc. all work in plans and subagents
- Improve Android device tabs
  - Pair a phone over Wi-Fi with a QR code or pairing code
  - Render emulators on the GPU, using about 95% less CPU
  - Copy/paste with the Mac clipboard into any device tab
  - Fold and unfold foldable emulators from the tab
  - Lower a physical device's video quality on a slow connection
  - Use less memory/CPU when streaming physical devices
  - Allow agents to specify phone/tablet/foldable instead of a specific model when reserving remote devices
- Make the info pane clearer
  - Show all PRs in the same section
  - List all check statuses for a given PR
  - Copy a Linear issue's link from its row
- Add the extended color palette, and match Home's sun and moon to your theme
- Misc fixes
  - Polish the composer
    - Keep code blocks and text inside list items, indented like CommonMark
    - Paste a URL over selected text to link it
  - Show a tooltip on file chips with the file's full path
  - Show new project/worktree/folder options at the top of their dropdowns
  - ⌘⇧H opens Home
  - On Home, choosing a group picks its project
  - Mark a task unread when its terminal rings the bell
  - Stop agents from outliving Plume after a crash
  - Fix a rare transcript issue when an agent moves into a worktree

## 0.18.0 (38)

- Add Home page
  - Keep track of all your chats
  - Prioritize conversations that need your attention
- Add `plume devices`
  - Manage your Android physical devices, emulators, and cloud devices in Plume
  - `claim` leases a free emulator or device and opens it in a split beside the agent
  - `claim --kind=remote` reserves a remote device from Google's Developer Device Platform, and `release` ends the (paid) reservation
  - Leases belong to the tab that claimed them
  - See which task holds a device from the sidebar
  - Also has `renew`, `installed`, `list`, and `prune` (analogous to my `device-pool` tool)
- Start a conversation in a project subfolder (thanks @martinGingerLabs!)
- Add additional folders outside the working directory (thanks @martinGingerLabs!)
  - Add one when creating a conversation or after it has started
- Pin multiple pull requests to a conversation, like Linear issues, and see them on the task's sidebar row
- Make the composer easier to use
  - Format with ⌘B, ⌘I, ⌘E, and ⌘K, on a selection or at the caret
  - Close a code fence automatically
  - Toggle plan mode with Shift+Tab
  - Show the current mode as a faint icon behind the text so it's more obvious
- Misc fixes
  - Link Linear issues and pull requests named in the conversation
  - Keep conversation statuses across relaunches
  - Scope Linear workspaces to a project, in Settings > Projects
  - Resize the info pane, and let it close and reopen with the window's width
  - Close the Linear pin popover when the info pane collapses
  - Copy small chat selections without markdown markers
  - Keep a chat's messages when its agent moves into or out of a worktree
  - Stop finished subagents from coming back as empty rows
  - Show interrupted tasks at full opacity in the sidebar
  - Show Plume's own slash commands with the feather icon

## 0.17.0 (37)

- Host Android emulators or mirror physical devices in a tab
  - Start, run, and control an Android emulator
  - Mirror a physical device over USB or ADB over WiFi (thanks to [`scrcpy`](https://github.com/genymobile/scrcpy))
  - Rotate, toggle auto-rotate, and send keyboard shortcuts to the device
  - Set up devices in Settings > Devices
- Reserve and stream a remote Android device through Google's [Developer Device Platform](https://docs.cloud.google.com/developer-device-platform/overview)
  - Connect your Google Cloud account through [the official `android` cli](https://developer.android.com/tools/agents/android-cli)
  - Pick from the list of all available device models
  - Automatically end the (paid) reservation when the tab closes
- Mention Linear issues, pull requests, and files in the composer with `@` and `#`
  - See mentions as chips with titles and status, in the composer and the chat
  - Narrow an `@` search with `@linear:`, `@pr:` or `@file:`
- Add the `plume` command-line tool
  - `plume wt` manages git worktrees, and opens them as Plume tabs (analogous to [my `wt` cli tool](https://github.com/ryanmoelter/cli-tools#wt--worktrees))
  - `plume stack` manages stacked branches and their PRs (analogous to [my `stack` cli tool](https://github.com/ryanmoelter/cli-tools#stack--stacked-branches))
  - `plume notify` posts a Plume notification for the tab it runs in (formerly `plume-notify`)
  - `plume tab new` opens a terminal tab in the current task
  - Set up shell integration and Nerd Font icons in Settings > Command line
  - More to come! This will be expanded

## 0.16.1 (36)

- Fix a bug that broke text field focusing on macOS 27
- Import conversations from the Claude desktop app
  - Add a button to import conversations from the empty task list
- Clear notifications once you view their source tab
- Move Remote Control controls from the composer to the info pane
- Add toggle to only keep awake for remote control while charging
- Keep Linear issues current with a background sync
- Misc fixes
  - Show slash commands as a prompt in the chat
  - Draw inline code as rounded chips in the chat
  - Fix notifications + unread from background terminal bells
  - Show at most six Linear issues in the info pane, with a toggle to show more
  - Switch and archive tasks with less delay
  - Reflect `/rename` commands in task names
  - Stop dimming tasks that only have terminal tabs
  - Handle system notes in the opening messages in a conversation (common for imported conversations)
  - Keep the minimap from opening when hovering beside the info pane
  - Open new windows at a reasonable size
  - Fix the window sometimes missing the theme's colors
  - Fade in the group header buttons on hover
  - Reorder the task context menu, and add icons to it

## 0.16.0 (35)

- Select chat text across messages, and copy it as markdown
- Connect Linear, in Settings > Integrations
  - See the Linear issues a conversation is working on in the sidebar and info pane
- See formatting as you type in the composer
  - Properly format lists, block quotes, and code blocks
  - Work better with list items, including using Tab and Shift-Tab to indent
  - Support undo/redo in the composer
- Import tasks from Orca, from File > Import from Orca… or Settings > General
- Misc fixes
  - Allow the composer to get bigger

## 0.15.0 (34)

- Add colors and icons to groups and tasks
- Show two tabs side by side in a split
- Fix artifacts not being available, and highlight artifacts in the chat and in the info pane
- Add an "unread" state for tasks and tabs
  - Mark one unread again from its context menu
- Send a queued message immediately, without stopping the turn or background agents
  - Add option to always deliver immediately in Settings > Agents
  - Assign a Send Now shortcut in Settings > Shortcuts
- Change the accent color used throughout the app, picked from the theme's palette in Settings > Visuals
  - Also visually see the theme's palette in Settings > Visuals
- See what's using your context from the statusline
- Misc fixes
  - Wait for running subagents before notifying that a turn finished
  - Fix multi-select questions not allowing multiple answers alongside the free-form one
  - Fix tasks getting stuck after moving between groups
  - Better notify when the sleep helper is misbehaving
  - Keep a hidden tab's directory current in the sidebar
  - Keep the keep-awake footer text from truncating
  - Tweak subagent presentation in info panel
  - Shorten collapsed agent messages

## 0.14.0 (33)

- Support `/btw` to have a side chat without interrupting the agent
- Add an info pane beside the chat
  - Shows the task's subagents, background tasks, and a link to the PR
  - Collapses in narrow windows
  - Replaces the subagent statuses below the latest chat message
- Track background tasks more accurately
- Show messages from subagents and other agents as agent messages
- Misc fixes
  - Widen tab titles, and truncate them at the end like the sidebar
  - Use a clearer "merged" PR icon
  - Bold the sidebar's PR status icons for legibility
  - Remove extra space around skill and system note rows in the chat
  - Reduce sidebar redraws when a branch's git state updates

## 0.13.4 (32)

- Fix chat issues
  - Fix text sometimes not showing up after display sleep if fade-by-word was on
  - Fix fade-by-word animation not working after display sleep
- Show resumed and nested subagents while they run
- ⌘W on a task with no tabs deletes it, instead of closing the window
- Misc fixes
  - Fix resumed Claude sessions starting in the wrong directory
  - Fix a closed tab's status sometimes sticking around
  - Fix the status badge squeezing long branch names in the sidebar
  - Fix a lack of opacity in sidebar's empty state
  - Reflect refusals for permission mode changes in the dropdown
  - Hide empty thinking blocks

## 0.13.3 (31)

- Press Esc to interrupt the agent, like in Claude Code
  - Turn it off in Settings → Shortcuts
- Choose a default model for new Claude tabs in Settings → Agents
- Fix bypass permissions not taking effect when switched on mid-conversation
- Fix 1M models showing as "200K"
  - Opus 5.5, Opus 5, and Sonnet 5 no longer list separate 200K variants
- Fix "Working…" sometimes staying in the chat after the agent finished
- Move the "Send message with" setting to Settings → Shortcuts
  - Change the default for new installs to send with return instead of cmd+return

## 0.13.2 (30)

- Fix the sleep helper not coming back after a Homebrew upgrade, for real this time
  - If you upgraded to 0.13.1 with `brew`, reinstall the helper once from Settings → Keep Awake

## 0.13.1 (29)

- Fix the sleep helper breaking and degrading Plume's performance after an upgrade
- Show a new "waiting" status when only subagents are working
  - Allow sending messages to the main agent while subagents run, if it's available
  - Fix the chat getting stuck on "working" after stopping a subagent
  - Fix tool search rows getting stuck on "working"
- Polish the sidebar
  - Lay out quotas side by side when there's room
  - Keep Claude quotas visible, even at 0% (OpenAI quotas still hide at 0%, since they report multiple quotas that most people don't use)
  - Clean up quota tooltips and popovers
  - Add a Remote Control toggle to a task's context menu
- Confirm before archiving or deleting a task while its agent is mid-turn
- Fix branch/worktree labels in the statusline
- Plans
  - Open the plan by clicking a proposed plan in the chat
  - Dismiss the plan by clicking outside it or anywhere on its title row
  - Outline the plan feedback field instead of filling it
- Composer
  - Add icons to the effort and mode menus
  - Stop graying out the mode and model menus in new and restored chats
- Chat
  - Leave a little room above a sent message when scrolling to it, and stop scrolling to system notes
  - Show agent type, context size, and elapsed time on subagent rows
  - Rebalance the minimap so long responses stand out without taking over
  - Fix a slash command as the first message in a conversation
- Keep ⌘, ⌘H, and ⌘Q working while a terminal has focus

## 0.13.0 (28)

- Run Codex agents (beta), eventually with full parity to Claude Code
  - This is beta because while a lot of the functionality is there, it hasn't been comprehensively tested yet
- Auto-update Plume
  - Plume never interrupts you, instead putting an unobtrusive banner in the sidebar
  - Respects whether you installed it through the DMG or `brew`
- Overhaul settings pages
  - Massively improve organization and clarity
  - Remove slop comments and instructions
  - Add an about page with the current version
- Show the task title in the window's title bar
- Fix new chats not getting a nice title
- Polish
  - Improve response animation in the chat (it feels much nicer now)
  - Animate quota usage changes

## 0.12.0 (27)

- Add Opus 5.5 support, and support future models
  - Picking e.g. "Opus" has always given you the latest version, and now Plume will properly show its version once the chat starts
  - Surprisingly, there's no easy way for us to get an up-to-date list of supported models from `claude` until we start a conversation
- Create and delete worktrees for tasks, no longer in beta
- Fix drag + drop for tabs and tasks
  - Drag a tab onto another task to move it there, or drag it along the tab strip to reorder it
  - Move a tab out into a new task of its own
  - Reorder tasks and groups in the sidebar by dragging
- Rebind the next/previous tab and task shortcuts in Settings
- Prompt for Full Disk Access on first launch, and show its status in Settings with a link to change it
- Fix the sidebar not being glassy
  - Still respects your theme through translucency, and automatically setting the light/dark window theme to match your ghostty theme.
- Polish chat experience
  - Streamed text fades in by word instead of typing out by character
  - Fix pasted text showing HTML tags
  - Show messages from other agents as a bubble with the sender's name
- Fix image drag + drop
- Fix send button being disabled when you return to a tab that already has text, and put the caret at the end of existing text
- Statusline & quota bars
  - Make the quota bars longer in the statusline (context stays the same size)
  - Tweak the pacing dot's presentation to improve clarity
  - Fix the sidebar quota display not using your theme's colors
- Fix folders under an already-trusted repository not counting as trusted, and show an error when an agent refuses to start
- Fix agents outliving Plume when it quits, and a restarted tab resuming a session another process was still writing
- Don't notify when an automatic resume fails on startup
- Install with Homebrew! `brew install ryanmoelter/tap/plume`

## 0.11.0 (26)

- Send images in chat
  - Drag + drop, or paste with ⌘V
  - Render attached images in the composer while writing, and in the chat afterward
- Run shell commands from the composer with a leading `!`
  - Pass the command and its output to the agent
  - Running commands show above the composer with the option to kill them
- Share current quota status across chats and add some details
  - Also shows in the sidebar
  - Add a pacing dot on each bar showing what percentage of the quota's time limit has elapsed, so you know if you'll run out of tokens at your current pace
  - Show the actual date and time of the reset in the tooltip on hover
  - Update the remaining quota times without new messages
  - The quota display dims after a while to show that it might not be accurate anymore (e.g. if you use Claude from another device)
- Generate task/tab titles from the agent for agent sessions, instead of using the first message
- Add Manual permission mode, and hide Bypass Permissions behind a setting (I recommend you use Auto mode instead)
- Fix branch and PR states not loading until you open the task
- Fix background work (e.g. a monitor) not being named in the Keep Awake reasons
- Fix a monitor keeping the app awake until its timer expired, rather than when it was done running

## 0.10.0 (25)

- Import your workspaces and tabs from cmux
  - **File → Import from cmux…** and pick what gets imported
  - Agent conversations come with their history and can pick up where they left off
  - Re-run it again later and optionally replace already-imported tasks/workspaces
- Code in chat now uses your terminal font
  - Reads `font-family`, `font-weight` and `font-style` from your ghostty config
  - Bundles Cascadia Code NF SemiLight as the default (my personal favorite monospace font)
  - A size multiplier in Settings lets you match x-heights against the prose font
- Choose whether Remote Control alone keeps your Mac awake
- Fix keyboard shortcuts being swallowed while a terminal is focused
- Fix some minor layout issues
  - Properly center the chat in the window
  - Shrink the minimap when at small window widths
- Fix tabs forgetting which directory they were working in on restore
- A plan waiting for approval always shows in a bar along the top of the composer, and otherwise lives less prominently in the composer
- Fix permission prompt alignment
- Archived tasks show relative dates
- Remove Archive option on tasks that never started
- Fix renaming a task/group in the sidebar not focusing the field sometimes
- Change the working status word every ~30s while an agent works

## 0.9.0 (24)

- Keep your Mac awake with the lid closed
  - Connect to your phone hotspot, throw your Mac in your bag, and know that Plume will put it to sleep if it gets too hot
  - Add a battery cutoff to Keep Awake ("Allow sleep below X%" when on battery)
  - Add a temperature cutoff to Keep Awake
  - Install the sleep helper from the Keep Awake popover and approve it once in Login Items
  - The sidebar Keep Awake row turns red while the lid override is active
  - The helper releases the override if Plume quits or crashes, sweeps it at every boot, and puts a shut Mac to sleep as soon as the override ends
- Keep Awake now covers background work, even if the turn finishes
  - Monitor, background Bash, and Workflow tasks
- Fix a headless agent showing as idle for a whole turn started by a task notification
- Reworded the Keep Awake popover and its Settings section

## 0.8.3 (23)

- Improve the experience starting an agent conversation
  - Add clear dropdowns for project and worktree
  - Project dropdown now skips worktree folders in favor of the project's root
- Fix clicking a link in the chat freezing Plume
- Fix archiving a task leaving its agents running
- Fix a failing chat waiting forever to start; show an error instead
- Updated the guidance around when closing the lid sleeps the Mac (more stay awake changes coming soon!)
- Made tasks that are resumed or not started dimmer than the rest, to highlight tasks that are in progress and may need your attention

## 0.8.1 (21)

- Fix lag while scrolling when any agent is working.

## 0.8.0 (20)

- Replace the chat list with a custom layout, on by default.
  - Scrolling long chats and large blocks no longer hangs!
  - Code blocks draw full-height.
  - A sent prompt moves to the top of the chat, with room below for the reply.
  - Subagent rows fold away behind the composer.
  - Jump to bottom animates.
  - To switch back, turn off "Use the new chat layout" in Settings.
- Small fixes:
  - Put the timestamp and copy button under the reply's text instead of after its tool calls, and show them once the turn finishes.
  - Show a battery icon in the keep-awake row when being on battery is keeping the Mac from staying awake.
  - Stop showing Claude Code's instructions after the answer on answered questions.

## 0.7.0 (19)

- Keep the computer awake, automagically
  - Auto mode will keep the mac awake while agents are working or remote control is on.
  - Auto mode will **not** keep the mac awake if you're on battery (unless you set "keep awake on battery")
  - Close the lid to always put the computer to sleep. This keeps the computer off when it's e.g. in your backpack.
  - Show what is holding the computer awake in the sidebar.
  - You can also set Plume to always keep the mac awake, or never do so.
- Add syntax highlighting for code blocks.
- Add a timestamp and "copy in markdown" button to each message, and a copy button to tables.
- Nested and multi-level markdown lists render correctly and copy back with their depth intact.
- Tweak spacing between messages/tool calls.
- Make the status indicator more accurate.
- Better report subagent "done" statuses, even for interrupted/orphaned subagents.
  - If a subagent still gets stuck, you can mark it as done manually in the right click menu.
- Experimental: Add a new `plume-notify` helper inside the app bundle. Install it to `~/.local/bin` from **Settings → Command Line**.
- Polish the archive view: sort by most recent and polish UI.

## 0.6.1 (18)

- Update groups in the sidebar.
  - Add a expand/collapse toggle.
  - Add a "create task" button.
  - Drag + drop to reorder groups.
- Add a status icon in the sidebar for each subagent on a task.
- Add a default color palette, which is still overridden by any theme in your ghostty config.
- Show why a mermaid diagram fell back to a code block, instead of only logging it.
- Better detect working vs. dead subagents.
- Update selected tab/task visuals.

## 0.6.0 (17)

- Add a real app icon
- Make the chat/subagent statuses more accurate, including adding a working timer
- Update status icons and make them consistent across all surfaces in the app
- Show "Sautéing" and other fun verbs for the working indicator
- Better detect "done" subagents, especially on app start
- Show remote control state on the agent row
- Update scrolling to be less likely to hang (there's still outstanding work to do here unfortunately)

No proper release DMG for this because the next release happened too quickly after it.

## 0.5.1 (16)

First signed release!
