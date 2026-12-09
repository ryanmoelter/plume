# iOS Simulator tabs

A device tab (`TabKind.device`, platform `iosSimulator`, identifier the UDID) shows a booted iOS Simulator and forwards touches, keys, trackpad scrolling and the hardware buttons. It captures and drives the simulator in-process, the way Simulator.app does, through Xcode's private CoreSimulator and SimulatorKit frameworks. Simulator.app need not be running. Facts marked *measured* were checked against Xcode 27.0 with an iOS 27.0 runtime on Apple silicon.

## Layout

- `Plume/Simulator/` holds every call into CoreSimulator and SimulatorKit. **No private simulator API leaves this folder.** `SimulatorDevice`, `SimulatorDisplayConnection` and `SimulatorHIDClient` are the facade. `SimulatorDeviceConnection` adapts them to `DeviceConnecting`, and `SimulatorCatalog` lists simulators off the main actor for the picker and the session.
- `Shared/CLI/Devices/Simulators/` holds the simctl side: `LiveSimulatorEnvironment` lists, boots and shuts down through `<xcode-select -p>/usr/bin/simctl`, never `xcrun`, and `SimulatorPool` owns the leases. `docs/device-leases.md` covers them.
- The tab itself is the Android device tab: `DeviceSession`, `DeviceSurfaceView` and `AndroidDeviceView` branch on `DeviceTarget.isSimulator` where a simulator differs. `docs/android-emulator.md` covers the shared parts.

## Frameworks (measured)

The frameworks are private, so `SimulatorFrameworks` `dlopen`s them from the selected Xcode and reaches them only through the Objective-C runtime; nothing links them. CoreSimulator is in `/Library/Developer/PrivateFrameworks`, or the Xcode's own `Developer/Library/PrivateFrameworks`. **Xcode 27 moved SimulatorKit to `Contents/SharedFrameworks`**; earlier ones keep it in `Developer/Library/PrivateFrameworks`, and the loader tries both. A process keeps the first Xcode it loaded, so switching Xcode with `xcode-select` takes a relaunch.

`SimulatorDevice.find` opens CoreSimulator's service context for the developer directory and looks the UDID up in the default device set, the one simctl lists.

## Picker and session

- The picker's iOS Simulators section shows whether or not an Android SDK is found, and hides when no Xcode with simctl is selected. Booted simulators come first, with Show; the rest follow by form (iPhone, iPad, Apple Watch, other), newest runtime first, with Boot.
- **Show** connects at once. A simulator that is Booting, by hand or for another claim, lists under Booted with Show; the tab shows Booting and polls simctl once a second, for up to three minutes, then connects. **Boot** goes through `SimulatorPool.acquire` with a lease owned by the device tab, so it obeys the simulator and total caps, evicts as a claim would, and records the boot in `booted.json`. A cap refusal shows in the tab, and so does a simulator another owner leases. The lease lasts only until the boot finishes: in the same write, the tab hands the simulator to the shown hold below and drops the lease, so an agent can claim it at once. A boot that finishes after Change Device, or after the tab moved on, starts the grace instead. Without the app's command-line server, Boot refuses rather than boot outside the caps.
- **A device tab takes no lease on a simulator it shows**, as for an emulator. Showing one sets `shownUntil` on its boot row at once, without a sweep, so a simulator shown near the end of its grace stays up. `DeviceLeaseCoordinator`'s minute sweep then renews that hold for every simulator a live device tab shows, hidden tabs included. A shown simulator is never shut down for idling, and an agent can claim and release it meanwhile. Once no tab shows it, the hold lapses within three minutes and the five-minute grace starts. A simulator Plume booted then shuts down; one booted by hand never does. `docs/device-leases.md` has the details.
- A shut-down simulator shows "isn't booted" with a Boot button, not an error. The surface's `plumeID` value reads `notBooted` in that state.
- A simulator simctl reports as Shutting Down, after a grace shutdown or by hand, can't boot yet. The picker lists it with its state and Show, and the tab shows "Shutting down…" (`shuttingDown`) and polls simctl once a second, for up to a minute, then shows Boot. A shutdown pending in Plume's registry is never cancelled by showing the simulator. `Simulator.isShuttingDown` is separate from `isUp`, since the cap counts only devices up.
- Closing the tab stops capture and input and never shuts the simulator down.
- A simulator shut down while a tab shows it ends the frame stream within a second (`SimulatorDisplayConnection` checks the device state on its timer), and so does an input that finds it gone. The tab then shows the lost connection with Reconnect.

## Frames (measured)

