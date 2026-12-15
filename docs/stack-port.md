# Porting `stack` into `plume stack`

PLUME-317 ported Ryan's Python `stack` tool (`dotfiles/cli-tools/src/stack`, version 0.1.2, and `src/_common/`) into the `plume` CLI as `plume stack …`. A `stack` executable name, or the `stack` alias from `plume init zsh --aliases` (or `--alias stack`), routes to the same code. This page records the decisions behind the port and maps the Python to the Swift, so a change to either side can find its counterpart. `docs/wt-port.md` covers the shared layers: settings, the forge backends, `TerminalUI`, and the imported git config.

## Decisions

- Every subcommand and alias ports, with the same flags, output and `--json` shape: `list`/`l`/`ls`, `la`, `create`/`c`, `split`, `track`, `untrack`, `checkout`/`co`, `prev`, `next`, `first`, `last`, `restack`, `submit`, `sync`, `setup`, `help`, and the hidden `__complete`. `stack init` fails and points at `plume init zsh`, as `wt init` does.
- The state file stays byte-compatible, so the Python tool and `plume stack` can share a repository. It is `<git-common-dir>/stack/branches.json`, shaped `{"version": 2, "branches": {name: {"parent", "base"}}}`. `StackJSON` renders it exactly as Python's `json.dump(indent=2, sort_keys=True)` does: keys sorted by code point, non-ASCII escaped as `\uXXXX` with surrogate pairs, and a trailing newline. The write goes through `mkstemp` and `rename`, so the file keeps mode 0600. Saving an empty state deletes the file. Legacy per-stack `*.json` files merge in sorted order, with the first entry for a branch winning, and are deleted on the next save.
- Two state rules are stricter than Python's. A file that fails to parse, or whose `branches` is missing or holds an entry without a string `parent` and `base`, counts as unreadable. Python skipped such a file and then overwrote it. The Swift tool moves it aside as `<name>.unreadable-<yyyyMMdd-HHmmss>` before it writes, and warns. A file with a version above 2 makes every save fail, so an older tool never downgrades a newer tool's state.
- Settings come from Settings ▸ Projects through `ProjectSettings`, as for `wt`: `baseBranch`, `branchPrefix`, `forge` and `ignoredPendingChecks`, plus the global Nerd Font mode. The tool reads no git config. The trunk is the configured base branch, else `origin/HEAD`, else `main`. The branch prefix is normalized as `wt` normalizes it, and has no `user.email` fallback.
- `stack setup` sends `settings.open` for the `projects` section. When the app refuses or is not running, it prints where the settings live. The interactive setup prompts do not port.
- Python cached whether a repository has GitHub native stacks in `git config stack.githubStacksEnabled`. The Swift tool caches it in `<git-common-dir>/stack/github-stacks-enabled`, which holds `true` or `false`. Delete the file to probe again.
- gh and glab stay soft dependencies. `list` works without them. `submit` and `sync` need a forge, and without one fail with "no GitHub or GitLab remote detected — set the forge for this repository in Plume's Settings ▸ Projects". GitLab stays supported. GitHub's native stack fields (`stack`, `stackEntry`) ride the PR query only when `stack` asks for them (`GitHubQuery.build(includeStacks:)`), so `wt` and the app's sidebar query is unchanged.
- `restack` replays commits in a dry run with `git commit-tree --no-gpg-sign`. The replayed commits are thrown away, and a signing prompt there would stall the command.
- A bare `stack`, `help`, `-h` and `--help` print the usage and succeed, outside a repository too. Outside a repository they omit the resolved settings. `__complete` prints nothing and succeeds there.
- The plain-glyph marker for a GitHub native stack member is `≡`. The Nerd Font glyph is U+F51E.
- Unlike the Python tool, `list` on a terminal of known width never lets a line wrap, as `wt list` does (`docs/wt-port.md`). The tree glyphs, the current-branch marker, the count labels and the PR chips keep their full width. The branch names narrow instead, all to one cap, down to 8 columns (`Stack.fittedNameFloor`), measured in display columns and cut with `TerminalUI.truncate`. If a line is still too wide, its tail is cut. Each frame fits around the chips it prints, so the names can shift when PR status arrives. Because a frame is then one screen row per line, `LiveRedraw` rewinds exactly the line count. Piped output, `--json` and a terminal of unknown width are never cut, and keep Python's alignment by code points.

