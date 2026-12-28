---
name: plume-devices
description: Coordinate Android emulators and devices, iOS Simulators, and macOS VMs (a Labs feature) between concurrent agents with Plume's `plume devices` command — claim a free device (booting an emulator or simulator if needed), release, renew, rotate, fold, list leases and record the installed branch. Use before any adb, maestro, simctl or `xcodebuild -destination` use of a device, when picking an emulator or simulator to test on, when a device seems busy, or on "claim a device", "which emulators are free", "release the emulator", "boot a simulator".
---

# Devices with `plume devices`

`plume devices` leases Android devices, iOS Simulators and macOS VMs so parallel agents never install onto or drive the same one. VMs are a Labs feature, off by default. Run `plume devices help` first; its output wins over anything here.

If `plume` is not on PATH, run `"$PLUME_CLI"` instead.

## Rules

1. Claim before you touch. Any adb, maestro or other direct use of a device must target a serial you hold. `plume devices claim` leases a free device and prints its serial, reusing a booted one or else booting a stopped emulator. `plume devices claim <serial>` claims that device.
2. Target the device with `ANDROID_SERIAL`, as in `ANDROID_SERIAL=<serial> adb shell ...`. `claim` prints only the serial on stdout, so `ANDROID_SERIAL=$(plume devices claim)` is safe.
3. `claim` picks emulators only by default. `--kind=any` also allows physical devices, and `--kind=physical` requires one. `--form=phone|tablet|foldable` picks a form factor. A phone has one lease over USB and Wi-Fi alike. If your Wi-Fi serial stops working, run `plume devices claim --kind=physical` again: it renews your lease and prints the phone's current serial.
4. Parse `--json` (`plume devices ls --json`, `plume devices claim --json`) rather than the human output. Its keys are camelCase, such as `expiresAt`.
5. Exit code 2 means another owner holds the lease: tell the user who. Never `release --force` someone else's lease unless the user says so. Exit code 3 means nothing free matches or a boot cap is reached. The refusal names the cap. List the leases, then wait or ask; never bypass the cap by booting a device yourself.
6. Release a device as soon as you are done with it, whatever its kind: emulator, physical or remote. Claim again later rather than holding the lease through unrelated work. Leases expire after an hour, so run `plume devices renew <serial>` while you still need one in a long session.
7. Inside a Plume tab, the tab owns the lease. Plume releases it when the tab closes, and `claim` shows the device in a device tab of your task. Elsewhere the git worktree owns it, or the `--owner` label. Subagents (the Agent tool) run in their parent's tab, so the tab owns their leases too, and `release --mine` from any of them, or from the parent, releases every sibling's device. When several agents share one tab, release by serial. A child session has its own tab, so `--mine` is safe there.
8. Remote devices are billed. `claim --kind=remote [--model=<codename/api> | --form=phone|tablet|foldable]` reserves a Device Streaming device, and works only from a Plume tab. Use it only when the user asks for a remote device, in chat, in their standing instructions (CLAUDE.md) or in a skill they installed, and release it afterwards; releasing ends the reservation.
   - `--form` lets Plume choose the model: the one last reserved if it has that form, else that form's highest API level. It doesn't combine with `--model`.
   - `--owner=<tab id>` claims or renews the remote device that tab already holds, from any shell. It never reserves one, and exits 1 if the tab holds none.

## Common commands

| Goal | Command |
| --- | --- |
| Get a free emulator, booting one if needed | `plume devices claim` |
| Get a free tablet, emulator or physical | `plume devices claim --kind=any --form=tablet` |
| Claim a specific device | `plume devices claim <serial>` |
| See every device and who holds it | `plume devices ls` |
| Extend a long session | `plume devices renew <serial>` |
| Done with a device | `plume devices release <serial>` |
| Release everything you hold | `plume devices release --mine` |
| Turn an emulator or simulator a quarter turn | `plume devices rotate <serial> left\|right` |
| Fold or unfold a foldable simulator | `plume devices fold <udid>`, `plume devices unfold <udid>` |
| Record which branch's build is installed | `plume devices installed <serial> [<branch>]` |

## Boot caps

Settings ▸ Integrations ▸ Devices sets the simulator, emulator, VM and total caps (defaults 2, 2, 2 and 3). Every running emulator and simulator counts, including those started by hand. A claim at a cap may shut down the device Plume booted that has been idle longest; the total cap can reclaim another kind. Plume never stops a device started by hand. Android claims still reuse any free running emulator.

Release your emulator when done. Plume shuts down an emulator it booted after five idle minutes, once no lease, pending boot or device tab holds it. A device tab keeps its emulator in use. Claim, release, prune and the app’s minute reap perform these shutdowns; list, renew and installed only reap metadata.

## macOS VMs

`--kind=vm` leases one of the running Plume's macOS VMs, for testing a debug build with the app frontmost. `plume devices claim --kind=vm [--worktree=<path>] --json` boots a VM and prints its `key` (`vm:<n>`), `ip`, `controlSocket` and share paths. It takes the first free slot; `plume devices claim vm:2` takes that slot or fails, never another. A slot another owner holds exits 2 and names them. `release`, `renew`, `installed` and `reset` take the `vm:<n>` key. VMs default to a cap of 2 and also count toward the total cap. A full pool or total cap exits 3. Releasing a VM stops it immediately; quitting the app stops all its VMs. `scripts/vm/plume-vm` in the Plume repo drives them; `docs/vm-testing.md` is the reference.

## iOS Simulators

Claim a simulator before any `simctl` or `xcodebuild -destination` use, and target it by UDID. Never run `simctl boot` yourself: Plume caps how many simulators are booted at once, because each holds gigabytes of memory.

- `plume devices claim --kind=simulator [--form=phone|tablet|watch] [--runtime=18.2]` prints only the UDID, reusing a free simulator Plume booted or booting one. Without `--form` it picks a phone. `UDID=$(plume devices claim --kind=simulator)` is safe.
- A simulator booted by hand is never picked. `plume devices claim --kind=simulator <udid>` leases one by name, and only when the user says to use it.
- Target it with `xcodebuild -destination "id=$UDID"` or `xcrun simctl <command> "$UDID"`.
- `plume devices rotate "$UDID" left|right` turns it and prints the new orientation: `portrait`, `landscape`, `reverse-portrait` or `reverse-landscape`. Left is counterclockwise. simctl can't rotate. It needs your lease and a running Plume, and works for an Android emulator's serial too. An app that supports only portrait stays portrait.
- A device you claim, simulator or emulator, may already be turned: a release doesn't reset it, and a `simctl` screenshot doesn't show it. If your test needs portrait, run `rotate` until it prints `portrait`.
- `plume devices fold "$UDID"` and `unfold` fold and unfold a foldable simulator, such as an iPhone Duo, and print `folded` or `unfolded` once it shows that screen. simctl can't fold. They need your lease and a running Plume. If a fold says Plume can't tell whether the simulator is folded, wake it or go to its home screen. If it says the simulator didn't fold, shut it down and boot it again. A release doesn't reset the fold either, so set the one your test needs.
- `release`, `renew` and `installed` take the UDID. Release it when you finish; Plume shuts down a simulator it booted five minutes later.
- Exit code 3 can mean the simulator or total cap is reached and no eligible device Plume booted is idle. The message names each. Tell the user who holds them, then wait or ask. Never shut down a simulator you didn't claim.