- `SimulatorDisplayConnection` registers SimulatorKit's screen callbacks on the main display's port. They fire when the guest renders, so an idle screen sends one frame and then nothing.
- A frame is the simulator's live framebuffer IOSurface, not a copy. The session wraps it in a `CVPixelBuffer` (`CVPixelBufferCreateWithIOSurface`, no copy) to own it, reusing the wrapper while the display hands back the same IOSurface, and the view sets the surface as layer contents. The guest keeps drawing into that surface, and the display connection hands back the same IOSurface object for up to a second, so when the surface is unchanged `DeviceSurfaceView` calls the layer's private `setContentsChanged`, as WebKit does for an IOSurface drawn in place, rather than setting the same `contents` again.
- The framebuffer stays portrait (1206 × 2622 for an iPhone 17), and its pixel size is the touch space. Rotation is not supported yet.
- Streaming follows the session's sinks, as for an emulator: a hidden tab or occluded window stops the callbacks, and a new stream gets the current screen at once.

## Input (measured)

- **Touches** go through `IndigoHIDMessageForMouseNSEvent` as 0–1 points in the portrait framebuffer (`SimulatorTouchPoint`). A move is another down at the new point, since the builder refuses a dragged event type.
- **Trackpad scrolling** becomes a one-finger drag (`SimulatorScrollDrag`): the finger goes down at the pointer once the fingers move, follows the scroll deltas, and lifts when the gesture ends. A gesture that begins outside the device image, in the letterbox, sends nothing, since a finger on the clamped edge would start an iOS edge gesture. A click mid-scroll lifts the scroll's finger first, even one in the letterbox, which touches nothing else. AppKit's momentum events are dropped, because iOS flings from the drag's own speed. A mouse wheel's notches are ignored. On a watch the wheel turns the Digital Crown instead; its scale (`SimulatorDeviceConnection.crownDeltaPerNotch`) is not measured.
- **Keys** go as USB HID keyboard usages (`SimulatorKeyboardUsage`). **An iOS 27 guest ignores `IndigoHIDMessageForKeyboardArbitrary`**, but takes the same usage on page 0x07 through `IndigoHIDMessageForHIDArbitrary` sent to the digitizer, which is what `SimulatorHIDClient` sends. Shift, Control, Option and Caps Lock go down and up as real modifier keys, so the guest applies its own layout. ⌘ never reaches the guest: its chords stay with Plume's menus. The guest repeats a held key itself, so AppKit's repeats are dropped.
- **Paste.** ⌘V types the Mac clipboard's text key by key through `SimulatorHIDClient.type`, on a US layout. Characters without a US key are dropped.
- **Power and volume** go as consumer page (0x0C) usages through `IndigoHIDMessageForHIDArbitrary`: 0x30 power, 0xE9 volume up, 0xEA volume down. An iOS 27 guest ignores the Indigo button message for power, and **its Siri source crashes the guest's backboardd**, so it is never sent. Holding power invokes Siri, as on hardware; the toolbar's Power is a 50 ms press.
- **Home.** Xcode 26 and later drop the Indigo home button. On a phone or tablet, Home sends the home indicator swipe (`swipeHome()`), which returned to the home screen from Settings (*measured*). Relaunching SpringBoard (`launchSpringBoard`) also leaves an app but does nothing while SpringBoard is frontmost, on Search or a later page, so it is used only for a watch and an unknown form. A device with a hardware Home button gets the swipe too, which may open Control Center there; that is unmeasured.
- The toolbar shows Home, volume and Power. Back, Overview, rotation, folding, streaming and video quality are Android-only.

## Driving it from an agent

- `plume devices claim --kind=simulator [<udid>]` from a Plume tab leases the simulator to that tab and asks the tab's app (`PLUME_SOCKET`) to show it in a device tab, as an Android claim does (`devices.show` with `kind: "simulator"` and a `udid`). To reach a debug build, run that build's own tool (`<app>/Contents/Helpers/plume`) with `PLUME_SOCKET` set to the build's socket and `PLUME_TAB_ID` set to a tab ID from the control server's `tasks` command.
- In the picker, each simulator row is `device-picker-simulator-row`, labelled with its UDID. The Boot button in a tab is `simulator-boot-button`.
- `device-surface` reports the session state as its value: `streaming` once frames flow. A device surface streams only while its window reads visible, and every window reads occluded while the login session is locked. To stream there, launch the debug build with `PLUME_DEVICE_IGNORE_OCCLUSION=1` (`open --env PLUME_DEVICE_IGNORE_OCCLUSION=1 <app>`, or set it on the binary). The control server's `screenshot` still captures real pixels while locked. The override is `#if DEBUG` and covers Android device tabs too. A `click` or `pointerDrag` at a point inside its frame (`describe` gives the frame) reaches `DeviceSurfaceView` as a real mouse-down, drags and mouse-up, so it taps and swipes the simulator.

## Attribution

`SimulatorDevice`, `SimulatorDisplayConnection`, `SimulatorFrameworks` and `SimulatorHIDClient` derive from [serve-sim](https://github.com/EvanBacon/serve-sim) by Evan Bacon, under the Apache License 2.0. The license and notice are `Plume/Simulator/serve-sim-LICENSE.txt` and `serve-sim-NOTICE.txt`, and each derived file says so in its header.
