# Releasing

Plume ships two ways. A **local install** on the machine that builds it — no archive, no DMG — for testing a Release build in place, and what most of this document covers. And a **shared build**, packaged as a DMG and attached to a GitHub release, which every installed copy updates from through Sparkle or Homebrew — the maintainer's own Macs included, so both upgrade paths get exercised. That path is at the end, and `scripts/package-release.sh` runs it.

Both are signed with Developer ID and notarized. That used to be the shared build's distinction, but the sleep helper changed it: Apple documents that `SMAppService` daemons need a notarized app, so the local install is notarized too. The **One-time setup** under *Sharing a build* is a prerequisite for the local install too.

## What a local release is

| | |
|---|---|
| Artifact | `Plume.app`, copied into `/Applications` |
| Signing | Developer ID Application, applied by `scripts/install-release.sh` over the build's automatic signature |
| Notarization | Yes, one round trip to Apple, stapled |
| Audience | The build machine only |

The build itself still signs automatically with the Apple Development identity. The install script re-signs a staged copy, notarizes it, and only then quits the running app and replaces it — so a notarization failure leaves the old install running.

**A release is per-machine.** Plume is developed on more than one Mac, and a build never leaves the one that made it. Tag the version once and push it, then build and install separately on each Mac that wants it. The two installs share nothing — separate bundles, separate stores, separate signatures — so `/Applications/Plume.app` can sit at different versions on each, and the tag says nothing about what is installed anywhere. Check the installed version on the machine in front of you rather than inferring it from the latest tag.

**Release links Ghostty statically.** Sparkle is the one embedded framework: `Contents/Frameworks/Sparkle.framework`, which Xcode embeds and signs automatically at build time — there's no hand-written "Embed Frameworks" phase for it, and adding one breaks the build ("Sparkle-product couldn't be opened"). `otool -L` on the binary reports exactly `@rpath/Sparkle.framework` and nothing else non-system; `install-release.sh` fails if that's not true. If you find yourself hunting for a framework to copy in by hand, something has changed — check that first.

This is a Release-only property. In Debug the real code lives in `Plume.debug.dylib` beside a small launcher stub, which is why `nm` on a Debug binary looks empty.

**`scrcpy-server` must be the real zip, not a Git LFS pointer.** The physical-device server lives in Git LFS, and a checkout without `git lfs` builds a bundle with a small text pointer in its place, so every physical device tab fails to connect. Both `install-release.sh` and `package-release.sh` check, through `scripts/lib/scrcpy-server.sh`, that `Plume/Resources/Scrcpy/scrcpy-server` starts with the zip magic `PK` before the build, and that the bundled `Contents/Resources/scrcpy-server` does too once the build finishes, before signing. Either failure says to run `git lfs pull` and rebuild Release.

## Steps

**Tag and release a commit that is already on `main`.** A tag pointing at a release branch names a commit that history may never keep, and the installed build then answers for a version nobody can check out. So the order is: verify on a Debug build, merge to `main`, then build Release from `main` and tag it.

1. Bump the version on the release branch and verify there, with Debug builds.
2. Merge the release branch into `main` (`--no-ff`).
3. Build Release from `main`, and verify the bundle.
4. Tag that commit and push.
5. Install, which signs with Developer ID and notarizes on the way.

Verifying the Debug build before merging is the real gate; the Release verification before tagging is a second look at the artifact itself, not a re-run of the manual checklist.

### 1. Bump the version

`MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` live in `Plume.xcodeproj/project.pbxproj`. Each appears once per build configuration, for **all three targets** — only the app target's own Debug and Release blocks matter (their bundle identifiers are `com.ryanmoelter.Plume.debug` and `com.ryanmoelter.Plume`). Leave the `PlumeTests` and `PlumeUITests` copies alone; they never reach the shipped bundle.

- `MARKETING_VERSION` is the human version (`0.1.0`) and becomes `CFBundleShortVersionString`.
- `CURRENT_PROJECT_VERSION` is the build number and becomes `CFBundleVersion`. Bump it when you want to tell two installs of the same version apart, and **always bump it for a release** — it's the value Sparkle compares to decide an update exists, so a release that doesn't increase it never reaches anyone.

Then add a section at the top of `CHANGELOG.md` headed `## <MARKETING_VERSION> (<CURRENT_PROJECT_VERSION>)`. `package-release.sh` refuses to build without it. A drafted section is headed `## Draft: <version> (<build>)`, and the script refuses to package that too. Leave a draft uncommitted. Once you've reviewed the notes and removed `Draft: `, commit the section.

Cover only this release. The update window shows every section a user skipped, so there is no recap of earlier releases. A stable release that follows betas covers the whole release, because a stable install never sees the beta sections.

If macOS gained SF Symbols since the last release, run `scripts/update-symbol-names.sh` on the newest macOS available and commit `Plume/Resources/Symbols/symbol-names.txt`. It holds the names the sidebar's icon name field suggests. Minor macOS releases add symbols too. The app hides the names that the running macOS can't draw, so a list newer than a user's Mac is safe.

### 2. Build, test, install

Merge to `main` first — see the note above the steps. The Release build and everything after it happen on `main`, so the tag names a commit that stays reachable.

```
scripts/sign-commits.sh    # on the release branch
git checkout main && git merge --no-ff -S ryanm/release-<version>
xcodebuild -scheme Plume -configuration Release -destination 'platform=macOS' clean build
xcodebuild -scheme Plume -destination 'platform=macOS' test -only-testing:PlumeTests \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 300
scripts/install-release.sh
```

`scripts/install-release.sh` does the install and step 3's verification together: it stages a copy of the bundle, re-signs the sleep helper and then the app with Developer ID, notarizes and staples, checks `spctl` says `Notarized Developer ID`, quits the installed Plume, replaces the bundle, prints the version, signature, helper and dylibs, and checks the log for a store moved aside. It writes to `/tmp/plume-install.log` (override with `LOG`). Run the build and tests yourself first — the script only installs, and it refuses if no Release bundle exists.

**The script does not reopen the app**, except when the release was run from inside Plume — there, quitting the app killed the session driving it, and reopening is what brings the conversation back. Open it yourself otherwise.

That exception scrubs `CLAUDE_CODE_CHILD_SESSION` and `CLAUDECODE` from the environment it opens with. An app inherits the shell that launched it and hands that on to every terminal tab it spawns, so a release driven by an agent would otherwise leave each tab's `claude` reading itself as a nested session and skipping its transcript. Launching Plume by hand from an agent's shell has the same effect — use Finder, or `env -u CLAUDE_CODE_CHILD_SESSION -u CLAUDECODE open -a Plume`.

