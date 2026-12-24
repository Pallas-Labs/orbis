# Verify the Apple UI

Automated journeys run through [native lanes](../development.md#native-clients). Use this procedure when checking a real build by hand.

## Choose the build and target

1. Build and install the revision being checked. Record its commit and the installed app's binary digest. A build on disk is not evidence of what the device runs.
2. Name the platform, simulator ID, and session before opening the app. Confirm the target before trusting a snapshot. Simulators can share display names across runtimes.
3. Hold a simulator with a factory lease from the worker's host, never by booting one through the hub or `simctl`: start `factory lease run --hold --needs simulator --device "iPhone 17 Pro"` in the background ([Mac hosts](../development.md#mac-hosts)). It waits for a slot and prints one JSON line `{ lease, host, hubHostId, udid }`.
4. Build on the lease with `factory lease run --lease <lease> --out <dir> -- <command>`, where the command copies `Orbis.app` into `$LEASE_OUT`. The build comes back to `<dir>`.
5. In T3, call `device_open` with `hubHostId` and `udid`, install the `.app` from `<dir>` with the `agent-device` command it returns, then open, drive, screenshot, and record through that command. Keep the exact launcher, host configuration, and session flags returned by `device_open` on each agent-device command. Open no simulator but the lease's.
6. Take at least one `device_screenshot`. End with `device_close`, then `factory lease release <lease>`, which deletes the clone. A hold with no step for 20 min releases itself.
7. Use `xcrun simctl` only for what the hub cannot do, such as a permission grant, and only as a step on the lease: `factory lease run --lease <lease> -- xcrun simctl <...> "$LEASE_SIMULATOR_UDID" <...>`. tvOS simulators, which `device_list` does not show, run as `factory lease run --needs simulator --device "Apple TV 4K (3rd generation)"` steps and record with `simctl io`. Run `xcodebuild test` and the native lanes through `factory lease run` too.

For a Mac-hosted CLI session outside T3, select an explicit target:

```sh
	agent-device open app.orbis.client --platform ios --device "<simulator name>" --session orbis-ios --foreground
```

## Use isolated data

Open the live library only with the read-only key. A Debug build on the Mac or the iOS simulator reads it from `~/.orbis/config.json` on the Mac, which holds `serviceAddress` and `deviceToken`, so nobody types a key. A key stored in the app wins over the file, so look in a build that stores none, such as one on a lease's fresh simulator.

The service answers `403` to every request made with this key that is not a read, playing included, and the app shows its usual failure line. Go on with the look; never swap in another key to get past it. If a change goes through, the file holds the wrong key: stop and report it.

The Host makes the key with `POST /admin/people/host/keys` and the body `{"label":"Design looks","readOnly":true}`, then writes the file with `scripts/orbis-device-config.mjs --address <url> --token-file <path>`.

For playing, filing, renaming, and removal, use the native lane's disposable service and pairing. [Development](../development.md#find-the-implementation) identifies the fixture runner and client. The production library is in the Group, not the local development SQLite database.

## Check the environment before the product

Dismiss system alerts and credential sheets before judging an interaction. An Apple Account Verification alert or password prompt can intercept taps while the app still updates underneath it. Inspect the screenshot as well as the accessibility tree.

Take a fresh `snapshot -i` before selecting a ref. After an interaction, use refs from its settled frame or a new snapshot. Take a fresh snapshot for each timed reading too; a stale read can return an old value without an error.

Use exact refs when labels match several nodes. Confirm the expected heading, value, or navigation destination after the action. A non-empty tree diff records change, not completion of the intended action.

## Measure the claim

Read the control's frame, enabled state, and hittability before reporting clipping or occlusion. Compare its bounds with the window and neighboring controls. Check the end of a scrollable list before judging its footer.

For a control that appears unresponsive, exercise a known working control on the same build and screen. For a toggle, test both states and the return transition. When XCUITest cannot compute a hit point, compare its element frame with a manual tap before concluding the layout is broken.

Judge a UI change with real covers, long titles and a real count of Sets, and with a clip of each transition it touches. The repository is public, so pictures and clips of the live library stay on your machines; a PR shows the fixture's.

Use screenshots to show the state and geometry reads to support the claim. Record which scroll position and playback state the measurement covers.

## Preserve the result

Retain the [verification record and artifacts](../development.md#retain-verification-evidence). Include the steps, expected state, and observed state. Mark checks that were not exercised as unverified.
