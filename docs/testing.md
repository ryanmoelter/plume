# Testing

How to run Plume's tests, read their failures, and write new ones.

## Running tests

```
xcodebuild -scheme Plume -destination 'platform=macOS' test -only-testing:PlumeTests \
  -test-timeouts-enabled YES -default-test-execution-time-allowance 300
```

The last two flags end a hung test as a failure that names it. Without them, a hang in a suite with no `.timeLimit` stalls the run forever. xcodebuild ends the hang by killing the test host, so the run loses the results of the other tests in flight. Fix the hang and run again before trusting the counts.

The `Plume` scheme runs only `PlumeTests`. `PlumeUITests` launches the app and asks for UI automation, which takes over the Mac, so only the `PlumeAllTests` scheme includes it. Run it in a VM (below), never on a Mac someone is using. If you must run it on a host, name it: `-scheme PlumeAllTests -only-testing:PlumeUITests`. With no filter, `PlumeAllTests` runs both targets.

`-only-testing` with a name that matches no Swift Testing test prints `** TEST SUCCEEDED **` having run nothing, and `-parallel-testing-enabled NO` silently skips Swift Testing suites entirely. Both read as a pass. Confirm the test name appears in the output before believing a green run.

## GUI suites in a VM

`PlumeUITests` and the GUI suites put windows on screen and take focus, so run them in a macOS VM instead of on your host: `scripts/vm/plume-vm test`. It builds for testing, runs the default set in a guest, and prints the `.xcresult` path. It needs a base image built with `scripts/vm/make-base-image.sh --with-xcode`; the default base has no Xcode. `docs/vm-testing.md` covers setup and limits.

## Reading failures

The console hides Swift Testing's `Expectation failed: …` text and prints only that the test failed. Pass `-resultBundlePath /tmp/x.xcresult`, then read `xcrun xcresulttool get test-results tests --path /tmp/x.xcresult`. A `Crash:` node there means the test host died; its `.ips` in `~/Library/Logs/DiagnosticReports/` has the stack.

When AppKit catches an Objective-C exception raised inside a Swift Testing test, the test host crashes later with `EXC_BAD_ACCESS` in `swift_task_isMainExecutor`, at an unrelated place. The real cause shows in the log as an `NSInternalInconsistencyException`. The case seen here was a synthetic `keyDown` sent while `undoManager.groupsByEvent = false`, with no `beginUndoGrouping`/`endUndoGrouping` around it.

Swift Testing's `#expect` cannot wrap a throwing call. `allSatisfy(\.isHexDigit)` counts as throwing (the closure is `rethrows`), so write `allSatisfy { $0.isHexDigit }`. The failure names a generated macro file, but `…MX45…` in that name is the **line number** in the real source.

## Environmental failures

Some tests depend on the machine that runs them, so a fresh clone fails them for environmental reasons. Check a failure against `main` before believing a regression. If any other test fails on a clean `main`, that is a real failure.