### Safety

- A push is always `--force-with-lease`, so it never drops commits the remote has that this clone has not seen.
- `sync` deletes a merged PR's branch only when the local head equals the PR's `headRefOid`. A branch with extra local commits is left alone, with its whole stack, and `sync` exits 1.
- A restack that stops on a conflict exits 3 and leaves git's rebase in place. The state is saved after each branch, so a rerun resumes where it stopped.
- `restack` refuses a detached HEAD, a rebase in progress and a dirty working tree. A branch checked out in another worktree is rebased there, and only when that worktree is clean.
- Adopting `origin/<branch>` replaces local commits only when the reflog of `refs/remotes/origin/<branch>` shows the local head was once pushed there.
- `stack` never stashes.
- `restack`, `sync`, `split`, `absorb` and `create --insert` record an undo snapshot first, under the lock (`StackUndo.swift`). It holds every local branch tip, the state, the command and the checkout, as `<git-common-dir>/stack/undo/<yyyyMMdd-HHmmss-SSS>-<counter>.json`. It is a subdirectory because the state store merges every `*.json` beside `branches.json`. The newest 20 are kept, and a command that changed nothing drops its snapshot. `undo` restores only branches tracked then or now: it moves, recreates or deletes each one, saves the old state, and returns the checkout to where the command started. It refuses a dirty tree, and resets a branch checked out in another clean worktree there. It never touches the remote. Undo records its own snapshot, so a second undo redoes. After `absorb` and `split --hunks`, whose snapshots set `keepsIndex`, undo allows a dirty tree and touches neither the index nor the working tree. It moves the checked-out branch with `reset --soft` and the checkout with `symbolic-ref`, so the changes come back staged. That is right only from the checkout the command left, so such a snapshot records it as `leftOn`, and undo refuses from any other worktree or branch. A command that fails before finishing drops its snapshot when it changed nothing; a restack stopped on a conflict keeps it. The Python tool has no `undo`.
- `absorb` (`StackAbsorb.swift`, the Python tool has none) diffs the index with `--unified=1` and blames each hunk's old side at `HEAD`. A hunk goes to the newest stack commit among the lines it removes, or among its context lines when it only adds. Every old-side line must be unchanged since that commit, and the hunk must apply to that commit's tree, or the hunk stays staged. The stack is the current branch's path down to trunk, which must be linear and restacked. The rewrite never touches the index or the working tree. It replays each commit from the oldest target up with `merge-tree`, applies each fixup through a scratch `GIT_INDEX_FILE`, and keeps authorship like a rebase. It checks that the final tree equals `HEAD` plus the absorbed hunks before moving any ref. Branches forking off a rewritten one are restacked only when the tree is clean.
- `split --hunks` (`StackSplitHunks.swift`, the Python tool has none) numbers the hunks of `git diff HEAD --unified=1 --binary` plus each untracked file, diffed with `--no-index` against `/dev/null`. A binary or mode change is one whole-file unit. `--map` builds each new branch's tree by applying its hunks to the previous one through a scratch index, and commits it with `commit-tree`. Nothing moves until every tree builds. Then it creates the branches, points `HEAD` at the top one with `symbolic-ref` and resets only the index, so the working tree keeps the hunks left out. Both it and `absorb` refuse while a rebase, merge, cherry-pick or revert is in progress. The CLI decodes git output as UTF-8, so a file whose diff isn't UTF-8 can't be carried: `absorb` leaves it staged and `split --hunks` refuses to assign it.

## In the app

The info pane shows the stack holding a chat tab's branch as a Stack subgroup of its Pull requests section (PLUME-225). It reads state only: it never writes `branches.json` and runs nothing that moves a branch.

