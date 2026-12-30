---
name: implement
description: Implement one Plume roadmap item end to end — a Linear issue ID, a Linear URL, or a described task — in its own worktree, with fresh-agent code reviews, a debug build for the user's manual review, and then a hand-off to the release agent, a merge into main, or a PR. Use on "/implement PLUME-123", "work on PLUME-123", "implement this issue", or a task description meant to land as one change.
argument-hint: <PLUME-123 | linear URL | task description>
---

# Implement

Take one item from intake to landed. You are the **coordinator**: delegate exploring, implementing, building and reviewing to sub-agents, and keep your own context for decisions, commits, Linear and the user. The user's manual review is the one hard gate.

## 0. Intake

- If the argument is a `PLUME-<n>` identifier or a `linear.app/…/issue/PLUME-<n>…` URL, fetch the issue with `get_issue`, plus its comments and attachments. Read the code for what already exists; the issue states only the item.
- Otherwise the argument is the spec. Ask whether to create an issue for it; the answer is usually yes. On yes, create it through the `roadmap` skill in the project for its outcome, ask the user for a size, and carry on with the new identifier.
- If the item is a **visible change** — it changes views, copy, menus, alerts or notifications — read `docs/ux-guidelines.md`. Decide which of its points the change must meet, such as "the new status reads at a glance and animates in". Also list the behaviors that move — animation, transition, hover, loading, progress — because step 4 records each one as video.
- State your understanding in one paragraph, including those points. Ask now only if the issue leaves a load-bearing choice open; otherwise start without a plan gate.
- Move the issue to In Progress through the `roadmap` skill. Record important decisions on the issue as comments when they are made.

## 1. Worktree

- Create the worktree through the `plume-worktrees` skill: `plume wt cob <slug>-plume-<n> --no-tab`, then `EnterWorktree` with the path from `plume wt list --paths`. `plume wt` branches off `main` and adds the `ryanm/` prefix.
- If the user names another base, such as the release branch, create the branch from it with `git branch` first, then `plume wt co <branch> --no-tab`.
- Every read, edit, build and command stays inside the worktree. The merge into `main` in step 6 is the only exception.

## 2. Implement

Delegate each step to a sub-agent. Set `model` explicitly: Sonnet for S-sized or mechanical work and for every build, test and launch; Opus for M or larger, unsized work, or anything touching the headless wire protocol.

Every sub-agent prompt carries:

- The worktree's absolute path, and the rule to confine all reads, edits and commands to it. The one exception is the media folder, `~/Library/Caches/Plume-agent-media/PLUME-<n>/`.
- Never run `git stash`; the stash stack is shared by every worktree.
- Run builds and tests in the foreground, never through a background watcher.
- The `distress-call` command exists; use it rather than guess on a decision only the user can make.
- No screenshots unless the prompt asks for one. The step 4 verifier's media capture always asks.
- For a visible change: the path `docs/ux-guidelines.md` and the points chosen at intake.

Commit as you go, following the `commit-message` skill and the Commits section of `CLAUDE.md`, trailer included.

Verify through a Sonnet agent: `xcodebuild … build`, then `test -only-testing:PlumeTests`, confirming test names scroll past. `CLAUDE.md` lists the suites that fail for environmental reasons; anything else is yours to fix. Add tests for pure logic.

**Build the driving infrastructure with the feature.** Every change ships with what an agent needs to exercise it in a running debug build. That includes the debug control server (`docs/control-server.md`), `plumeID`, and the `plume` tool. Give each new or touched control a `plumeID`. Pass `invoke:` where a click can't reach it: hidden windows, `List` rows, and menu items, which register through `plumeMenuItem`. Add any control-server command or `SmokeHarness` hook the verification needs. If a step can only be done by hand, treat that as a gap to close on this branch, not something to hand to the user. Record each new pattern in `docs/control-server.md`'s gotchas.

## 3. Review loop

Before the first debug build, review until clean:

1. Spawn a fresh Opus reviewer. Give it only the worktree path, the diff range (`main...HEAD`, or the base branch), and the issue's requirements — not your reasoning. It runs `/code-review` and reports findings. Never review inline.
2. Triage the findings yourself. Have a sub-agent fix the real ones, then re-test.
3. Spawn a *new* reviewer and repeat. Stop when a round finds nothing real. After three rounds, surface what is left to the user instead of looping.

## 4. Debug build and manual review

A Sonnet verifier builds and launches the worktree's own bundle:

- Find it with `-showBuildSettings | awk '$1 == "BUILT_PRODUCTS_DIR" {print $3}'`, and launch with `env -u CLAUDE_CODE_CHILD_SESSION -u CLAUDECODE open -g <app>`. Without the `env -u`, every agent tab's `claude` reads itself as nested and the chat shows nothing. Never add `-j`: screenshots and recordings can't capture a hidden window.
- Quit or relaunch only PIDs matching this bundle path (`pgrep -f "^<app>/Contents/MacOS/Plume"`). Other agents run their own builds.
- Drive the change itself with the `drive-plume` skill, not just the launch: perform the issue's user-visible behavior and read back the result. If the verifier can't reach a step, it reports the missing hook; an implementer adds it, and the verifier runs again before the user is asked to test.
- Run `plume presence` before capturing. If it prints `locked` or `asleep`, use a VM instead of waiting (`drive-plume`, *When the app must be frontmost*), and release it when done.
- Capture each new or changed behavior with the control server's `screenshot`, cropped to the relevant control where that reads better. Save the files to `~/Library/Caches/Plume-agent-media/PLUME-<n>/`, which outlives the worktree, with names that say what each one shows. If the change is dynamic — an animation, a transition, hover, loading or progress — also record a video with the recording recipe in `drive-plume`. A screenshot can't show how a change moves. The coordinator's prompt to the verifier names each behavior to record; if in doubt, record it. Keep each clip to the change itself: crop it with `target=` and pass a short `maxSeconds`. Report each clip's `frames` and `duration` from `recordStop` with the media. When a recapture replaces a file, delete the old one, so the folder holds only current media. Never capture the full screen; the control server captures only this build's window.

### UX review

If the diff is a visible change, review it against `docs/ux-guidelines.md` before the user tests it. This holds even if intake chose no points. Otherwise skip it, and say so when you tell the user the build is ready.

1. Spawn a fresh Opus reviewer. Give it only the worktree path, the diff range, the issue's requirements and the media folder with each clip's `frames` and `duration` — not your reasoning. It reads `docs/ux-guidelines.md`, the diff and every screenshot, and judges the change against each point. For each video, it tiles every frame into contact sheets in its own scratchpad directory (`ffmpeg -i <clip> -vf "scale=320:-2,tile=6x5" <scratchpad>/<clip name>-%02d.png`) and reads them in order. Each sheet holds 30 frames; the time per tile is `duration` divided by `frames`. Each finding names the point, the file and line or the media file, and a concrete fix. It reports nothing for a point the change doesn't touch.
2. Triage the findings yourself. Have a sub-agent fix the real ones and re-test; the verifier then rebuilds, relaunches and recaptures. Skip the code review loop for these fixes; step 5 covers them. If a finding is a taste call or conflicts with the issue, don't fix it — put it in front of the user.
3. Run one round, not a loop. The user's manual review comes next.

Then send `command -v plume >/dev/null && plume notify "Ready to test" "PLUME-<n>"`.

Tell the user it is running, list the captured media by path, and give a short checklist of what to try. List any UX findings you left open. Iterate on their feedback: a sub-agent edits, the verifier rebuilds, relaunches, and recaptures any media the edit changed. Skip the review loop between iterations. Rebase onto `main` or the release branch when asked. If the user waives manual testing, note it and move on.

## 5. Final review