Notarization reads the `plume-notary` keychain profile, which can raise a Touch ID prompt. Stay at the keyboard for the run, detached or not.

**Quit a running Plume before copying.** Overwriting a live bundle corrupts the running process. The script waits for a real exit and aborts rather than replacing a bundle still in use.

**Quit Plume, never signal it.** `kill` ends the process without running AppKit's termination path, so `applicationWillTerminate` — and the `closeAll()` that stops this app's agents — never runs. Every agent is then orphaned: it keeps writing its transcript, and the relaunched app resumes that same session, putting two writers on one file. They fork it, and each goes on blind to the other's turns.

Verified by the `Terminating, closing N agent session(s)` log line, which an AppleScript quit produces and a SIGTERM does not. The script quits first and only signals if that fails, then ends any agent still holding Plume's generated `settings.json` and aborts if one will not die.

Check with `ps`, not `pgrep`:

```
ps -ef | grep '[M]acOS/Plume'
```

`pgrep -x Plume` does not reliably match the installed app's own process — it has come back empty while `/Applications/Plume.app` was running, and it matches unrelated test-harness bundles instead. Trust `ps`.

Releasing from a session hosted *inside* Plume is the case to watch, though it survives. `echo $PLUME` says whether you are in one — and an agent should check, since the ancestry (`ps -o ppid=` up the chain) says *which* Plume hosts it, and only the installed one matters.

`scripts/install-release.sh` handles that case itself: with `PLUME` set it re-execs detached under `nohup`, so it outlives both the app and the session that started it, and returns immediately.

**Stop after running the script and wait for the user.** The script ends the agent driving it along with every other one, so an agent that carries straight on is talking from a session the relaunched app no longer hosts — and before that was fixed, one that kept running would fork its own transcript. Run the script, say it has been run, and wait to be messaged before doing anything else. The install returns no output either way, because the process that started it is gone by the time the copy finishes.

**The conversation comes back**, in the new app: it relaunches Plume, which restores the session with its context intact. Once the user messages, read `/tmp/plume-install.log` — that log is the whole record of what the install did. Its last line starts with `FAILED:` if the installed bundle didn't pass the final checks. If the signature doesn't verify, Plume stays closed and a notification says so.

Do the tag and push *before* the install. The resume is reliable, but the install is the one step that replaces the app underneath the session, so land anything you would hate to redo first.

Verify the app that came back is the one just installed. Read `CFBundleShortVersionString` from `/Applications/Plume.app/Contents/Info.plist`, and walk the ancestry again to confirm the session's host PID is the relaunched process — not the stale one it started in.

When reading the test output, confirm test names actually scroll past. A `-only-testing` argument that matches nothing prints `** TEST SUCCEEDED **` having run zero tests.

### 3. Verify the bundle

`scripts/install-release.sh` already ran all of this and logged it; these are the same checks by hand, for a manual install or a second look.

```
/usr/libexec/PlistBuddy -c Print /Applications/Plume.app/Contents/Info.plist | grep -i version
codesign --verify --deep --strict /Applications/Plume.app
spctl -a -vvv --type execute /Applications/Plume.app
codesign -d --verbose=2 /Applications/Plume.app/Contents/MacOS/PlumeSleepHelper 2>&1 | grep Authority
otool -L /Applications/Plume.app/Contents/MacOS/Plume | grep -v '/usr/lib\|/System/Library'
head -c 2 /Applications/Plume.app/Contents/Resources/scrcpy-server; echo
```

Expect the version you just set, a silent `codesign` (it only speaks up on failure), `source=Notarized Developer ID` from `spctl`, a `Developer ID Application` authority on the helper, exactly one non-system dylib: `@rpath/Sparkle.framework`, and `PK` from `scrcpy-server`. An `Apple Development` authority anywhere means a re-sign did not take, and the lid-closed toggle will fail to register.

Then launch it and open a terminal tab. Verify the processes rather than a screenshot — surfaces are real PTYs, so the process tree is the better evidence:

```
PID=$(ps -ef | awk '/[M]acOS\/Plume/ {print $2; exit}')
for l in $(pgrep -P $PID); do pgrep -P $l; done
```

Expect one `login` → `-zsh` per surface. Always walk down from Plume's own PID; a global `pgrep` for `claude` matches the Claude desktop app's helpers and will convince you an agent launched when none did.

### 4. Tag and push

```
git tag -a v0.1.0 -m "v0.1.0"
git push origin main v0.1.0
```

Tag the commit that carries the version bump, so the tag and `CFBundleShortVersionString` agree. That commit is on `main` by now; confirm it rather than assuming, since a tag on a branch that later gets rewritten names nothing:

```
git branch --contains v0.1.0 | grep -qx '\* main\|  main' || echo "NOT on main"
```

Commits stay unsigned while work is in progress and are signed on the way into `main`. Run `scripts/sign-commits.sh` on the release branch before merging it, and check every commit before pushing, because signing afterwards means rewriting history the tag already points into:

```
git log --format='%G? %h %s' <last-tag>..main | grep -v '^G'
```

That must print nothing.

## The command-line tool

`plume` is its own target, `PlumeCLI`, built as a plain tool and embedded at `Contents/Helpers/plume` by the app target's "Embed Command Line Tool" copy phase, which signs it on copy. Not `Contents/MacOS`: on a case-insensitive volume `plume` there is the same file as the app's `Plume` executable, and the copy overwrites the app. `docs/cli.md` covers what it does.

`sign-bundle.sh` re-signs it with Developer ID beside the sleep helper, before the outer bundle, and fails if it is missing. `install-release.sh` also fails if it links anything outside `/usr/lib` and `/System/Library` — it never needs Sparkle or Ghostty.

It reaches the user's PATH as two symlinks in `~/.local/bin`, `plume` and `plume-notify`, both to `Contents/Helpers/plume` and created by the **Command line tool** switch in **Settings → Command line**. `plume-notify` is the name the tool had when it was a shell script; invoked under that name, the tool runs `plume notify`. Symlinks rather than copies, so the tool follows whatever Plume is installed instead of going stale after an upgrade.

Replacing the bundle does not break the links. `install-release.sh` deletes and recreates `/Applications/Plume.app`, but a link stores a *path*, so it re-resolves to the new bundle. The script prints each link's state after installing. A `plume-notify` link from before the tool still points at the deleted `Contents/Resources/plume-notify` script and reads `BROKEN` there; the new build repoints it, and adds `plume`, when it launches.

## The sleep helper