- `StackSnapshotLoader` (`Plume/Workspace/Stack/`) reads the state with `StackContext.loadState()`, so a prune the CLI would flush stays in memory. It takes the trunk from Settings ▸ Projects as `detect` does, but builds the `StackContext` itself, with no socket client and no `fzf` lookup.
- `StackStore` keeps one snapshot per watched checkout. It reads again when the checkout's `GitState` changes, when the state directory changes, and every 60 seconds for parents moved from another checkout. The state directory is watched only once it exists, and while it is missing the store skips the git read, checking only for the directory. While a rebase holds HEAD detached, as during `restack`, it keeps the last stack rather than clearing it.
- Pull requests come from one lookup for the stack's pushed branches (an upstream or an `origin/<branch>`) through the app's `ForgeClient`, not `StackForge`. `StackForge` runs `gh` through `/usr/bin/env`, which a Finder-launched app cannot find; `GHCommand` runs it through a login shell. The lookup follows `showsPullRequestStatus` and `PullRequestStore`'s poll interval. A failed lookup keeps the last answer on screen and marks the Stack header with a warning symbol whose help says a pull request may be missing. Only the 60-second read and the forge poll retry it, never a git change, so a forge that is down isn't asked again on every edit. A new origin or forge drops the last answer and the old repository's failure, and looks up at once; a response for the old one is discarded. The restack marker is read per branch, so a branch git can't read loses only its own marker. A branch never pushed is never looked up, because the forge matches by head branch name and could return someone else's pull request.
- The rows follow `list`'s graph (`GraphRenderer.emitSubtree`): each branch below the branches stacked on it, its last child continuing its lane and every other child one lane right, and the trunk as a small muted dot at the bottom. `StackFacts.graphOrder` builds the order and lanes; `StackFacts.layout(openedBranches:)` turns them into drawn rows, each naming the row it hangs from. Each branch's node is its pull request's status glyph, a draft's at full strength, or a small solid dot without one, the trunk's size but not muted. Lane 1 is the pane's icon column, so a linear chain keeps its glyphs where other rows keep their icons. Each further lane's center sits where the lane before it starts its names (`StackGraphLayout.laneStep`, half the icon column plus the column spacing), so a fork's track runs under its parent's name. The trunk's dot sits at the leading edge of lane 1's column, and its name lines up with lane 1's names, so it never pushes lane 1 right. A branch row has two lines, like a pinned pull request row: the name, bold when current, with its restack and behind-trunk markers right after it and the open mark at the trailing edge; then the pull request's number, or a muted "No pull request", with the row's actions menu at the trailing edge. The node centers on the first line. The trunk and fold rows keep one line. A fold row's restack and behind-trunk markers sit right after its text, as on a branch row. A branch's name indents with its lane, and so do its second line and the current branch's checks row, so a line never crosses them. A parent loop in `branches.json` draws each branch once.
- Lines are one overlay above the rows (`StackGraphLines`), so a hover wash never hides them, and it takes no clicks. It reads each node glyph's bounds from anchor preferences, so lines span rows of any height, such as the current branch's checks row. Every line stops 2 points short of the glyphs it joins (`StackGraphLayout.nodeGap`), the trunk's dot and fold nodes included. A fork's line bends in a smooth S from its node into its parent's lane, reaching it by the bottom edge of the fork's row, where `list` prints `├─╯`, and runs straight on to the parent; there is no separate join row. Finishing the bend within the row leaves a second fork below it its lane to itself. The root's line bends the same way into the top of the trunk's dot. While the trunk has commits the root doesn't sit on (`StackFacts.isTrunkAhead`, the root's behind-trunk marker), a dashed line rises from 2 points above the trunk's dot, at the dot's x, up into the root's row, stopping short of the root's glyph and never above that row's top. It runs under the root's curve near the dot, then shows alone as the curve moves right, so the two read as a Y. It is opaque up to the bottom of the root's row and fades linearly to clear by its top (`StackGraphLayout.trunkFade`, a gradient in the overlay's own coordinates), so it dies out over the row's second line. Every line strokes in the opaque line color inside one layer, and the layer takes the color's opacity once, so overlapping lines never darken and the trunk's line grows out of the root's curve at the same strength. The trunk row's control value reads `trunk-ahead`.
- A run of two or more branches more than two hops from the current branch (`StackGraph.distances`) folds into one "N more" row, but only while the run stays on one lane with each branch the parent of the one above it. A fold never spans a fork. Lines through a fold row are dashed. Opening a fold records its branches in `AppSettings.openedStackFolds`, scoped by the repository's git common dir with symlinks resolved. A run shows open while any of its branches is recorded, so it stays open as the current branch moves and the run changes shape. An open run shows a "Hide N" header on its lane above its rows, which folds it again and removes its branches; lines into the run's top branch end at the header, and the header has a line down to that branch only when one comes in from above. The list keeps the newest 200 branches across every repository.
- `StackGraphLayout.symbol` (`square.stack.3d.up`) marks stacks everywhere: the Stack subgroup header, between its title and count, and the collapsed pane. The restack marker takes the first of `restackSymbolCandidates` that resolves on the running system. It is neutral rather than tinted, since a tint reads as clickable. On a row its help is "Needs restack"; the collapsed headers and fold rows count branches instead.
- Stack replaces the Edited subgroup when the branch is in a stack, since the branch's own pull request is the current row. The order is Stack, Pinned, Mentioned. A mention of a pull request the stack shows is left out of Mentioned, while a pin stays. The current row shows the branch's own pull request from `PullRequestStore` before the stack lookup's answer, but only once the branch is pushed, and only while `PullRequestStore` looked it up for this branch in the stack's repository. The collapsed pane's chip follows the current row. The checks row sits under it only while the two name the same pull request. With PR status off, the stack still shows, without pull requests, and the header has no pin button.
- The section header counts each pull request in the stack once, folded ones included, plus pinned ones, and never mentioned ones. The Linear header follows the same rule and counts only working issues.

