---
name: release-cycle
description: Turn the roadmap's To do queue in Linear into a shipped release. Coordinator stays small; parallel worktree agents implement; merge to a release branch, debug-build for manual evaluation, iterate, then release per docs/releasing.md.
---

# Release cycle

Run this when the user says "make the next release" or asks to work through the roadmap queue. You are the **coordinator**. Keep your own context small: read only the roadmap (through the `roadmap` skill), `docs/releasing.md`, and agent reports. Delegate every implementation, build, and verification to subagents.

## Inputs

- Optional: extra items beyond the To do queue. Recommend two or three cheap, high-value Backlog issues — prefer small estimates — and ask which to include. Always ask about a `Needs decision` issue before pulling it in — the decision in its description has to be settled first.
- Target version. Default: bump the minor for a feature release, the patch for fixes only.

## 1. Plan the packages

Pull `main` first (`git pull --ff-only`) and read the latest `v*` tag without a suffix: `git tag --list 'v*' --sort=-v:refname | grep -v -e - | head -1`. Beta tags (`v0.20.0-beta.1`) are not releases, and neither is the retired `beta-feed` tag. A checkout can sit releases behind, and planning against it gets both the footprints and the version wrong. The next version follows that tag, not the version the user names from memory. This tag is `<last-tag>` below.

Invoke the `roadmap` skill to list the To do queue, and read each issue's description. Group the queued issues into work packages so that **no two packages edit the same files**. An issue names files only where they matter, so read the code to find the real footprint before clustering.

- Pick each package's **runner**. Use a **child session** (`mcp__plume__start_session`) if any of these apply:
  - It's user-visible, and the issue leaves the look, feel, motion or copy open.
  - It carries a design choice the user hasn't settled, or a recently settled `Needs decision`.
  - The user would plausibly say "not quite, try…" after seeing it. When in doubt, apply this test.

  Use a **subagent** (`Agent`) for everything else: S fixes with a clear repro, internal, protocol or backend work, and every cross-cutting sweep, merge conflict, verifier, Release build, media capture and doc edit. A child session lets the user iterate with the implementer in its own tab, and it keeps its context across rounds. If `mcp__plume__start_session` is unavailable (a terminal tab, or outside Plume), every package uses a subagent.
- S-only groups (estimate 2) go to **Sonnet**; anything M or larger (estimate 3+), unsized, or touching the headless wire protocol, goes to **Opus**. Always set `model` explicitly.
- Cross-cutting passes (accessibility identifiers, a styling sweep) touch every view. Run them **after** the merge, on the release branch, not in parallel.
- Note the seams where packages share a file anyway (`ChatTabView`, `ChatComposer` are the usual ones) and tell each agent which other agents are in that file so they keep their footprint minimal.
- Skip a provider-specific issue whose CLI isn't installed on this machine (`command -v codex`), and say which ones you skipped.

### Schedule

- **Run at most 6 packages at once**, subagents and child sessions together, to spare the machine. Order the packages by priority, and keep a child queue and a subagent queue.
- **Keep at least one subagent running** while subagent work remains, so the work that needs no input keeps moving while the user iterates in child sessions. If the next child package is blocked on another merge, give its slot to a subagent.
- **Put large, low-value work last**, such as test infrastructure or an L item at Medium priority. The high-priority items should reach a beta first.
- **Plan betas at milestones.** Cut one with `release-beta` once the high-priority set has merged and been verified, and again after each later batch of significant work.
- Refer to Linear issues by their full ID (`PLUME-123`), never a bare number. Plume renders the full ID as a chip.

Write the package table into the plan file before launching anything, with a column for each package's runner and model. Plan mode refuses `start_session`, so leave plan mode before starting a child session.

Once the plan is approved, create the release issue as a placeholder through the `roadmap` skill. Title it `Release <version>`, put it in team Plume, project Admin, and set it to In Progress. Its description is `GitHub release: *link added on publish.*`. Its `relatedTo` lists the previous release's `Release <version>` issue and every issue planned for this release. Add an issue to it if it joins mid-cycle, and remove one if it drops out.

`<prefix>` in the commands below is the branch prefix of whoever runs the cycle, such as `ryanm`. Pass it to every agent.

## 2. Launch implementers

### Subagent packages

One `Agent` call per subagent package, all in one message, with `isolation: "worktree"` and the chosen `model`. Each prompt carries the package description plus the rule block below verbatim.

