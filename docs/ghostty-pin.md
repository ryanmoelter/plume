# Ghostty pin

Plume embeds Ghostty's terminal via a prebuilt `GhosttyKit.xcframework`. libghostty's C API is **explicitly unstable between releases**, so the package is pinned exactly and every upgrade is a deliberate, tested step.

## Current pin

| | |
|---|---|
| Package | [`Lakr233/libghostty-spm`](https://github.com/Lakr233/libghostty-spm) |
| Requirement | `.exact("2.2.2026120701")` |
| Package revision | `54ceb7386c124b215b90793d21d7157bfac7e797` |
| Product used | `GhosttyTerminal` (the Swift wrapper, not raw `GhosttyKit`) |
| Underlying Ghostty | upstream `main` at `e92100b9874c33aa8a1d6b27304a19758ca42e04` (after 1.3.1; its header marks APIs "available since 1.4.0") |
| Binary artifact | `GhosttyKit.xcframework.zip` from the package's `upstream.e92100b9874c` release |
| Transitive dep | `Lakr233/DisplayLink` 3.0.1 |

The package version and the Ghostty version are **different numbers**. Dated package versions (`<major.minor>.<UTC YYYYMMDD><NN>`) pin Ghostty to an upstream `main` commit rather than a release, and major.minor moves only for a breaking change to the package's own API. Always record both the package version and the Ghostty ref, which the checkout's `Ghostty.ref` file holds.

The package's manifest name is `GhosttyKit`, so its resource bundle is `GhosttyKit_GhosttyTerminal.bundle`. Its identity in `Package.resolved` is still `libghostty-spm`, taken from the URL. The bundle ships `shell-integration/` (bash and zsh only) and a compiled `terminfo/`, which gives shells `TERM=xterm-ghostty`.

`TerminalSurface.readCells(_:columns:viewport:)` is public from this version on. It reads any cell range as plain text, scrollback included, without touching the selection; `TerminalSession.screenText()` and `newestOutput(lines:maxBytes:)` build on it. Terminal history also relies on three behaviors of this pin, so check them after a bump: a row past the end of the screen clamps to the last row, `TerminalView` exposes `foregroundPid` and `ttyName`, and shell integration sets the title when a command starts and ends.

**The test-bundle link failure that kept Plume on `1.5.2` does not reproduce on this pin.** `1.6.20260922` failed to link `GhosttyKit.framework` when building for testing, with `Undefined symbol` for `CVDisplayLink*`, `IOSurface*`, `MTLCopyAllDevices` and `kCAGravityTopLeft`. This pin's `GhosttyKit` target still declares only `c++` and `Carbon` in `linkerSettings`, but the full `PlumeTests` run builds and links. If it comes back after a later bump, that missing `linkerSettings` entry is the first suspect.

## Why the wrapper

WP0.2 evaluated adopting the package's `GhosttyTerminal` product against writing our own wrapper on the raw C API. Adopted, because it satisfies all three criteria:

1. **Per-surface command, cwd, and env** — `TerminalSurfaceOptions` exposes `workingDirectory`, `command`, and `envVars`, mapped onto `ghostty_surface_config_s`. This is how agent tabs launch `claude` and how `PLUME_TASK_ID` / `PLUME_TAB_ID` / `PLUME_EVENTS_DIR` get injected.
2. **Surface keep-alive across reparenting** — surfaces outlive view reparenting, so processes survive tab and task switches.
3. **The user's own config** — via `TerminalController.ConfigSource.file(path)`.

**Caveat on config:** the wrapper does *not* call `ghostty_config_load_default_files`. It renders a config file from a base string plus programmatic overrides, so **discovering the user's config path is Plume's job** — see `GhosttyConfigLoader`, which mirrors ghostty's own search order.

## Theme resolution

The wrapper's `TerminalController` does **not** resolve a config file's
`theme = ...` directive itself. `GhosttyRuntimeResources.configureEnvironment()`
points `GHOSTTY_RESOURCES_DIR` at the package's own bundled resource
directory (`Sources/GhosttyTerminal/Resources/Ghostty`), which ships only
`shell-integration/` — no `themes/` folder, built-in or otherwise. A bare
`theme = Name` line loads without any diagnostic (`ghostty_config_diagnostics_count`
stays zero) and the surface silently keeps default colors instead.

Name resolution is meant to happen in Swift, via the separate `GhosttyTheme`
product the same package ships (485 themes from iTerm2-Color-Schemes,
`GhosttyThemeCatalog.theme(named:)`), applied through
`TerminalController(configFilePath:theme:)` / `setTheme(_:)` — see the
package's own `docs/guide/themes.html`. `Plume/Ghostty/GhosttyThemeResolver.swift`
does this: it parses the config's `theme = X` / `theme = dark:"X",light:"Y"`
value itself, resolves each name against `GhosttyThemeCatalog` first, then
falls back to parsing a same-named file in the user's `themes/` directory
(ghostty's own custom-theme convention) for names the catalog doesn't know.
`GhosttyRuntime.start()` builds the resulting `TerminalTheme` and passes it
into the controller alongside the user's config contents, with the `theme`
line stripped out — see the next section for why that removal is mandatory.

## The `theme` directive must never reach libghostty

`GhosttyRuntime` hands the controller **generated contents**, not the config
file path, so `GhosttyConfigLoader.flattenedContentsForGhostty(_:)` can strip
every `theme = ...` line from the expanded config first. This is required, not
cosmetic.

A split `theme = dark:X,light:Y` naming two *different* themes makes
`Config.finalize()` insert `.theme` into the config's conditional set. Creating
a surface then calls `changeConditionalState`, which rebuilds the config from
`cloneEmpty` — fresh defaults — and replays only the settings that came from
the config file. The per-surface `command` is assigned straight onto the struct
in `embedded.zig` rather than recorded as a replay step, so the rebuild drops
it; the second `finalize()` then sees `command == null` and substitutes the
passwd-derived login shell. `working-directory` is explicitly re-applied after
the swap and `command` is not, which is why cwd and env survive while the
command vanishes.

Two things make this hard to spot:

- **No diagnostic.** The "theme not found" diagnostic lands on the throwaway
  config that `changeConditionalState` deinits, so
  `ghostty_config_diagnostics_count` stays zero.
- **Only differing names trigger it.** `theme = dark:Nord,light:Nord` is fine,
  because `finalize()` compares the two names as strings and marks the config
  conditional only when they differ. Quoting and whether the theme resolves are
  both irrelevant.

Plume resolves themes in Swift anyway (see **Theme resolution** above), so
nothing is lost by stripping the line. `SurfaceCommandTests` locks the behavior
down by asserting a real process runs the command it was given.

## Config search order

From `preferredDefaultFilePath()` in ghostty's [`src/config/file_load.zig`](https://github.com/ghostty-org/ghostty/blob/main/src/config/file_load.zig). First match wins outright — ghostty never merges these, and a zero-byte file does not count as a match:

1. `~/Library/Application Support/com.mitchellh.ghostty/config.ghostty`
2. `~/Library/Application Support/com.mitchellh.ghostty/config`
3. `$XDG_CONFIG_HOME/ghostty/config.ghostty` (default `~/.config/ghostty`)
4. `$XDG_CONFIG_HOME/ghostty/config`

Application Support outranks XDG on macOS — the reverse of what ghostty's own docs page suggests, and a known source of confusion ([#3456](https://github.com/ghostty-org/ghostty/issues/3456)). `GhosttyConfigLoaderTests` locks this ordering down.

### `config-file` includes

The winning file is only the entry point. A config may pull in others with `config-file`, and `GhosttyConfigLoader.expandConfig` follows those the way ghostty documents:

- Repeatable, and included files may include further files.
- A relative path is relative to the file that named it, not to the root config or the cwd.
- A `?` prefix on the path (`config-file = ?auto/theme.ghostty`) suppresses the error when the file is missing.
- An included file is applied **after** the whole file that named it, so its values beat directives set later in the including file. Expansion appends the include's lines rather than splicing them at the directive.

A missing, cyclic, or too-deeply-nested include is skipped and logged, never fatal.

This matters more than it looks. A config that is nothing but `config-file = "~/.config/ghostty/ghostty-config"` is a supported setup, and without expansion Plume loaded a config with no theme, font, or keybinds at all.

Because the theme may be declared in an included file, `themesDirectory(forConfigPath:)` must be given `winningThemeSourcePath(in:)` — the file that actually declared the last `theme` directive — not the discovered root. A root that only redirects has no `themes/` of its own.

## Upgrade procedure

1. Check the package's tags and read its changelog for C-API-affecting changes.
2. Bump the `exactVersion` in `project.pbxproj` (or via Xcode's package UI), then `xcodebuild -resolvePackageDependencies`.
3. Update the table above — **both** the package version and the new underlying Ghostty ref, read from the package's `Ghostty.ref` file, and the `upstream.<sha12>` asset `Package.swift` downloads.
4. Build, then run the terminal smoke checks: typing and shell interaction, the user's theme/font applying, resize/reflow, scrollback, a full-screen TUI (`vim`), copy/paste, and IME. The debug control server's `terminal.paste` and `terminal.read` (`docs/control-server.md`) drive and read a terminal from outside the app, and `echo $GHOSTTY_SHELL_FEATURES` shows whether shell integration is on.
5. ⌘-click a plain URL and an OSC 8 link in a running terminal, against a local page, and check that each opens. Also ⌘-click a path to a script and check that Finder selects it and nothing runs. The package refuses every link found in terminal text unless the host sets `TerminalViewState.onOpenURL`, and it fails silently; `TerminalLink` holds Plume's rules. The control server's `click modifiers='["command"]'` does this, but the pointer must land on a cell it wasn't on already, because Ghostty looks for a link only when the pointer changes cell.
6. Diff the package's `TerminalViewState`, `TerminalView` and default configuration between the two versions, for other host callbacks or defaults that now need Plume to act. The 2.2 bump also made every terminal a drop destination, hidden ones included, which `TerminalSession.isOnScreen` undoes. Drop a file on a terminal and on a chat in front of one.
7. Run the full `PlumeTests`, not only a build: a test build links each package product as its own framework and catches missing linker settings a plain build hides.
8. Re-verify per-surface `command` / `workingDirectory` / `envVars` still reach the child process — agent launching depends on all three.

If a checkout built with the old pin fails with `cannot find 'ghostty_…' in scope` inside the package, or says `ghostty.h` has been modified since the module file was built, Xcode is reusing the module it compiled from the old headers. Run `xcodebuild -scheme Plume -destination 'platform=macOS' clean` and build again. Don't delete the `ExplicitPrecompiledModules` folders by hand; the next build then fails on the missing files.

If resolution fails with `already exists in file system` for the binary target, a half-downloaded artifact is cached. Remove the matching entry under `~/Library/Caches/org.swift.swiftpm/artifacts/` and retry. Don't delete the whole directory; it is shared with other projects.

## Fallback: self-vendoring

If the package stalls, is withdrawn, or diverges from an upstream Ghostty we need, vendor the xcframework directly:

1. Get `GhosttyKit.xcframework` for the desired Ghostty commit (from Ghostty's per-commit artifacts, or build it — see the package's own `build.sh` and Sessylph's `BUILDING_GHOSTTYKIT.md`).
2. Add a local SwiftPM package with a `.binaryTarget` pointing at it, with a checksum from `swift package compute-checksum`.
3. Point the app target at that local package instead.

This drops the `GhosttyTerminal` wrapper, so Plume would then need its own surface/NSView layer on the raw C API — reference Ghostty.app's `macos/Sources/Ghostty/*`, plus cmux and Termini. Everything Ghostty-specific is confined to `Plume/Ghostty/`, which is what keeps this fallback tractable.