"Keep awake with the lid closed" rides on `PlumeSleepHelper`, a root LaunchDaemon embedded in the bundle. No power assertion survives a lid close; the only thing that does is `SleepDisabled` on `IOPMrootDomain`, which is root-only, so the app cannot set it itself.

Two files ship for it and the build puts both in place:

| | |
|---|---|
| `Contents/MacOS/PlumeSleepHelper` | The daemon, its own target, signed with hardened runtime |
| `Contents/Library/LaunchDaemons/com.ryanmoelter.Plume.SleepHelper.plist` | The launchd job: `BundleProgram`, `MachServices`, `AssociatedBundleIdentifiers` |

**Registration happens in the app, not the installer.** The lid toggle stays disabled until the helper is approved, unless it is already on; the "Install Sleep Helper…" button in the Keep Awake popover (or the Settings pane) calls `SMAppService.daemon(plistName:).register()` through `DaemonLidSleepOverride`. A never-registered daemon reads `.notFound` from `SMAppService`, not `.notRegistered` — the app treats both as "not installed".

**Uninstalling** is the "Uninstall" button in the "Sleep helper" row in Settings → Keep Awake: it turns the lid setting off, releases the override, and then calls `unregister()`. Unregistering kills the helper, and `SleepDisabled` would outlive it even across a reboot, so the app waits up to 5 seconds for the helper to confirm the release. If it doesn't, the app reads `SleepDisabled` itself. If sleep is allowed, the uninstall goes ahead. If not, the app keeps the helper and warns that the Mac may not sleep. The warning blames another copy of Plume only when the helper said that another app holds the override, and then it offers only Uninstall, because a repair would replace the helper that the other copy is using. Otherwise it offers Repair and Uninstall. Note that macOS remembers the approval, so a reinstall goes straight to `enabled` with no prompt. To see the true first-run flow again, `sudo sfltool resetbtm` wipes the approval records for *every* app's background items, and each one re-prompts on its next registration. That lands in `requiresApproval`, and macOS shows a notification; the user allows Plume under System Settings → General → Login Items & Extensions → *Allow in the Background*. The panel offers an "Open Login Items…" link while it waits, and polls every two seconds until the status flips to `enabled`.

**Repairing** asks for the same release but always goes ahead, because it is the fix for a helper that hangs, and a new helper clears the setting as it launches. `.enabled` means approved, not running, so if `SleepDisabled` still reads on afterwards, the app asks the new helper for a release before it believes that sleep is allowed.

If an uninstall or a repair ends with sleep still disabled, the row and the popover warn about it in every mode, beside the button that fixes it: Install, Repair or Open Login Items. The popover's summary and the sidebar row's tooltip read "Your Mac may not sleep". The app reads `SleepDisabled` again every two seconds and drops the warning once it reads off. While the warning blames another copy of Plume, the app also asks the helper for a release each time, and offers Repair once the helper no longer names another copy. It also drops the warning when a helper confirms a release or engages. Plume does not remember the warning across a relaunch. An install, uninstall or repair ignores a second one until it ends, and the buttons give way to "Installing…", "Uninstalling…" or "Repairing…".