```
You are running inside a dedicated git worktree of <repo root>. First run `pwd` to learn your
worktree root. HARD BOUNDARY: every file you read, edit, build, or run a command against must live
under that root. Never cd out of it, never touch the parent repo or sibling worktrees.

Read CLAUDE.md at your worktree root first and follow it. Your assigned Linear issues state the items; read each one, then read the code before planning.

- Create a branch: `git checkout -b <prefix>/<slug>`. Commit on it, early and often.
  Before you report, reorganize it into individually reviewable commits, per CLAUDE.md's Commits section.
- NEVER run `git stash`. The stash ref is shared by every worktree, so a concurrent agent's pop takes your
  entry and you get theirs. Use `git worktree`-local means instead: commit a WIP, or copy files aside.
- Verify with `xcodebuild -scheme Plume -destination 'platform=macOS' build` and
  `xcodebuild -scheme Plume -destination 'platform=macOS' test -only-testing:PlumeTests -test-timeouts-enabled YES -default-test-execution-time-allowance 300`.
  Confirm test names scroll past. Two suites fail in ANY worktree for environmental reasons:
  `SessionJSONLReaderTests.encodingResolvesADirectoryClaudeCodeHasUsed` and `SurfaceCommandTests`.
  Report those as environmental (`docs/testing.md`); anything else is yours to fix. Add tests for pure logic.
- Build what an agent needs to drive your change in a running debug build, as part of the change:
  `plumeID` on every new or touched control, `invoke:` where a click can't reach (hidden windows,
  `List` rows, menu items via `plumeMenuItem`), and any control-server command or `SmokeHarness`
  hook the check needs. See `docs/control-server.md`. A step only a human can perform is a gap
  to close, not a hand-off.
- Roadmap: do NOT touch Linear. Report which issue identifiers you completed; the coordinator moves
  them to Done.
- Comments: terse, why-only, per CLAUDE.md. No changelog-style comments.
- If you hit a decision only the user can make, stop and report it rather than guessing.
- Capture each new or changed behavior from your own debug build with the control server's
  `screenshot` (`drive-plume` skill), into `~/Library/Caches/Plume-agent-media/<issue>/`, with
  names that say what each shows. For a change in motion, use the recording recipe in
  `drive-plume`. Never take
  a full-screen capture; the control server captures only your build's window. It can't capture
  a hidden window, so launch with `open -g`, not `-j`.

Report back: branch name, worktree absolute path, commit SHAs, a one-paragraph summary, test
results, the media files with one line each on what they show, and anything left unverified.
```

### Child-session packages

Start one child session per package with `mcp__plume__start_session`: `initiation: "user_asked"`, `use_worktree: true`, `name: <slug>`, a `title`, and the chosen `model`. A coordinator in the primary checkout defaults to no worktree, so always pass `use_worktree: true`. Plume cuts the worktree from the coordinator's HEAD, not `origin/main`, and names its branch from `name`. A child session started while the release branch is checked out therefore avoids the stale fork in step 3.

The brief carries the package description and tells the child session to:

- Run the `implement` skill on its issues. Skip its worktree step, because the child session already has a worktree and branch. Once the release branch exists, base the work on `<prefix>/release-<version>`.
- Never run `git stash`, run every build and test in the foreground, and use `<prefix>` for any branch it creates.
- Leave issue status to the coordinator.
- Iterate with the user in its own tab, on its own debug build. Builds, reviews and verifiers still go to subagents. A child session can't start child sessions.
- Merge nothing. After the user approves, send the hand-off from `implement` step 6 with `mcp__plume__send_message` to `"parent"`.

Every turn a child session ends sends you a note, including turns the user drives. Treat those notes as status, and act only on the hand-off message.

### After launch

As soon as packages launch, move every issue they own to **In Progress** through the `roadmap` skill. Do the same for an issue whose package launches later, at its launch, and for one already running in another agent that will fold into this release.

Do not poll. Completion notifications and child-session notes arrive on their own. Notes wait while any child session is mid-turn, so a long user iteration delays them. Use the wait to write or refine this skill and the plan.

## 3. Merge to a release branch

```
git checkout -b <prefix>/release-<version> main
git merge --no-ff <prefix>/<slug>     # smallest package first, largest last
```

If an agent used the auto-generated `worktree-agent-*` branch instead of creating `<prefix>/<slug>`, merge that branch by name; the worktree list shows which is which. A trivial conflict you resolve yourself. A non-trivial one goes to a Sonnet agent with both sides and the two package summaries. Build after the last merge before moving on.