Once the user is happy, run one more fresh reviewer over the whole diff. If iteration made a visible change, also run a fresh UX reviewer, as in step 4. Fix and re-test anything real; relaunch for a quick look if the fixes changed behavior.

## 6. Land

Only after the user approves. First reorganize the branch into individually reviewable commits, per the Commits section of `CLAUDE.md`. The tree must not change, so earlier test and review results still stand. Commits stay unsigned until path 1 or 3 below. Then take the first path that applies:

1. **PR, only when the user asks for one.** Run `scripts/sign-commits.sh <base>` first, then use the `open-pr` skill. Sign again before pushing later commits to it. The issue stays In Progress.
2. **Release agent, if one is live.** Run `ListAgents` and look for a session named like `Release <version>`; ask if more than one could be it. Rebase onto its release branch if needed and re-test. Then `SendMessage` it a hand-off:
   - The issue identifier and title, and that the user approved it.
   - Branch, worktree path, commit SHAs, and the base it sits on.
   - Verification results: build, tests, review rounds.
   - The UX review result: findings fixed, findings left open, or skipped because the change isn't visible.
   - Known unrelated failures, verbatim.
   - Changelog bullets in the `CHANGELOG.md` voice.
   - The media folder, `~/Library/Caches/Plume-agent-media/PLUME-<n>/`, with one line per file saying what it shows.
   - "Leave PLUME-<n> open until it reaches `main`."

   Wait for its reply that the branch landed before cleaning up. The release agent moves the issue to In Review on the release branch and to Done only after confirming the change has merged into `main`.

   If this session is a child session of the release coordinator, send the hand-off with `mcp__plume__send_message` to `"parent"` instead of `ListAgents` and `SendMessage`. After its reply, skip step 7's worktree removal; the coordinator removes the worktree.
3. **Otherwise, merge into `main`.** Rebase onto `main`, re-run the tests, and run `scripts/sign-commits.sh`. Then, in the primary checkout, confirm it is on `main` and clean — if it is not, stop and ask, because another agent may own it. Run `git merge --no-ff -S <branch>`, check that `git log --format='%G? %h %s' origin/main..main | grep -v '^G'` prints nothing, push, and confirm `git rev-list --count main...origin/main` is 0. Mark the issue Done through `roadmap`; the user's approval of the merge is the confirmation.

## 7. Clean up

- `ExitWorktree` with `action: keep`, then `plume wt delete <name>`.
- Delete the branch once its content has landed: `git diff <branch>..<target> --stat` must be empty. A cherry-pick, or a branch signed after it was cut, reads as unmerged to `git branch --merged`.
- Remove the worktree's debug data, `~/Library/Application Support/Plume.debug-<worktreeName>/`.
- Remove the worktree's DerivedData. Quit its debug app first (only the PID from `pgrep -f "^<app>/Contents/MacOS/Plume"`). The folder is the `~/Library/Developer/Xcode/DerivedData/Plume-*` whose `info.plist` has `WorkspacePath` equal to `<worktree>/Plume.xcodeproj`; read it with `/usr/libexec/PlistBuddy -c 'Print :WorkspacePath' <dir>/info.plist`. Delete only an exact match, never the primary checkout's.
- Run `scripts/clean-test-defaults.sh --delete`. It removes the throwaway defaults plists that test runs leave in `~/Library/Preferences`, and skips any newer than an hour, so it is safe while other agents run tests.
- Report what landed and where. For anything deferred, ask before creating an issue, and take its fields from the user.

## Gotchas

- Never `pkill Plume`, `pgrep -x Plume`, or global-grep for `claude`. Walk down from your own build's PID.
- A hidden chat tab reads as disabled and "not found" in `drive-plume`. Check which tab chip is selected before believing a reading.
- An `isolation: "worktree"` agent forks from `origin/main`, not your branch. Have it run `git checkout -B <branch-for-it> <your branch>` first, or have it work in your worktree instead.