**An in-place update leaves the old helper running, so the app checks its build.** Replacing the bundle (Sparkle, the DMG, `install-release.sh`) does not stop the running helper, which keeps serving while any client stays connected, and launchd may keep the job definition it loaded at registration. So the app asks the helper for its `CFBundleVersion` (`helperBuild`, read at the helper's launch from the bundle it runs from) whenever it reads the service as enabled, until it gets an answer. If the helper's build is older than the app's, the app re-registers it, as below. A helper through 0.13.0 has no `helperBuild`: NSXPC drops the connection on the unknown selector, which reads like a crash, so the app asks `currentState` first, on a connection of its own. No answer there means the helper is unreachable, which the checks below own. An answer followed by two failed `helperBuild` requests means the helper is up but outdated. `SleepHelperVersionPolicy` holds the rules:

- Only an older helper is reinstalled. An equal or newer one is left alone, so a Debug build and the installed app, both allowed to connect, cannot keep re-registering over each other.
- Only a helper running from the app's own bundle is reinstalled. launchd has one job for every install, so a helper registered by the installed app, a DerivedData or worktree build, or a UI test run is only logged. A current helper reports its bundle path with its build. For an older one, the app runs `launchctl print system/com.ryanmoelter.Plume.SleepHelper` and resolves the job's `pid` with `proc_pidpath`, because an `SMAppService` job lists only a bundle-relative `program identifier`. An update moves or deletes the old executable, so a path that no longer exists counts as the app's own when the job's `parent bundle identifier` matches the app's. If no path can be read, the app doesn't reinstall. The Repair button ignores this rule.
- At most one reinstall per launch. The app checks once more afterwards and logs whether the helper matches; if it is still outdated, the app leaves it.
- Never under a hold. A reinstall kills the helper and its lease, and another install's hold counts too, read from `currentState`. The app checks again 3 s after its own hold is released, once the helper's deferred sleep request has run, or every minute while another install holds the override.
- An unreachable helper is asked at most three times per launch and never reinstalled for its version.
- A test host never changes the registration on its own. It is the Debug app, and launchd has one job for every install.

**A Homebrew upgrade unloads the helper, and the app re-registers it.** Sparkle updates a Homebrew install too, so this happens only on `brew upgrade --greedy`, a reinstall through Homebrew, or the last brew-driven upgrade of an older Homebrew install. Either goes further than an in-place update. The cask's `uninstall launchctl:` step boots the job out of launchd, but Background Task Management keeps the approval, so `SMAppService.status` still reads `.enabled` while every connection fails at lookup (launchd logs `failed lookup: name = com.ryanmoelter.Plume.SleepHelper … error = 3: No such process`). `.enabled` therefore means approved, not loaded. `DaemonLidSleepOverride` checks `launchctl print system/com.ryanmoelter.Plume.SleepHelper`, which needs no root, at launch and after the first failed engage of a streak. If the job is missing, the app re-registers it once, through `SleepHelperReregistration`. A plain `register()` goes first. If launchd still has no job, the app unregisters, polls until the status reads not registered, and registers again, retrying a refused register after 0.5, 1, 2 and 4 s. An unregister does not reliably keep the approval: a register straight after one has been refused in the field, with `smd` logging `Job is not allowed to bootstrap`. If every attempt fails, the panel offers Install or Repair. The version reinstall and the Repair button take the same path, minus the plain register when the job is still loaded. Failed engages back off from one second to a one-minute cap (`SleepHelperRetryPolicy`). After three failures in a row the helper reads as not responding: the lid toggle disables unless it is on, and Settings → Keep Awake offers "Repair", which runs the same sequence by hand. With no hold active nothing retries, so returning to Plume or opening the panel asks the helper again.

Re-registering logs `Unknown key for plist importer (key: _Quarantined …)` and `(key: SHA256 …)` from launchd. They are harmless. They are bookkeeping keys that `smd` adds to the job it submits, launchd ignores them, and the job loads and runs regardless.

To simulate an approved but unloaded helper without Homebrew, `sudo launchctl bootout system/com.ryanmoelter.Plume.SleepHelper` does what the cask's step does. It needs root, and it unloads the real installed helper, so relaunch Plume and watch the app log for `re-registering` afterwards.

**Debug builds don't register the helper unless a human opts in.** launchd has one job for every Plume install, so a Debug build that registers makes the job resolve to a DerivedData bundle, and a rebuild that deletes the binary leaves the job failing to spawn (PLUME-217). `DaemonLidSleepOverride` is inert in Debug, and in the test host: the lid toggle reads unavailable, and nothing registers, unregisters, reinstalls or connects. A human who wants to test the helper runs `defaults write com.ryanmoelter.Plume.debug PlumeRegisterSleepHelperInDebug -bool true` and relaunches. Agents must never set it. The gate is `SleepHelperRegistrationGate`. If a stale Debug registration is already there, a human removes the job with `sudo launchctl bootout system/com.ryanmoelter.Plume.SleepHelper`, then relaunches the installed Plume so it re-registers its own. A Debug build never unregisters anything itself.

**Notarization is documented as required, but not enforced at registration.** Apple's `SMAppService.h` states that apps containing LaunchDaemons must be notarized. In testing, a Developer ID signed un-notarized bundle *and* the Apple Development Debug build out of DerivedData both registered, got approved, and drove the helper — so the whole flow is testable in Debug by a human. Ship notarized anyway: the header is the contract, and a future macOS may start checking.

**The override persists, so the helper sweeps it.** Writing `SleepDisabled` straight onto `IOPMrootDomain` returns `kIOReturnUnsupported` even as root; the only route that takes is `IOPMSetSystemPowerSetting`, the call behind `pmset disablesleep`, and powerd persists it to `/Library/Preferences/com.apple.PowerManagement.plist`. powerd applies it only after the call returns, so the helper waits up to two seconds to read it back before it replies to an engage or a release. Because the setting persists, a crash could leave the Mac unable to sleep, and the helper is built around not letting that stand: the daemon has `RunAtLoad` so it clears the setting at every boot, clears it on its own launch, when the app's XPC connection drops, and when 90 seconds pass without a heartbeat. If a clear fails, or the setting still reads on after it, the helper keeps running and tries again every 90 seconds. The app clears it on termination and whenever the plain assertion is released. The worst case after any crash is "awake until the next boot". If it is ever stuck, `sudo pmset -a disablesleep 0` clears it by hand.

**One app holds the override at a time.** While an install holds it, the helper refuses any other, which reads as unavailable with the reason and asks again with a back-off of up to 10 seconds. When the holder releases with the lid shut within 12 seconds of a refusal, the helper waits 12 seconds instead of one before it sleeps the Mac, so the refused app can engage first. Any engage cancels the sleep. A holder can't lock others out: its lease ends when its process dies or 90 seconds after its last heartbeat, and an app that reconnects takes over its own lease, matched by process ID. `SleepHelperLease` holds the rules, and `SleepHelperLeaseTests` runs them against a fake Mac. A helper through 0.23.0-beta.3 lets a second install take the lease.

Both sides check the other's code signature by team ID. Re-signing with a different team breaks the XPC handshake — see *Bundle ID and signing team migration*.

### Manual checklist

The tests cover the coordinator, the app's side of the helper connection and the helper's lease against fakes; the daemon itself needs a real install, and the lid needs a hand. After an install, with the helper installed and approved, the toggle on, and an agent working:

1. System Settings → Login Items & Extensions → *Allow in the Background* lists Plume, enabled.
2. `ioreg -r -n IOPMrootDomain -d 1 | grep SleepDisabled` reads `Yes` while the panel says the lid can stay closed, and `No` after the agent finishes.
3. `/usr/bin/log show --predicate 'subsystem == "com.ryanmoelter.Plume.SleepHelper"' --last 10m --info` shows the engage, heartbeat, and release.
4. `kill -9` the running Plume with the override engaged; the same `ioreg` read flips back to `No` within a few seconds.
5. On battery, with both battery and lid toggles on, close the lid for a minute with an agent working. The transcript keeps growing.
6. With the lid still closed, let the agent finish (or turn the lid toggle off). powerd does not revisit a lid that closed while sleep was disabled, so the helper requests the sleep itself about a second after the release (`IOPMSleepSystem`, root only). The helper log shows `lid is closed on release: sleep=true` and then `sleep request … kr=0`, and `pmset -g log` gains a Sleep entry. The app passes `sleepIfLidClosed=false` when an external display is attached, and a release with no client (crash, watchdog) sleeps a shut lid only on battery.
7. Uninstall during an engage: with the lid toggle on and no agent working, start an agent, then click "Uninstall" in Settings → Keep Awake straight away. The "Sleep helper" row reads "Uninstalling…" and then offers "Install…", the `ioreg` read shows `No`, and `launchctl print system/com.ryanmoelter.Plume.SleepHelper` finds no job. Restart the Mac and read `ioreg` again: still `No`. Then reinstall the helper.
8. Uninstall while another copy of Plume holds the override: the helper row names the other copy and offers only Uninstall. Quit the other copy, and within a few seconds the row reads "Installed" again. Then uninstall.
9. Two copies of Plume, on battery, with the lid toggle on and an agent working in each: close the lid, and let the copy that holds the override finish first. The other copy's transcript keeps growing, and its log shows an engage within 10 seconds. Once it finishes too, the Mac sleeps.

`PLUME_FAKE_SLEEP_HELPER=<scenario>` runs a debug build against a fake helper, launchd and sleep setting, to see each state of the helper row without touching the real ones. `FakeSleepHelper` lists the scenarios.

## The store survives releases

Plume's SwiftData store lives at `~/Library/Application Support/Plume/Plume.store`, beside the `hooks` and `events` directories. It is deliberately *not* at SwiftData's default path, so it belongs to Plume alone.

Installing a new build does not touch it — that is the point, and it is what makes upgrading safe. Two consequences:

- **Debug and Release keep separate stores.** The Debug bundle identifier carries a `.debug` suffix and `AppPaths.directoryName` keys off it, so a debug run writes to `Plume.debug/` (`Plume.debug-<worktree>/` from a worktree) and the two can run side by side. The catch is that debug testing never exercises the installed app's store, so a schema change meets the real data for the first time when you launch the release.
- **A schema change can outrun lightweight migration.** If the store fails to open, `PlumeApp` moves it aside as `Plume.store.<timestamp>.bak` and starts empty rather than refusing to launch. You get a working app and a recoverable file, not a crash loop. Watch for it:

  ```
  /usr/bin/log show --predicate 'subsystem == "com.ryanmoelter.Plume"' --last 5m --info
  ```

To test first-run behavior, quit the app and delete the store.

## Sharing a build with other people

An app signed only with an Apple Development identity runs on the machine that signed it and nowhere else; another Mac shows "Plume is damaged and can't be opened" — a misleading way of saying the signature is not valid there. Sharing a build means a **Developer ID Application** signature, notarization, and a stapled ticket, which the local install now does as well. What the shared path adds is the DMG and the release.

`scripts/package-release.sh` does all of it: builds Release, re-signs the helper and then the app with Developer ID, notarizes, builds a drag-to-install DMG, notarizes that too, verifies both, and opens a **draft** GitHub release with the DMG attached. Nothing is public until you publish the draft.

**Hardened runtime is not new here.** `ENABLE_HARDENED_RUNTIME = YES` applies at signing, not at notarization, so every local Release install has already enforced it — `codesign -d` reports `flags=0x10000(runtime)`. Plume spawns PTYs, launches `claude`, and runs `git worktree` under it today. Hardened runtime restricts what is done *to* the process (code injection, unsigned library loads, JIT), not the processes it spawns, which is why there is no `.entitlements` file and none is needed. Notarization adds a malware scan and a Gatekeeper ticket, not new runtime restrictions.

### Who can release

Packaging a release needs two things that belong to the project, not to the person releasing:

- **Membership in the Apple Developer team `U6J478KTGV`**, with a Developer ID Application certificate. The team ID is also compiled into the app and the sleep helper (`sleepHelperTeamID`), so a build signed by another team cannot talk to the helper.
- **Read access to the Sparkle EdDSA private key** — see *The EdDSA key*. Without it, a release cannot be signed for Sparkle.

A contributor without either can still build, test, and run Debug builds. Only the release scripts need them.

### One-time setup

1. **A Developer ID Application certificate.** Xcode → Settings → Accounts → Manage Certificates → **+** → Developer ID Application. Check with `security find-identity -v -p codesigning`; the script picks the identity up itself.
2. **An app-specific password** from appleid.apple.com. Notarization rejects the account password.
3. **A notary keychain profile**, so the password stays out of the repo and out of shell history:

   ```
   xcrun notarytool store-credentials plume-notary \
     --apple-id <apple id> --team-id U6J478KTGV --password <app-specific password>
   ```

4. **The Sparkle EdDSA key**, once, ever — see *The EdDSA key* below for what it's for. Generate it with the tool that ships inside the resolved Sparkle package:

   ```
   <DerivedData>/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys -x /tmp/sparkle-key
   ```

   This prints the public key and saves the private key to your login keychain and to `/tmp/sparkle-key`. Store the private key in 1Password at `op://Plume/Plume Sparkle EdDSA/private key` (field "private key"), then remove both copies the tool left behind — the keychain is not where `package-release.sh` reads it from, and a private key on disk defeats the point:

   ```
   security delete-generic-password -s https://sparkle-project.org
   rm /tmp/sparkle-key
   ```

   Paste the printed public key into `Configuration/Info.plist`'s `SUPublicEDKey`. The key pair already exists; regenerating it strands every shipped install, which can only verify updates signed with the old key.

Both scripts check for the identity and the profile before building and name the fix for whichever is missing.

### Running it

```
scripts/package-release.sh
```

It refuses on a dirty tree, so commit the version bump first. Notarization is two round trips to Apple, a few minutes each. Output goes to `/tmp/plume-package.log` (override with `LOG`) and the DMG to `out/` (override with `OUT`).

The version comes from the app target's `MARKETING_VERSION`, and the tag is `v<version>`. **The script never creates the tag.** On the first run it builds and notarizes, then stops and tells you to tag — so a build that fails notarization never leaves a tag behind. Tag as in step 4 above, then re-run to attach the DMG:

```
git tag -a v0.5.1 -m "v0.5.1"
git push origin main v0.5.1
scripts/package-release.sh
```

The second run reuses nothing — it rebuilds and re-notarizes, which takes the same few minutes. It also refuses if the tag points anywhere but `HEAD`, so the DMG and the tagged source always agree.

**Before publishing, update a real install to the candidate.** Follow *Updating the previous release* under *Testing an update end-to-end* on a second Mac or a VM. Plume must relaunch as the new version. This is the only check of the Developer ID signature, the EdDSA signature and the installer together; a failure here strands every DMG user on the old version.

Then review the draft on GitHub, publish it, and publish the feed:

```
gh release edit v0.5.1 --draft=false && scripts/publish-feed.sh out/feed/appcast.xml
```

The script prints this command with the real paths. Publish the feed only after the release: until then the DMG URL in the feed 404s. **Never change a GitHub release once it is published** — no upload, no `--clobber`, no edit. Immutable releases forbid it, and they may be turned back on. A mistake in a published release means a new version. *The appcast* covers the feed.

### The DMG is built with `hdiutil`, not `create-dmg`

`create-dmg` makes a prettier window — positioned icons, a sized frame — by mounting a read-write image, styling it with AppleScript, ejecting, then converting. On macOS 26 that final conversion fails:

```
CBSDBackingStore::newProbe stat() failed.  No such file or directory.
hdiutil: convert failed - Resource temporarily unavailable
```

The ejected intermediate points at a backing store that no longer exists, and nothing recovers it — retrying converts the same broken image. `hdiutil create` from the same staged folder works instantly and produces a smaller file (9 MB against a 27 MB intermediate).

So the DMG is plain: `Plume.app` beside an `/Applications` symlink, unstyled. Dragging one onto the other installs it. If someone revisits this, the styling is the only thing to gain.

`hdiutil` does not sign, so the script signs the DMG itself before notarizing it.

### Why the DMG is notarized separately

Gatekeeper evaluates the *downloaded file*. A stapled app inside an unnotarized DMG still warns the first time someone opens it, and that failure is invisible on the machine that built it — the build machine has no quarantine attribute to trigger it. The script notarizes and staples both, then verifies both. To check by hand, simulate a download:

```
xattr -w com.apple.quarantine "0081;00000000;Safari;" out/Plume-0.5.0.dmg
spctl -a -vvv --type open --context context:primary-signature out/Plume-0.5.0.dmg
```

Expect `accepted` and `source=Notarized Developer ID`. An `Apple Development` authority in `codesign -d` output means the re-sign silently did not take.

**The real check is someone else's Mac.** Every check above can pass on the build machine while a signing mistake still bites elsewhere. Have one person install before announcing it broadly.

### What to tell people

Open the DMG, drag Plume to Applications. A correctly notarized build opens normally — **if anyone needs the right-click → Open workaround, the notarization is broken**, and that is the signal to check it rather than to talk them through the workaround.

First launch prompts for permissions the build machine granted long ago, since Plume spawns terminals and reads `~/.claude/**`. Plume also needs `claude` on the PATH; a GUI-launched app does not inherit a shell PATH, which is why both transports go through `LoginShellCommand.wrap`.

## Sparkle auto-updates

Every install updates itself through Sparkle 2.10.0, pinned exactly, whether it came from the DMG or from Homebrew. `package-release.sh` builds the appcast that drives it, on top of the DMG steps above.

### The EdDSA key

The private key that signs each update lives only in 1Password, at `op://Plume/Plume Sparkle EdDSA/private key` (override with `SPARKLE_KEY_REF`). `package-release.sh` reads it with `op read "$SPARKLE_KEY_REF" | sign_update --ed-key-file -`, so the key never touches disk or the keychain. `op` must be signed in; the script preflights that and fails early if not.

**Losing this key means every shipped app can never verify another update.** There's no way to reissue trust after the fact, so keep it backed up in 1Password beyond the one entry.

### The appcast

One appcast serves every install, stable and beta. Its URL is `SUFeedURL` in `Configuration/Info.plist`, and that is the only place it lives: `package-release.sh` and `publish-feed.sh` read it from there (`appcast_feed_url` in `scripts/lib/appcast.sh`). The feed is hosted at a URL the project controls, not on a GitHub release, because a release's assets can never change once immutable releases are on.

**The feed is `site/appcast.xml` on `main`, served by GitHub Pages at `https://plumeformac.com/appcast.xml`.** `.github/workflows/pages.yml` deploys `site/` whenever `main` changes it. `scripts/publish-feed.sh` copies the new appcast there byte for byte, commits `Publish the <version> appcast`, pushes `main`, and waits until the URL serves the same bytes. It runs only on `main` with no uncommitted tracked changes, and it refuses an appcast whose newest build is below the published one. An agent sets `CO_AUTHOR="<model> <noreply@anthropic.com>"` so the commit carries its trailer. A bad feed rolls back with `git revert` of that commit and a push.

The domain's DNS lives at DigitalOcean: four `A` records on the apex point at GitHub Pages (`185.199.108.153` through `185.199.111.153`). The repository's Pages settings hold the custom domain and use the GitHub Actions source.

`package-release.sh` builds the appcast in three steps:

1. It fetches the published appcast from `SUFeedURL`. If that 404s, it falls back to the latest stable release's `appcast.xml` asset.
2. It fails unless the new build's `CFBundleVersion` is above every `sparkle:version` in it, beta or stable. Sparkle compares that number to decide an update exists.
3. It adds the new item and writes `out/feed/appcast.xml` (`appcast_compose`). The file keeps the newest stable item and the newest beta item above it. Sparkle offers the highest build among the channels an install allows, so no install would ever pick an older item.

A stable release also attaches that same file to its GitHub release as `appcast.xml`. Plume 0.19.0 and older read `https://github.com/ryanmoelter/plume/releases/latest/download/appcast.xml`, and this keeps them updating. They allow no channel, so they skip the beta item. A beta release attaches only its DMG, since `releases/latest` never points at a prerelease. A 0.19.0 install set to Beta reads the retired `beta-feed` URL instead, which can never be published again, so it gets no update until its user switches to Stable or downloads a DMG.

Release notes live in `CHANGELOG.md`, one `## <version> (<build>)` section per release, newest first. The top section alone becomes the GitHub release body. The item's `sparkle:fullReleaseNotesLink` points at the release's GitHub page.

**The appcast item's description is HTML holding the newest 10 sections, so a user who skipped releases sees all of them.** `changelog_notes_html` in `scripts/lib/changelog.sh` converts the markdown locally, with no network call, and wraps each section in `<div data-sparkle-version="<build>">`. The description carries no `sparkle:format`, so Sparkle renders it as HTML. Sparkle adds the class `sparkle-installed-version` to the div whose version exactly equals the running build's `CFBundleVersion`, and the page's style hides that div and every div after it. An install on a build the page doesn't hold matches nothing and sees every section.

- **A beta item** shows every section, beta and stable, and counts all of them toward the 10.
- **A stable item** hides the beta sections and counts only stable ones. It still keeps the beta sections that sit among its stable ones in the page, hidden: a beta install's build has to match a div, or it would see every stable section back to the oldest. So a user on `0.20.0` sees only `0.21.0`, never its betas, and a user on `0.21.0-beta.4` sees only `0.21.0` too.

`scripts/test-changelog.sh` tests the converter and the page, the real `CHANGELOG.md` included. Pass `--show` to print each page.

`scripts/test-appcast.sh` tests the merge without building or signing anything. Pass `--show` to print each composed appcast.

### Beta releases

Betas reach only users who set Settings ▸ Updates ▸ **Update source** to **Beta** (the default is **Stable**). A beta's appcast item carries `<sparkle:channel>beta</sparkle:channel>`. The picker sets `UpdateChannel`, and `UpdateController` returns its `sparkleChannels` from Sparkle's `allowedChannels(for:)`: `["beta"]` for Beta, none for Stable. An item without a channel is always allowed, so a beta user is offered whichever of the beta and the stable release has the higher build. A beta user therefore moves onto the stable release once it overtakes their beta. Changing the picker runs a background check at once, so the sidebar row drops a beta that Stable no longer allows.

A user who switches back to Stable keeps their build. Sparkle offers them any stable release with a higher build. Usually that is the stable release the beta leads up to. But a hotfix shipped mid-cycle also has a higher build, so a user who opts out during a `0.20.0` beta can be offered `0.19.1`, a downgrade in marketing version.

**A hotfix during a beta cycle reaches beta users too.** A `0.19.1` hotfix during the `0.20.0` betas needs a higher build than the live beta, and the beta channel also allows stable items. So Sparkle offers `0.19.1` to users on `0.20.0-beta.1`, a downgrade in marketing version, and the composed appcast drops the older beta item. Cut a new beta right after such a hotfix to move beta users forward again.

Betas are tagged and released on `main`. `package-release.sh --beta` fails on any other branch. Another branch needs the maintainer's explicit approval, and only then may the run pass `--allow-branch`. Agents must never pass `--allow-branch` without that approval.

To cut a beta:

1. Set `MARKETING_VERSION` to the coming release with a `-beta.<n>` suffix: `0.20.0-beta.1`, then `0.20.0-beta.2`. Xcode quotes it in the project file; leave the quotes.
2. Bump `CURRENT_PROJECT_VERSION` as for any release. Build numbers keep rising across betas and stable releases alike. The stable `0.20.0` takes a higher build than its last beta, or beta users never get it.
3. Head the `CHANGELOG.md` section `## 0.20.0-beta.1 (<build>)`. The stable release gets its own `## 0.20.0 (<build>)` section later.
4. Run `scripts/package-release.sh --beta` on `main`. It refuses a version without a `-beta.<n>` suffix, and the plain script refuses one with any suffix. The draft is its own prerelease tagged `v0.20.0-beta.1`, with its own DMG and its changelog section as the body.
5. Publish the release and then the feed with the command the script prints.

Betas never reach Homebrew. `update-tap.sh` refuses a version with a suffix.

### Signing

`scripts/lib/sign-bundle.sh` signs a bundle inside out: Sparkle's `Installer.xpc`, `Downloader.xpc` (with entitlements preserved), `Autoupdate`, `Updater.app`, and `Sparkle.framework`, then `PlumeSleepHelper` and the `plume` tool, then the app — still no `--deep`. Both `install-release.sh` and `package-release.sh` call it. `install-release.sh` fails unless the only non-system dylib left in the signed binary is `@rpath/Sparkle.framework`.

Xcode embeds and signs `Sparkle.framework` into `Contents/Frameworks` on its own. Don't add a manual "Embed Frameworks" build phase for it — a hand-written one breaks the build with "Sparkle-product couldn't be opened".

### Testing an update end-to-end

There's no way to point Sparkle at a real feed without publishing a release, so test locally instead. For iterating on the update UI or flow, a Debug build needs no publish step at all:

```
xcodebuild -scheme Plume -destination 'platform=macOS' build   # build Debug first
scripts/debug/serve-test-appcast.sh              # version 99.0.0, build 9999 by default
scripts/debug/serve-test-appcast.sh 1.2.3 42     # or pick your own
```

It copies the built Debug app, bumps its version, re-signs it, signs the update with the EdDSA key at `SPARKLE_KEY_REF`, and serves an appcast on `http://localhost:8765`. The appcast's notes are the real `CHANGELOG.md` under a test section. The window shows the sections newer than the running build, so build with a lower `CURRENT_PROJECT_VERSION=<build>` on the `xcodebuild` line to see the cumulative notes. It points the Debug build's `PlumeUpdateFeedURLOverride` default at the appcast. Launch the Debug build and open Settings ▸ **Debug** — `#if DEBUG` only — to apply a feed URL without relaunching, run the scheduled background check now, or reset the skipped version and the last-check date. The feed URL override replaces `SUFeedURL` but not the channel: a beta item in a served appcast shows only while the "Update source" picker is on Beta. Ctrl-C stops the server, removes the temp dir, and clears the default. Installing the update replaces the DerivedData Debug app with the bumped copy; rebuild to restore the real one.

For a test against a genuine **installed Release build** (Developer ID signed, not the script's ad hoc signature), such as a real installer swap, there's no shortcut. A Release build ignores `PlumeUpdateFeedURLOverride` and the `SUFeedURL` user default, so the older install must carry the local feed in its own `Info.plist`. Neither method below edits a tracked file for that.

#### Serving the candidate

The appcast that `package-release.sh` writes points its enclosure at the GitHub release, which 404s until you publish it. Serve a copy that points at the local DMG instead. Run this on the build Mac, from the repo root:

```
rm -rf /tmp/plume-update-test && mkdir -p /tmp/plume-update-test/feed
cp out/Plume-<version>.dmg /tmp/plume-update-test/
sed 's|https://github.com/ryanmoelter/plume/releases/download/v<version>/|http://localhost:8000/|' \
  out/feed/appcast.xml > /tmp/plume-update-test/feed/appcast.xml
python3 -m http.server 8000 -d /tmp/plume-update-test
```

**Never publish that copy.** Leave the server running. The feed and the DMG are both at `localhost:8000`, which an older install on the build Mac reaches as it is.

For an older install on a test Mac or VM, still serve from the build Mac, and forward the port from a second terminal there:

```
ssh -o ExitOnForwardFailure=yes -R 8000:localhost:8000 <user>@<test machine>
```

Keep that session open until the update finishes. The test machine needs Remote Login on. For a Plume VM, the user is `admin` (password `admin`), and `scripts/vm/plume-vm ssh -- ipconfig getifaddr en0` prints its address.

#### Updating a local build

This replaces the installed Plume, so work in a terminal outside Plume.

1. Build Release: `xcodebuild -scheme Plume -configuration Release -destination 'platform=macOS' build`.
2. Point the built app at the local feed:
   ```
   APP="$(xcodebuild -scheme Plume -configuration Release -destination 'platform=macOS' \
     -showBuildSettings 2>/dev/null | awk '$1 == "BUILT_PRODUCTS_DIR" {print $3; exit}')/Plume.app"
   /usr/libexec/PlistBuddy -c 'Set :SUFeedURL http://localhost:8000/feed/appcast.xml' "$APP/Contents/Info.plist"
   ```
3. Run `scripts/install-release.sh`. It re-signs the app after your edit. It writes to `/tmp/plume-install.log`, not the terminal, so check there that it ended with `=== done`.
4. Make a candidate on a throwaway branch (`git switch -c update-test`):
   - Set `MARKETING_VERSION` to an untagged version with no `-beta` suffix, such as `99.0.0`.
   - Set `CURRENT_PROJECT_VERSION` above every published build number and above the one you installed.
   - Add a `## 99.0.0 (<build>)` section at the top of `CHANGELOG.md`, with that build number.
5. Commit both files, then run `scripts/package-release.sh`. It needs the same setup as a release (*One-time setup*). It stops before the draft release, because the tag doesn't exist. Don't run the tag or push commands it prints. Packaging replaces `out/`. If a real release is waiting there, run `scripts/package-release.sh` for it again before you publish it.
6. Serve the candidate, as above.
7. Launch Plume and use Check for Updates….
8. Restore the real feed: stop the server, `git switch` back to the real branch, run the step 1 command with `clean build`, then run `scripts/install-release.sh` again. Delete the throwaway branch with `git branch -D update-test`. Then `rm -rf out /tmp/plume-update-test`: `out/feed/appcast.xml` still offers `99.0.0`, and `publish-feed.sh` would publish it to every install, with a download that doesn't exist.

#### Updating the previous release

1. On the build Mac, from the repo root, download the previous release's DMG, copy the app out of it, and point the app at the local feed:
   ```
   rm -rf /tmp/plume-previous && mkdir -p /tmp/plume-previous
   gh release download v<previous> --pattern 'Plume-<previous>.dmg' --dir /tmp/plume-previous
   hdiutil attach -nobrowse -mountpoint /tmp/plume-previous/dmg /tmp/plume-previous/Plume-<previous>.dmg
   cp -R /tmp/plume-previous/dmg/Plume.app /tmp/plume-previous/
   hdiutil detach /tmp/plume-previous/dmg
   /usr/libexec/PlistBuddy -c 'Set :SUFeedURL http://localhost:8000/feed/appcast.xml' \
     /tmp/plume-previous/Plume.app/Contents/Info.plist
   ```
2. Re-sign it with the Developer ID, since the edit breaks the signature:
   ```
   IDENTITY="$(security find-identity -v -p codesigning \
     | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)"
   bash -c 'set -uo pipefail; fail() { echo "FAILED: $*"; exit 1; }
     source scripts/lib/sign-bundle.sh; sign_bundle "$1" /tmp/plume-previous/Plume.app' _ "$IDENTITY"
   ```
3. Quit Plume on the test Mac or VM. Then copy the app there, and clear any quarantine, since the copy isn't notarized. `--delete` matters: merging into an installed copy breaks the signature.
   ```
   rsync -a --delete /tmp/plume-previous/Plume.app/ <user>@<test machine>:/Applications/Plume.app/
   ssh <user>@<test machine> xattr -dr com.apple.quarantine /Applications/Plume.app
   ```
4. Serve the candidate from the build Mac and forward the port, as above.
5. Launch Plume and use Check for Updates…. For a beta candidate, set "Update source" to Beta first.
6. Stop the server, close the `ssh` session, and `rm -rf /tmp/plume-update-test /tmp/plume-previous`, since both hold copies that point at `localhost`. Keep `out/`: publishing uses it.

### The first Sparkle-enabled release

Existing DMG installs have no updater yet, so the release that adds Sparkle reaches them only by a manual download from the releases page. Homebrew installs get it the normal way, through `brew upgrade --cask ryanmoelter/tap/plume`.

## Publishing to Homebrew

`ryanmoelter/homebrew-tap` carries a cask, `Casks/plume.rb`, that installs the DMG built above: `brew install ryanmoelter/tap/plume`. Casks and formulae coexist in that one repo.

**Homebrew installs Plume; Sparkle updates it.** The cask declares `auto_updates true` (the 0.19.0 tap bump adds it), so `brew upgrade` skips Plume, and the app updates itself in place like a DMG install. Sparkle can write over `/Applications/Plume.app` even though Homebrew put it there. The Caskroom's recorded version goes stale, which matters only to `brew upgrade --greedy`. The cask keeps `uninstall quit:` and its `launchctl` step, because `brew uninstall` still needs them.

An older Homebrew install still has its own update window, which runs `brew upgrade --cask ryanmoelter/tap/plume`. Naming the cask upgrades it even with `auto_updates true`, so that last brew-driven upgrade installs a Sparkle-only build, and Sparkle updates it from then on.

**The tap bump is mandatory for every stable release.** New downloads get the newest version, and `brew upgrade --greedy` works. Older builds that still update through Homebrew upgrade only through the tap, so if the cask names an older version, `brew upgrade` finds nothing and they stay stranded. The 0.19.0 bump is the one that adds `auto_updates true` to the cask: `update-tap.sh` inserts the line when it is missing and commits it with the version bump. After a stable release is public (not a draft), bump it:

```
scripts/update-tap.sh <version>   # e.g. scripts/update-tap.sh 0.12.0
```

It clones `ryanmoelter/homebrew-tap` into `mktemp -d`, downloads that version's DMG, computes its sha256, edits `version`/`sha256` in the cask (and adds `auto_updates true` if absent), commits, and pushes — then deletes the temp clone. It refuses if the release for that version is still a draft, since the DMG URL 404s until publication and hashing then would hash bytes nobody can download.

Homebrew links the `plume` tool through the cask's `binary "#{appdir}/Plume.app/Contents/Helpers/plume"` stanza, so `update-tap.sh` fails the bump if that line is missing. The Settings ▸ Command line switch is for DMG installs, and Home's skills install skips linking the tool on a Homebrew install.

The script lives in this (public) repo, so it never references a tap checkout on any particular machine — only the tap's repo name.

### Checking the cask

From a machine with the tap already tapped (`brew tap ryanmoelter/tap`):

```
brew style --cask ryanmoelter/tap/plume
brew audit --cask ryanmoelter/tap/plume
brew livecheck ryanmoelter/tap/plume
```

`brew style --cask` refuses to run on a cask file outside a tap, so point it at the tapped name, not a bare path, unless you're working inside an actual tap checkout. `brew audit --cask --new` additionally fails with "GitHub repository not notable enough" — that rule gates submission to homebrew-cask proper, not a personal tap, and is expected here.

**Never run `brew install --cask plume` or `brew uninstall --cask plume` against a Plume you're currently running** — it replaces or removes the live `/Applications/Plume.app` out from under the running process. Test cask changes against a build that isn't the one driving your session, or ask before running either command.

## Bundle ID and signing team migration

Plume is expected to move to company ownership, with the bundle ID becoming `com.gingerlabs.plume` and the signing team changing to the work one. Neither blocks distribution, and they are independent knobs.

**Signing team: one constant to update.** A Mac cares that the signature is valid and notarized, not which team produced it, and there is no auto-updater pinning a team ID. The sleep helper is the exception: the app and the daemon each check the other's signature against `sleepHelperTeamID` in `SleepHelperProtocol.swift`, so a build signed by the work team needs that constant changed with it or the XPC handshake fails.

**Bundle ID: preserves data, resets preferences.** `AppPaths.directoryName` keys only off the `.debug` suffix and otherwise returns a hardcoded `"Plume"`, so the store path is not derived from the bundle ID. Tasks, groups and tabs survive a rename. What resets is the state macOS keys by bundle ID:

- `UserDefaults` / `AppSettings` — window state and everything in the settings pane
- Accessibility and automation permission grants, which prompt again
- Login Items

Warn people on that build. Shipping the rename and the team change together makes it one disruption instead of two.
