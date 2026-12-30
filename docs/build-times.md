# Build times

Measured on 27 December 2026 at commit `b44059ad` (0.23.0-beta.3), for PLUME-641. The question was whether to split the app into modules to build faster.

**Recommendation: leave the build as one module.** A clean Debug build takes 74 seconds, not 10 minutes. After an edit, most of the wait is one compiler job that expands macros, so moving methods out of `@Observable` class bodies is a cheaper fix than splitting. See [Recommendation](#recommendation).

## Machine

MacBook Pro `Mac16,8`: Apple M4 Pro, 10 performance and 4 efficiency cores, 48 GB. macOS 27.2.1, Xcode 27.2 (27B52), Swift 6.4.2. Every timed build ran on AC power with no thermal warning and no other `xcodebuild` running. Ordinary desktop apps used roughly one to three cores throughout.

## Results

Wall time of the whole `xcodebuild` command, in seconds. About 7 seconds of each is fixed cost: starting `xcodebuild`, loading the package graph and computing the build description.

| Build | Median | Range | Runs |
|---|---|---|---|
| Clean Debug | 73.7 | 69.9–74.1 | 3 |
| Clean Release | 306.5 | 304.0–309.0 | 2 |
| Clean Debug with `PlumeTests` | 138.9 | | 1 |
| Debug, no change | 6.6 | 6.6–12.3 | 3 |

Debug builds after one edit:

| Edit | Median | Range | Files recompiled |
|---|---|---|---|
| Leaf view (`NewWorktreeSheet`), body | 31.4 | 31.4–31.7 | 1 |
| Leaf view, new method | 31.8 | 31.7–32.7 | 2 |
| Model (`TaskTab`), body | 32.6 | 31.7–32.7 | 1 |
| Model, new method | 34.3 | 33.9–36.5 | 160 |
| Model, new stored property | 34.2 | 34.1–34.2 | 160 |
| `Shared/Forge/PullRequest`, body | 31.2 | 30.6–31.7 | 1 in the app, 1 in `PlumeCLI` |
| `Shared/Forge/PullRequest`, new method | 32.4 | 32.1–32.5 | 54 in the app, 17 in `PlumeCLI` |
| Leaf view, body, with `PlumeTests` | 30.1 | 29.1–33.1 | 1 |
| Model, new method, with `PlumeTests` | 69.8 | 69.7–70.1 | 160, and 100 tests |

Recompiling 160 files costs only about 3 seconds more than recompiling one. The number of dependents is not the problem.

## Where the time goes

### After an edit

Xcode emits the `Plume` module again after any edit, even one inside a function body. That is one single-threaded job over all 1,073 source files. It takes 19 to 22 seconds, and linking waits for it. The changed files compile beside it and finish first.

The leaf view's body edit breaks down as follows:

| Step | Seconds |
|---|---|
| Start, package graph, build description | 7 |
| Plan the Swift module | 2.7 |
| Emit the module (the one changed file compiles in 0.8, in parallel) | 18.9 |
| Link, sign, register | 2.5 |

A `sample` of the emission job puts about 70% of it in macro expansion. The module has about 11,700 expansions. About 8,400 come from `@Observable` and its helper macros, and at least 2,200 from `@State`, which is a macro in the Xcode 27 SDK. `@Observable` expands once for every member of a class, methods included.

`PlumeTests` has the same cost. After an interface edit its own module emission takes 33 seconds, which is most of the extra time in the last row of the table.

### Clean Debug

Debug compiles incrementally in batches: 44 batches for the app, 13 at a time beside the emission job. The build does 636 seconds of task work in 67 seconds, so about 9.5 tasks run at once on average.

The critical path is setup (5 s), packages (to 23 s), the app's planning (to 25 s), the app's compile (to about 65 s), then link and signing (2 s). Module emission runs from 25 s to 60 s, so it is nearly critical too. The cores are full until about 52 s, then the last few batches finish alone.

### Clean Release

Release compiles whole-module, for arm64 only with `-destination 'platform=macOS'`. The app's compile is one 243-second job that uses 406 CPU seconds, so it averages 1.7 cores. Optimizing Swift's intermediate code takes 134 of those seconds, and type-checking takes 51. Packages finish at 51 seconds.

### Everything else

| Part | Cost |
|---|---|
| Resolve packages, first time, local SwiftPM cache present | 28 s |
| Resolve packages again | 3.5 s |
| Compile all packages, Debug | 18 s of wall time before the app, 135 CPU seconds |
| Ghostty packages (`GhosttyTerminal`, `GhosttyTheme`, `DisplayLink`), Debug | about 20 of those CPU seconds |
| Link the app, prebuilt libghostty included | 0.6 s Debug, 0.7 s Release |
| Code signing | under 1 s |
| Asset catalog | 4 s, in parallel |
| dSYM, Release only | 4 s |
| `PlumeCLI`, which compiles `Shared/` a second time | 16 CPU seconds Debug, 38 Release, in parallel with packages |
| Script phases | none |
| `PlumeTests` compile | 788 CPU seconds, about twice the app's 400 |

## Slow type-checks

72 functions take over 200 ms, 47 seconds together. The slowest are:

| Function | Seconds |
|---|---|
| `PullRequestStatusOrder.sorted(_:summary:)`, `PullRequestsSection.swift:170` | 5.7 |
| `ChatTabView.body`, `ChatTabView.swift:673` | 5.7 |
| `SmokeHarness.runIfRequested`, `SmokeHarness.swift:28` | 1.7 |
| `ChatMessageList.list`, `ChatMessageList.swift:215` | 1.6 |
| `RemoteControlToast.body`, `RemoteControlToast.swift:19` | 1.6 |
| `deliverQuotaAlertNow`, `QuotaAlertDelivery.swift:32` | 1.0 |

Many of the entries under a second are probably the first use of a framework in that compiler process, not a slow function. The next function would pay instead.

## Recommendation

| Option | Clean Debug | Edit, then build | Clean Release | Size |
|---|---|---|---|---|
| Fix the slow type-checks | 1 to 6 s | nothing | a few seconds | narrow |
| Move methods out of `@Observable` class bodies | about 8 s, measured | 5 s, measured | not measured | wide, shallow |
| Split `Plume/UI` into its own module | a few seconds | about 10 s for a view, little or nothing for a model | up to about 100 s, a guess | wide, deep |

Leave the build as one module:

- **Fixing type-checks can't shorten an edit's build.** The slow file compiles beside the emission job, which takes longer. The two slowest functions are still worth a small fix, because `ChatTabView.swift` is in one of the batches that can finish a clean build last.
- **Splitting helps too little for its size.** `Plume/UI` holds about 47% of the macro expansions, so its own module would still take about 9 seconds to emit. A model edit would emit both modules in turn. The UI also uses about 415 types from the rest of the app, which would need wider access, and 83 files outside `Plume/UI` name a UI type, which would need untangling first. A module for `Shared/` alone would save almost nothing, because it has few macros.
- **Moving methods is the best return.** A scripted trial moved 2,021 methods from 128 `@Observable` classes into same-file extensions, which `@Observable` doesn't expand. It built without other changes. The trial is not in this branch.

| With the trial applied | Before | After | Range after |
|---|---|---|---|
| Module emission after a leaf edit | 19 | 14.3 | 14.2–14.5 |
| Leaf view, body | 31.4 | 26.3 | 25.8–30.9 |
| Model, new method | 34.3 | 28.9 | 28.8–29.0 |
| Clean Debug | 73.7 | 66.0 | 58.9–66.7 |

Look at splitting again if Release time starts to matter, or if module emission passes about 40 seconds.

### What is uncertain

- The savings from fixing type-checks are estimates from the times above, and no fix was tried.
- The split's savings are estimates from macro counts. No split was built. The Release figure is the weakest, because it depends on how much of the optimizer's work can run in parallel.
- The coupling counts come from matching type names in the text, so they are approximate.
- The trial's app was built but not run or tested.
- The 10-minute figure was not reproduced. A Release build, several builds at once, or a first package download could each explain part of it. None of those was tested.
- The first package download with an empty SwiftPM cache was not measured.
- Results on battery power were not measured.

## Repeat the measurement

Quit other builds first. Wait until the 1-minute load average is below 6 before each run.

```
DD=~/Library/Developer/Xcode/DerivedData/plume-build-times
xcodebuild -scheme Plume -destination 'platform=macOS' -derivedDataPath $DD -resolvePackageDependencies

# Clean: delete everything in $DD except SourcePackages, then
time xcodebuild -scheme Plume -destination 'platform=macOS' -derivedDataPath $DD \
  -disableAutomaticPackageResolution -showBuildTimingSummary -resultBundlePath run.xcresult build
```

- For Release, add `-configuration Release`. For the test target, use `build-for-testing -only-testing:PlumeTests -skip-testing:PlumeUITests`, which runs no tests.
- For an edit, change a string for a body edit, or add `func probe1() {}` for an interface edit. Use a new value each run, because putting the old text back is also an edit.
- For each task's start, duration and CPU time, run `xcrun xcresulttool get log --type build --path run.xcresult`. The timing summary only adds durations up.
- For slow type-checks, use a separate build with `'OTHER_SWIFT_FLAGS=$(inherited) -Xfrontend -warn-long-function-bodies=200 -Xfrontend -warn-long-expression-type-checking=200'`. Add `-stats-output-dir <existing folder>` for time per compiler phase.
- For macro expansions, build with `'OTHER_SWIFT_FLAGS=$(inherited) -Xfrontend -dump-macro-expansions'` and count the unique `@__swiftmacro_5Plume` names in the log.