### Driving it offline

`PLUME_STACK_FIXTURE=<scenario>` swaps the forge for `FakeStackForgeClient`. `mixed` (also an empty value) gives branches open, draft, merged, closed and no pull request in turn, in code-point order of first lookup, numbered from #101. `none` gives none, and `failing` fails every lookup with an approximation of `gh`'s offline error. `PLUME_STACK_FIXTURE_PRS=a=open,b=draft,c=merged,d=closed,e=none` fixes named branches, and `PLUME_STACK_FIXTURE_DELAY=<seconds>` slows every lookup. Under the fixture the current row never takes the branch's live pull request from `PullRequestStore`, so every row comes from the fake. To add a scenario, add a case to `FakeStackForgeServer.Scenario`, give it its assignments in `settle(_:)`, and cover it in `FakeStackForgeTests`.

The git side is a real repository. Only branches with an upstream or an `origin/<branch>` are looked up, so the recipe pushes them to a local bare remote:

```
R=$TMPDIR/stack-fixture && rm -rf "$R" && git init -q -b main "$R" && cd "$R"
git -c commit.gpgsign=false commit -q --allow-empty -m root
for b in one two three four five; do git checkout -q -b $b && git -c commit.gpgsign=false commit -q --allow-empty -m $b; done
git checkout -q -b side one && git -c commit.gpgsign=false commit -q --allow-empty -m side
B() { git rev-parse "$1"; }
mkdir -p .git/stack && cat > .git/stack/branches.json <<JSON
{"version":2,"branches":{
 "one":{"parent":"main","base":"$(B main)"},
 "two":{"parent":"one","base":"$(B one)"},
 "three":{"parent":"two","base":"$(B two)"},
 "four":{"parent":"three","base":"$(B three)"},
 "five":{"parent":"four","base":"$(B four)"},
 "side":{"parent":"one","base":"$(B one)"}}}
JSON
git checkout -q two
git init -q --bare "$R.git" && git remote add origin "$R.git"
git push -q -u origin one two three four five side
```

Launch the debug build with the fake:

```
PLUME_STACK_FIXTURE=mixed <DerivedData>/Build/Products/Debug/Plume.app/Contents/MacOS/Plume
```

