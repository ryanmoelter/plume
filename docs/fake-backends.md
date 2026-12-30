# Fake backends

Plume talks to services it doesn't own: GitHub, Linear, the Claude and Codex CLIs, Android devices. A feature that depends on one should have a fake of it, so an agent can build, test and drive the feature with no account, no network and no risk of writing to real data. The fake GitHub backend in `docs/review.md` is the worked example. The on-device model behind turn summaries has one too, `PLUME_FAKE_TURN_SUMMARY` (the PLUME-624 section of `docs/chat-list.md`), and so does the sleep helper, `PLUME_FAKE_SLEEP_HELPER` (`docs/releasing.md`). Device Streaming, which bills for real reservations, has `PLUME_FAKE_DEVICE_STREAMING` (`docs/android-remote-device.md`). Account quota needs no service at all: `injectUsage` puts readings for Claude, Codex or Antigravity into the running app's stores (`docs/control-server.md`).

## The rule

A fake replaces the service, not the feature. It sits behind the same protocol the real client implements, and everything above that protocol runs unchanged. A fake that skips the store or the view model proves nothing about them.

- **Stateful.** Every write changes the fake's state the way the service would, and the next read shows it. A fake that returns canned answers can't catch a view that reads stale state.
- **Strict.** The fake refuses what the service refuses, with the service's error text where it is known. A happy-path fake hides every error path.
- **Deterministic.** Ids come from a counter, the clock is injected, and any generated data has fixed inputs. Two runs give identical state, so a test can assert exact values.
- **Server and client.** Keep the service's state apart from the client's copy of it. Others' activity reaches the client only on its next fetch, which is the latency a real user sees.
- **Debug only.** Every fake is `#if DEBUG`. A Debug build of the app and PlumeTests can construct it; Release compiles it out.
- **Selected by environment.** A launch variable picks a named scenario. The fake never replaces the real backend because of saved settings.

## Recipe

1. **Find the seam.** Use the protocol the views already read, such as `PullRequestReviewing`. If a feature has no protocol yet, add the narrowest one that the real client and the fake can both implement.
2. **Split server and client.** Write the server as a value type with one method per write. Each method checks the service's rules, then changes the state. Write the client as the protocol's implementation over the server. It reproduces the real client's contract: refusals while a write is in flight, how a failure surfaces, and refetching after a write.
3. **Build scenarios from small functions.** A `Builder` holds sensible defaults, and each scenario edits only what makes it different. Name scenarios after what they show (`conflicts`, `read-only`), and keep one rich default that covers most states.
4. **Add knobs.** At least a delay, a failure per operation, and a way to make "someone else" act: environment variables for launch, and `#if DEBUG` menu items with `plumeID`s for a driving agent.
5. **Back it with real data where the feature reads real data.** The fake GitHub backend builds a real git repository, because the diff reads one. Build such data deterministically, under the app's support directory, and reuse it across launches.
6. **Hook it in at one place.** The registry or factory that creates the real client asks the fake first. Keep that hook to a few lines.
7. **Test the fake.** Cover each scenario's construction, every write's transition, every rule, and determinism across two builds. Move tests that used canned fixtures onto the fake.
8. **Document it.** The feature's doc lists the scenarios, the knobs, a launch command and how to add a scenario. It says which error messages are the service's text and which are approximations.