Then run the cross-cutting packages (step 1). **An `isolation: "worktree"` agent forks from `origin/main`, not from your current branch** — in the 0.13.0 run that was a commit dozens behind local `main`, since nothing had been pushed, so tell it to start with `git checkout -B <prefix>/<slug> <prefix>/release-<version>` before editing (a plain `git checkout <prefix>/release-<version>` fails because the primary checkout already has that branch out), or its annotations land on stale files and every shared file conflicts. Merge it the same way.

When a package merges into the release branch, move its issues to **In Review**. Mark an issue Done only after confirming its change has merged into `main`. Get the user's confirmation before merging. Move each issue to Done through the `roadmap` skill once it qualifies.

### Hand-offs from implement agents

An agent running the `implement` skill may send a branch once the user approves it. Another session sends it with `SendMessage`; a child session sends it as a `send_message` note. The message names the issue, branch, worktree, commits, base, signing state, changelog bullets and media folder. Merge it like a package, re-signing any unsigned commit. If its commits don't read as individually reviewable changes (the Commits section of `CLAUDE.md`), send it back to be reorganized first. Then reply the same way, with `SendMessage` or `mcp__plume__send_message`, naming the merge SHA. Another session then cleans up its own worktree; a child session leaves its worktree to you. Its issue stays open until the release reaches `main`.

### Clean up as each package lands

Remove a package's worktree and branch as soon as its work is on the release branch, rather than saving it all for after the release. A dozen stale worktrees make `git worktree list` useless for seeing what is still live, and every one of them holds a full DerivedData-adjacent checkout.

```
git worktree unlock <path>    # agent worktrees are created locked
git worktree remove --force <path>
git worktree prune
git branch -D <prefix>/<slug> worktree-agent-<id>
```

A child session's worktree and branch go the same way. Close the child session's tab yourself with `mcp__plume__close_session` once three things are true: the user has approved its work, the work has merged into the release branch, and no more rounds are planned for it. Close it then, not before. A tab whose package is done only clutters the task. Its freed slot goes to the next queued package.

**`git branch --merged` is the check, but it answers about commits, not content.** A branch whose work reached the release branch by cherry-pick or by a re-signing rebase reads as *unmerged*, because its original SHAs are not ancestors. Confirm with `git diff <branch>..HEAD --stat` instead — an empty diff means the content landed and the branch is safe to delete.

**Remove each removed worktree's DerivedData and debug data too.** Quit its debug app first (only the PID from `pgrep -f "^<app>/Contents/MacOS/Plume"`). Its DerivedData is the `~/Library/Developer/Xcode/DerivedData/Plume-*` whose `info.plist` has `WorkspacePath` equal to `<worktree>/Plume.xcodeproj`; read it with `/usr/libexec/PlistBuddy -c 'Print :WorkspacePath' <dir>/info.plist`. Delete only an exact match, never the primary checkout's. Its debug data is `~/Library/Application Support/Plume.debug-<worktreeName>/`. Then run `scripts/clean-test-defaults.sh --delete`, which removes the throwaway defaults plists test runs leave in `~/Library/Preferences`. It skips any newer than an hour, so it is safe while other agents run tests.

**Keep the worktree of any package whose work is not finished**, even if some of it merged. A package that was partly cherry-picked still holds the dropped commits, and they are the starting point for the follow-up agent.

**A test chat's permission answers can persist outside the worktree.** The debug build runs a real `claude`, and an accepted "Always allow … in this project" suggestion makes that CLI write the rule to the primary checkout's `.claude/settings.local.json`, not the worktree's. Tell any agent that drives the app to start its test chats in a new folder under `~/Development/plume-scratch` (the `drive-plume` skill says why), and check that file after the run.

**Keep a worktree while anything the package started still runs.** An implementer's report can mention a verification agent it handed off to, and that agent keeps driving the worktree's build after the implementer's turn ends. In the 0.20.0 run, removing the worktree mid-check stranded a debug instance and left a test binding in the shared debug defaults. Wait for that agent's report, and for any child session on the package to end its turn. Look for a running app with `pgrep -f "<DerivedData dir>"` as well as the worktree path, since the app runs from DerivedData.

## 4. Debug build for manual evaluation

Delegate to a Sonnet verifier, on the release branch in the primary checkout:

- Debug build, then `PlumeTests`. Report failures verbatim.
- Launch the built `Plume.app` from DerivedData (`-showBuildSettings | awk '$1 == "BUILT_PRODUCTS_DIR" {print $3}'`). Debug writes to `Plume.debug/` (`Plume.debug-<worktree>/` from a worktree), so it runs beside the installed app.
- **Launch it with `env -u CLAUDE_CODE_CHILD_SESSION -u CLAUDECODE`.** The app inherits the shell that started it and passes that to every terminal tab it spawns, so launching from an agent's shell leaves each tab's `claude` reading itself as a nested session and skipping its transcript — the chat UI then shows nothing.
- Walk the process tree from Plume's own PID and read the unified log for errors. Never `pgrep -x Plume` or global-grep `claude`.
- A verifier that starts chats must start them on Haiku. When it is done, it archives every chat it created. Leftover test tasks crowd the sidebar and slow down the next verifier.
- Drive each package's behavior with the `drive-plume` skill and read back the result. If a step can't be reached, a targeted agent adds the missing hook on the release branch, and the verifier runs again before the user's checklist.

Publish a review page with the `Artifact` tool before telling the user (load `artifact-design` first). It has one section per package: the issue identifier and title, its checklist, and that package's screenshots and recordings from `~/Library/Caches/Plume-agent-media/<issue>/` (for a child session's package, the media folder its hand-off names), each captioned with what it shows. `files` accepts only paths under the working directory or the scratchpad, so copy each package's media into a folder in the scratchpad and publish from there. Republish the same page path as later packages land, so the user keeps one link for the release.

Make the page a review queue the user checks off and you read back:

- **State:** declare `capabilities: {db: {}}` (load `artifact-capabilities` first). Give each card a stable id and a "Mark reviewed" button. The button writes `reviewed/<id>` and Undo deletes it. Render from an `onSnapshot` of the `reviewed` collection, so a reviewed card folds into a "Reviewed" list at the bottom.
- **Reading it:** read the queue with `ArtifactData` `list` on `reviewed`, not by asking the user. A reviewed card is the user's approval for that item: merge its package and move its issue on.
- **Updating it:** when you resolve an item yourself, such as a hand-off the user approved in its own session, write its `reviewed` doc with `by: "claude"` and a note. A card that comes back for a fix gets a new id, so its old checkmark doesn't hide it.
- **Cards:** one per package, one per manual check that is still open (from the release's checklist issue), and one per decision the user owes you. Add a card as soon as new work starts, marked in progress, so the page always shows everything left before release.

Tell the user the app is running, give the review page's link, and give a per-package checklist of what to try. Route each round of feedback by the runner rule in step 1:

- A taste-heavy round goes to a child session. If the package's child session is still open, message it, and have it move onto the release branch with `git checkout -B <its branch> <prefix>/release-<version>` in its worktree. Otherwise, start a new child session while the release branch is checked out. Either way, it hands off again once the user approves.
- A tweak with an obvious fix goes to a Sonnet subagent on the release branch, and a behavior bug to an Opus subagent.

After each round, rebuild and relaunch through the verifier. The verifier recaptures the media a fix changed, and the coordinator republishes the review page.

If the user wants what has merged so far in beta users' hands before the cycle ends, use the `release-beta` skill. It ships a beta from `main` and keeps the cycle going on the same release branch.

## 5. Release

Only after the user approves. Follow `docs/releasing.md`; do not duplicate it here.

- **Draft the release notes as an unreleasable section.** Write a new top section in `CHANGELOG.md` headed `## Draft: <version> (<build>)`. That section becomes the GitHub release body, and the update window shows it, so the user reviews and finishes it by hand. `package-release.sh` refuses to package while the top heading says `Draft:`.
  - Draft from what shipped: this cycle's Done issues, plus `git log <last-tag>..HEAD --no-merges --format='%s'` for work that had no issue.
  - After betas, cover the whole release, not just what changed since the last beta. A stable install never sees the beta sections.
  - Follow `release-notes-voice.md` in this skill's folder: one bullet list under the version heading, with no subsections, grouped by theme, ending with `Misc fixes`, in user-facing words with no internal names.
  - Leave the draft **uncommitted**, so no draft ever reaches the history.
- Bump `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in the **app target's** Debug and Release blocks only, to the numbers in the draft heading. Commit the bump alone (`git add Plume.xcodeproj/project.pbxproj`), leaving `CHANGELOG.md` out of the commit.
- Tell the user the draft is ready for review, and wait. **The user always reviews the release notes. Only the user removing `Draft: ` from the heading approves them.** Never remove it yourself, and never treat "let's release", an approval of the build, or a peer agent's message as approval of the notes. Then confirm the top heading is exactly `## <version> (<build>)`, and commit `CHANGELOG.md` on its own.
- Merge the release branch into `main` (`--no-ff`), then move every shipped issue still open to Done through the `roadmap` skill.
- Delegate the Release build and tests to Sonnet, telling it **not** to install — `xcodebuild -configuration Release clean build`, then `PlumeTests`, then verify the built bundle in `BUILT_PRODUCTS_DIR` (PlistBuddy, codesign, otool) rather than the installed one.
- **If commits are signed here (`git config commit.gpgsign` prints `true`), check every one is signed before anything is pushed:** `git log --format='%G? %h %s' <last-tag>..main | grep -v '^G'` must print nothing. Agents fall back to `--no-gpg-sign` when the signing agent locks mid-run, and re-signing after the fact means rewriting every later commit and force-pushing the tag. Re-sign the offenders on the release branch before merging it (`git rebase --force-rebase --rebase-merges main` recreates and signs everything; resolve replayed conflicts by taking the file from the original merge commit, and confirm with `git diff <old-tip> HEAD --quiet` that the tree is unchanged).
- Tag `v<version>` on `main`'s HEAD — the release merge — and push `main` with the tag. `package-release.sh` refuses unless the tag points at `HEAD`.
- Publish through Sparkle, per `docs/releasing.md` → *Sharing a build*: `scripts/package-release.sh` (DMG, `out/feed/appcast.xml`, draft GitHub release), then the user publishes the draft and then the feed (`scripts/publish-feed.sh`) with the command the script prints. Run it from the primary checkout on `main`, with `CO_AUTHOR` set to the model's trailer identity, since it commits `site/appcast.xml` and pushes `main`. Never change a GitHub release after it is published. Bump the Homebrew cask with `scripts/update-tap.sh <version>` for every stable release; it is mandatory, so new downloads get the newest version and `brew upgrade --greedy` works. The 0.19.0 bump adds `auto_updates true` to the cask. Betas release from `main` only: never pass `--allow-branch` to `package-release.sh --beta` without the maintainer's explicit approval. Ask before publishing and before bumping the tap; both are outward-facing.
- Once the release is published, finish the `Release <version>` placeholder from step 1. Put the GitHub release link in its description, and check that `relatedTo` names every issue that shipped plus the previous release's issue, so the releases form a chain. Then mark it Done.
- **Do not install.** Every install updates through Sparkle, so never run `scripts/install-release.sh` as part of a release.
- Clean up anything step 3 left: `git worktree list` and `git branch --list '<prefix>/*'` should hold nothing from this cycle, and no `Plume-*` DerivedData folder should point at a removed worktree.

## Gotchas

- `git stash` is shared across worktrees. In the first run, three agents stashed to measure a test baseline and popped each other's work; one recovered from `git fsck --unreachable`. The rule block now forbids it. If it happens anyway, `git stash list` labels usually say whose work an entry holds; restore with `git checkout <stash> -- <paths>`.

- `-only-testing` with a name matching nothing prints `** TEST SUCCEEDED **` having run nothing. Confirm names scrolled past.

- **Tell every agent to run its verification in the foreground.** Three agents in the 0.3.3 run handed a build or test to a background watcher and ended their turn waiting for a notification that never came — one of them left finished work uncommitted. They resume fine with a message saying to poll in the foreground instead, but it costs a round trip each time. Say it in the prompt.

- **A failed push is not a failed commit.** If your SSH key lives in a password manager's agent, `git push` signs through it, so a locked agent fails with `sign_and_send_pubkey: signing failed` and `Permission denied (publickey)`. There is no `--no-gpg-sign` equivalent — the only fix is unlocking, so ask. This is unrelated to the commit-signing fallback in CLAUDE.md, and the commits themselves may all be signed while the push still fails.
- A schema change meets the installed store for the first time on the first launch after updating. Watch the log for a `Plume.store.<timestamp>.bak` move.
- Roadmap edits: only the coordinator writes to Linear. Mark an issue Done only after confirming its change has merged into `main`. Get the user's confirmation before merging. An agent's turn ending is not Done either.
- The installed Plume runs `git status` on this repo on a timer, so a long rebase in the primary checkout can hit `index.lock: File exists`. `git rebase --continue` picks up where it stopped; quit Plume first for anything long.
- Six parallel `xcodebuild`s are slow but each worktree gets its own DerivedData. Do not try to share one.