- **`SurfaceCommandTests` and `TerminalShortcutReclaimTests` need a real GUI session.** They spawn real `NSWindow`s and PTYs, so they fail from a headless shell. ghostty also can't create a surface while the display is asleep, and then the tests that need one fail with a message that says so.
- **`ControlHierarchyTests.aClickFiresATapGestureInAHostedView` can fail on a stalled main thread.** SwiftUI drops a tap held too long (0.6 s still fires, 0.9 s doesn't), so a stall between the synthetic press and its release cancels the tap. Run it alone before believing a failure.
- **The corpus tests run on an anonymized sample everywhere, and on your own `~/.claude` too.** `RealTranscriptCorpusTests`, `RealPlanCorpusTests`, `TranscriptFoldCorpusTests`, `ChatPieceCacheCorpusTests` and `SessionJSONLReaderTests.encodingResolvesADirectoryClaudeCodeHasUsed` take a `ClaudeCorpus`: `fixtures` is the checked-in sample under `PlumeTests/Fixtures/Corpus`, laid out like `~/.claude`, and `thisMac` is your own, offered only where it holds files. So CI and a fresh clone run the sample alone, and your machine also parses every transcript you have, so its run time and coverage vary with your history. The encoding test checks this checkout only where Claude Code has run in it; a worktree or a fresh clone has no transcript directory to match. More than one directory can legitimately record the same `cwd`, because an agent working in a worktree still stamps the parent repository's path, so the test asserts the encoded name is *among* the owning directories rather than the only one.

## Snapshot tests

A snapshot test renders a view to a PNG and compares it with a reference checked in under `PlumeTests/Snapshots/References/`. The helper is `PlumeTests/Snapshots/Snapshot.swift`; `SidebarSnapshotTests` is the example.

```swift
@MainActor
struct MyViewSnapshotTests {
    @Test func compactRow() {
        expectSnapshot(of: MyView(model: .sample), named: "compactRow", width: 240)
    }
}
```

Each call renders the view in light and dark and compares each with its own reference, named `<TestFile>.<name>.<light|dark>.png`. The synchronized group copies every reference into the test bundle's root, so the test file name keeps the names unique.

- **`expectSnapshot`** renders with SwiftUI's `ImageRenderer`. It needs no window, so it works with the display asleep. It cannot draw AppKit-backed content, which it replaces with a yellow fill and a red prohibition sign.
- **`expectHostedSnapshot`** hosts the view in a windowless `NSHostingView`, measured with `NSHostingController.sizeThatFits`, and draws it with `cacheDisplay`. Use it when `ImageRenderer` draws the placeholder: buttons, menus and other controls. `cacheDisplay` draws nothing while the session is locked, so the hosted path fails with the display state rather than a diff when it gets a blank image.

### Recording and updating references

Run the suite with `TEST_RUNNER_PLUME_RECORD_SNAPSHOTS=1`. xcodebuild passes the variable to the test host without the prefix.

```
TEST_RUNNER_PLUME_RECORD_SNAPSHOTS=1 xcodebuild -scheme Plume -destination 'platform=macOS' test -only-testing:PlumeTests/SidebarSnapshotTests
```

In record mode every snapshot writes its reference and fails, so a run with the variable left on can never pass. Run again without it to confirm the references match, look at the new PNGs, and commit them. Recording also writes `SnapshotReferencesRecordedOn.txt` with the macOS version. A missing reference fails the test and never writes one outside record mode.

### Reading a failure

A failed snapshot writes `<name>.actual.png` and `<name>.diff.png` to `$TMPDIR/PlumeSnapshotFailures/<TestFile>/` and attaches both to the result bundle. The diff paints differing pixels red over a faded reference. The failure message gives the directory, the differing pixel count, and the macOS versions when they differ from the recording.

### What keeps a snapshot deterministic

The helper pins everything it can reach:

- Scale is 2× whatever the screen's, and the background is a fixed opaque color per appearance.
- Appearance is set through both the SwiftUI color scheme and `NSAppearance.performAsCurrentDrawingAppearance`, so dynamic `NSColor`s resolve to the snapshot's appearance, not the system's. `appearsActive` is always true.
- The theme is Plume's bundled Lum theme with a fixed accent, installed directly. The helper never uses `plumeTheme`, which reads the developer's ghostty config and settings. `ChatRole` and `ThemeChrome` colors read the shared `GhosttyRuntime`'s theme, so the helper swaps Lum in for each render and restores the developer's theme after it.
- Locale is `en_US_POSIX`, time zone UTC, calendar Gregorian, dynamic type `.large`, and animations are off.

A test must pin the rest itself:

- **Never let the view read `AppSettings.shared`.** It reads the developer's own settings. Pass a scratch `AppSettings(defaults:domainName:)`, and a scratch store or poller in place of any `.shared` default, as `quotaRow` does. Pass an explicit color where a view falls back to the settings' accent, such as `sidebarRow(washTint:)`. `LinearIssueGlyph` reads the shared settings, so don't snapshot it yet.
- **Use fixed dates.** Give stores a fixed `now`. Leave out anything that ticks off the clock (`TimelineView`, `ElapsedLabel`, `WorkingEllipsis`, the `.working` badge), since its frame depends on when the test runs.
- **Pass explicit font sizes.** A size taken from `NSFont.preferredFont` follows the developer's text settings.

System fonts and SF Symbols rasterize the same on every Mac with the same macOS version. A different macOS release can move text antialiasing, and the default tolerance absorbs only small differences: 6/255 per channel, and 0.05% of pixels. A one-point shift of a 10 pt glyph fails (`SnapshotTests` checks this). If every diff after a macOS update is text edges, re-record and commit the new references with the updated `SnapshotReferencesRecordedOn.txt`. System accessibility settings (Increase Contrast, Reduce Transparency) can't be overridden from SwiftUI. Record with them off.

## Timing in tests

A full run starves everything a wall clock assumes is free. Swift Testing runs every suite in one process, and tests that block (a synchronous `git`, a pipe read, a CPU-bound parse) fill the cooperative pool and the dispatch pool, so a hop to either, or to the main actor, can wait over a minute. A deadline in seconds, a count of `Task.yield()` turns, and a product timer the test races all fail under that load and pass alone. So a test never waits against the wall clock:

- **A timeout that is part of the behavior goes through `TimeoutScheduler`.** The product takes `scheduler: any TimeoutScheduler = DispatchTimeoutScheduler()`, and the test passes a `ManualTimeoutScheduler`. That fires only on `advance(by:)`, so a test can advance to just short of the timeout, assert nothing fired yet, then cross it. `waitUntilScheduled()` waits for the code to arm its timeout. A scheduler the test never advances means the timeout never fires, so only the event under test can end the wait. `AgentProcess`, `SleepHelperVersionQuery`, `StackStore`'s polls and `TranscriptStore`'s carried-subagent expiry are examples.
- **A test that waits for something to happen awaits that event**: a callback such as `TranscriptStore.didRead`, an `AsyncStream` fed from a closure, `waitForObservedCondition` on observable state, or a line a child process prints. It sets no deadline of its own.
- **A child process that must outlive a step waits on a file the test creates**, or runs `sleep 600`, which outlasts the hang guard, when the test also kills it. A shorter sleep can end by itself, which fails a check that the child is running and passes a check that it was killed. `isGone` checks for the kill and cleans up a survivor. A shell loop that also exits once its scratch directory is gone cleans up after a failed test.
- **The hang guard is `@Suite(.hangGuard)`**, a five-minute `.timeLimit`. It ends a wait whose event never comes. At the limit Swift Testing cancels the test, so every wait must end on cancellation. `AsyncStream` iteration and `waitForObservedCondition` do. For a callback that fires once, use `waitForCallback`. Any other continuation of your own needs `withTaskCancellationHandler`. Even after a clean cancellation, xcodebuild moves the remaining tests to a new test host and drops the results of every other test in flight. A dropped test can log that it passed and still be missing from the `.xcresult`. Fix the hang and run again before trusting the counts.
- **A suite whose every test would hang on one regression needs a shorter wait than the hang guard**, or the expired limits add up past CI's 10-minute watchdog. Count polls on the main actor, not seconds: a stall uses up one poll, however long it lasts. The test then fails in the same host, so no other result is lost. `SurfaceCommandTests` does this.
- **Never assume the order in which parallel child tasks run.** Two queries can reach a fake in either order, so pick a held call by what it asked for, not by its index.
- **Background work the product starts can land between any two steps.** Set up the test's end state so that work can't undo it. A launch refresh that re-indexes an open tab, for example, must find the tab closed.

## Writing tests

- **Tests that run `git commit` must set `commit.gpgsign false` on the scratch repo.** A signing config that prompts an external agent is unreachable from a test host: the commit hangs ~60s, then fails with exit 128. `WorkspaceProvisionerTests.makeRepository` does this.
- Swift Testing runs suites in parallel in one process, so tests sharing libghostty state can contaminate each other's results.
- **A test that waits for a hosted SwiftUI view to lay out must lay it out itself and count turns, never a wall clock.** In a full run the main actor can go most of a minute between two turns of a polling loop (54 s and 90 s were measured in `ControlHierarchyTests`), so a deadline in seconds can expire before the window has laid out once. `ControlHierarchyTests.settle` calls `layoutSubtreeIfNeeded()` on every turn, which runs SwiftUI's geometry and appear callbacks without waiting for a display cycle.
- **A test that waits on a file watcher must await the store's own read signal, never a wall clock.** `RealTranscriptCorpusTests` parses every transcript on the machine — hundreds of files, tens of seconds — and Swift Testing runs it in parallel with everything else, so a deadline generous enough to look safe still expires under that load. `TranscriptStore.didRead` and `MarkdownFileStore.didRead` exist for this; the `waitUntil` helpers in their suites resume on the signal and finish instantly. Lengthening a timeout only moves the threshold.