Point a chat tab at the repository and check out a branch there. Check out `side` or `one` to see a fold row: from `two`, every branch is within two hops. To show a restack marker, commit on a parent (`git checkout one && git -c commit.gpgsign=false commit --allow-empty -m more`); every branch above it then needs a restack. Committing on `main` marks `one` as behind the trunk. A branch created and tracked without a push shows no pull request, whatever the fake holds.

## Python to Swift

| Python | Swift |
|---|---|
| `stack_dir`, `state_path`, `load_state`, `save_state`, `state_lock`, `load_and_flush_locked`, `load_and_flush` | `Shared/CLI/Stack/StackState.swift`, `StackJSON.swift`, and `StackContext.swift` (`loadState`, `loadAndFlushLocked`, `loadAndFlush`, `saveState`) |
| `root_of`, `stack_of`, `children_of`, `roots_of`, `topo_order`, `depth_map`, `subtree`, `path_to`, `parent_is_trunk`, `github_stack_drift`, `plan_stack_update` | `Shared/CLI/Stack/StackGraph.swift` (`StackGraph`) |
| `parent_tip`, `needs_restack`, `behind_trunk`, `cascaded_needs_restack`, `commits_over_parent`, `trunk_distance`, `replay_floor` | `StackGraph.swift` (`StackContext` extension) |
| `_common/gitcore.py`: `Git`, as `stack` uses it | `Shared/CLI/Stack/StackGit.swift` (`StackGit`, `ProcessStackGit`) |
| `select_forge`, `require_forge`, `forge_icon_for`, `Ctx` setup in `main` | `Shared/CLI/Stack/StackContext.swift` (`StackContext.detect`, `requireForge`) |
| `_common/forge.py`: `Gh` and `Gl` (`require`, `pr_edit`, `pr_create`, the stack API) | `Shared/CLI/Stack/StackForge.swift` (`GitHubStackForge`, `GitLabStackForge`, `GitHubStackAPI`) |
| `_github_stack_dict`, the stack fields of `_GITHUB_PR_NODE` | `Shared/Forge/GitHubQuery.swift` (`includeStacks`, `stackMembership`) |
| `_graph_prefix`, `_note`, `render_stacks`, `collect_prs`, `print_stacks_live`, `cmd_list` | `Shared/CLI/Stack/StackList.swift` |
| `cmd_create`, `cmd_split`, `parse_split_args`, `interactive_split`, `track_with_parent`, `track_chain`, `cmd_track`, `cmd_untrack`, `cmd_checkout`, `nav_context`, `cmd_nav` | `Shared/CLI/Stack/StackShape.swift` |
| `require_current_tracked`, `rebase_in_progress`, `restack_preflight`, `origin_tip`, `remote_restack`, `former_origin_tips`, `rebase_branch`, `restack_stack`, `interactive_restack`, `warn_descendants_need_restack`, `cmd_restack` | `Shared/CLI/Stack/StackRestack.swift` |
| `push_branch`, `retarget_pr`, `sync_github_stack`, `cmd_submit`, `cmd_sync` | `Shared/CLI/Stack/StackSubmit.swift` |
| `cmd_setup`, `cmd_complete`, `usage`, `main` | `Shared/CLI/Stack/StackMain.swift` (`Stack.main`, `Stack.run`), routed from `CLICommandLine` and `PlumeCLI/main.swift` |
| `cmd_init`, `STACK_ZSH_INIT` | `Shared/CLI/ShellIntegration.swift` (`plume init zsh [--aliases] [--alias NAME]`) |

## Tests

| Python | Swift |
|---|---|
| `tests/load_stack.py`, `tests/fakes.py` | `PlumeTests/CLI/Stack/StackTestSupport.swift` |
| `test_stack_state.py` | `StackStateTests.swift`, `StackJSONTests.swift` |
| `test_stack_list.py` | `StackListTests.swift`, and `StackListFitTests.swift` for the terminal-width fit |
| `test_stack_restack.py` | `StackRestackTests.swift` |
| `test_stack_sync.py` | `StackSyncTests.swift` |
| none (command dispatch, shape and navigation commands, shell integration) | `StackMainTests.swift`, `CLICommandLineTests.swift`, `CommandLineHelperTests.swift` |
