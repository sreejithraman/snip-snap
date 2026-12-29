# Build and signing setup

Snip Snap keeps its public build settings in `Config`. A clean checkout does
not select an Apple team or signing identity.

## Build and test

Use Xcode 27.1 or later with Apple’s Metal toolchain:

```sh
xcodebuild -downloadComponent MetalToolchain
./scripts/build.sh
./scripts/test.sh
```

These commands do not sign the app. They need no Apple Developer account,
certificate, provisioning profile, or CloudKit access. The test command runs
the package tests, Mac app tests, and iOS unit tests. It stores Mac test data
and both app test builds under a fresh DerivedData folder. iOS tests default to
the iPhone 18 Pro Simulator. The iOS 27.1 runtime offers only iPhone Duo, so
install the iOS 27.0 or 27.2 runtime in Xcode Settings > Components, or set
`SNIP_SNAP_IOS_TEST_DESTINATION` to use another installed iOS Simulator.
If SimLock is installed, local iOS tests need an explicit destination; see
[Run the iOS test gate on a lease](ios-testing.md#run-the-ios-test-gate-on-a-lease).
After iOS tests pass, it checks the built app's Share extension and both privacy
manifests.

Failed Mac and iOS app tests preserve evidence under ignored
`artifacts/test-failures`. Each failed group keeps up to ten results and
200 MiB of result bundles, plus bounded summary and test JSON. Larger bundles
are omitted with a note. Successful runs still remove temporary DerivedData.
Remove saved evidence when finished. CI uploads each failed test group's
console output and its `artifacts/test-failures` evidence for seven days. A
crash, or a stall that `xcodebuild` ends by restarting the test host, keeps its
result bundle and stack. A hang that reaches the job's time limit keeps only the
log.

The iOS CI job lists any `SimLaunchHost` crash reports after it boots the
Simulator and again after the tests, with each report's time, exception, and
faulting frame. The list goes in the job summary, and a failed job uploads the
reports under `artifacts/simulator-crash-reports`. Hosted runners have crashed
`SimLaunchHost` with `SIGBUS`, which shuts the Simulator down mid-run. The
listing only records these crashes and never fails the job.

Use `./scripts/test-diagnostic.sh /usr/bin/xcrun ...` for test-tool diagnostics.
XCTest may print its environment after an invalid invocation. The wrapper
excludes inherited credentials, keeps a fixed system `PATH`, and preserves only
optional `DEVELOPER_DIR`, `SDKROOT`, and `TMPDIR`. Pass an absolute tool path.

To run either group on its own:

```sh
./scripts/test.sh --mac-only
./scripts/test.sh --ios-only
```

The Mac group includes policy and shared package tests. The iOS group runs
`SnipSnapiOSTests` with parallel XCTest disabled and checks the same app
build's bundles. An iOS test that runs past 180 seconds fails, and XCTest
adds a spindump of the hung app to its result bundle. The Mac and iOS CI jobs still run in parallel.

Run the full unsigned build matrix before a release:

```sh
./scripts/build-matrix.sh
```

The matrix builds the Mac app in Debug and the iPhone and iPad Simulator apps
in Debug. It also checks that each iOS app contains
`SnipSnapShareExtension.appex`. The defaults use generic Simulator
destinations, so the command needs no device ID. To build against installed
Simulator names, pass overrides:

```sh
./scripts/build-matrix.sh \
  --iphone-destination 'platform=iOS Simulator,name=Example iPhone' \
  --ipad-destination 'platform=iOS Simulator,name=Example iPad'
```

PR CI runs the selected groups in parallel on separate clean checkouts. Mac-only
and package-test-only changes skip iOS; docs-only changes skip both. iOS-only
changes, and release, delivery and local tooling the test jobs never run, run
only the policy checks on the Mac runner; that tooling skips iOS too. The existing required check,
`Tests and iOS compile check`, requires selection and all selected groups to pass.
It needs no second iPhone build. Both groups set `CODE_SIGNING_ALLOWED=NO` for
app builds. After merge, Beta candidate runs all tests and the full build matrix
once, including the separate iPhone and iPad builds and their extra simulator
architecture coverage. See [release automation](release-automation-plan.md) for
delivery and rapid-merge behavior.
Draft PRs skip both groups and fail that check. See
[When GitHub has no Mac](agents/workflow.md#when-github-has-no-mac).

Run the same release tests on an iPhone and iPad Simulator:

```sh
./scripts/release-matrix-tests.sh
```

This command runs the generated 25 MiB upload, download, hash, cache, and
interruption test on both device families. It also checks the 100 MiB total
boundary, quota and interrupted-upload retries, the iCloud limit action,
Share, and local attachment actions. Last, Safari opens a fixed loopback page
and invokes the embedded Share extension with the main app open, closed, and
unable to migrate. These process tests use the same per-run fixture setup,
ad-hoc Simulator signing and no Team ID. The default
Simulator names match the CI image. Override them without checking in a device
ID:

```sh
./scripts/release-matrix-tests.sh \
  --iphone-destination 'platform=iOS Simulator,name=Example iPhone' \
  --ipad-destination 'platform=iOS Simulator,name=Example iPad'
```

For everyday iOS changes, run focused UI methods or feature groups covering the
affected workflows, plus relevant unit tests. Select a booted Simulator and pass
its ID:

```sh
./scripts/run.sh --ios-simulator --simulator-id <booted-simulator-id> --ui-group editing
```

Use `--ui-test <test-method-name>` for one workflow. Choose related checks when
a change crosses feature boundaries. Focused coverage supports local handoff
and PR readiness. Reserve `--ui-test all` for scheduled integration runs or an
explicit request for a full suite.

For named smoke and feature groups, fixtures, and evidence guidance, see
[iOS checks](ios-testing.md). All Dev checks use this worktree's bundle ID, app
name, data store, and badge. The runner starts and cleans up the local Share
fixture for the full suite and related focused tests; these checks use Python 3
to serve the loopback page. Each run binds its own OS-selected port and passes
its fixture URL into XCTest. Separate worktrees can run Share checks concurrently
on their own Simulators.

## Run the local Dev app

```sh
./scripts/run.sh
```

With no local signing setup, this command uses ad hoc signing. The Dev app
uses local data and receives no CloudKit entitlement. macOS may ask for a new
Accessibility grant after the app changes.

To check the panel without interrupting whoever is using the Mac, name another
display by its `CGDirectDisplayID`:

```sh
SNIP_SNAP_BACKGROUND_DISPLAY_ID=<display-id> ./scripts/run.sh
```

The app launches behind the current app, opens its panel only on that display, and
quits if the display is missing. Settings, the Clipboard sequence panel, and capture
messages open there too. The app registers no global shortcuts, does not save the
panel's position, and does not start screen capture or open Accessibility prompts.
Native menus still take keyboard focus, and file pickers and Quick Look can open on
another display. Reopen the panel with `snipsnap app show`. Only Debug builds read
this setting.

Each worktree gets a numbered Dev slot. Claiming a slot or running
`./scripts/dev-slot.sh list` moves unused Mac, iOS and Cloud Dev build products
and compiler caches to the Mac's Trash. Cleanup requires an unclaimed slot and
Xcode metadata pointing to a worktree that no longer exists. It skips locked
builds and open files, and keeps app data, package checkouts, test results,
logs and recovery backups. An identical installed Cloud Dev copy also moves
to Trash. This leaves apps on devices and simulators alone.

For a stable developer-signed identity, copy the example once:

```sh
cp Config/Local.example.xcconfig Config/Local.xcconfig
```

Set `DEVELOPMENT_TEAM` in the copied file. Xcode can show your team in its
Signing settings. `Local.xcconfig` stays out of Git. The Dev command detects
the team and uses automatic Apple Development signing without changing the
project file.

Forks can also replace the public bundle, App Group, and CloudKit container
names in that local file.

For iOS Simulator checks, set `SIMULATOR_ID` to a booted simulator's UUID.
Both checks below use this worktree's isolated Dev app:

```sh
./scripts/run.sh --ios-simulator --simulator-id "$SIMULATOR_ID" --ui-test testSelectionPersistsAcrossLists
./scripts/run.sh --ios-simulator --simulator-id "$SIMULATOR_ID" --unit-test IOSAppModelTests
```

Choose either a UI test method or a unit test class per run.
Use `--unit-test all` to run the full iOS unit test target.

For selected tests, XCTest installs and launches the isolated Dev app; see
[iOS checks](ios-testing.md#run-targeted-tests). Runs without a test selector
install and open the Dev app through the runner.

For interactive runs, the runner logs each terminate, install, and launch stage.
Each setup command has a 60-second timeout; set `SNIP_SNAP_SIMULATOR_SETUP_TIMEOUT_SECONDS`
to change it. A timeout stops that command's process group, keeps the stage log,
and releases the Dev slot lock after owned processes stop. It leaves shared
Simulator services and other devices alone.

For a focused performance investigation, opt in to a coverage-free test build:

```sh
./scripts/run.sh --ios-simulator --simulator-id "$SIMULATOR_ID" \
  --unit-test IOSAppModelTests --performance
```

`--performance` requires `--unit-test` or `--ui-test`. It keeps the Debug
configuration and its optimization settings. It passes `-enableCodeCoverage NO`
to both `clean build-for-testing` and `test-without-building`. The clean build
ensures the log contains fresh compiler evidence. This adds build work; measure
the same test workload and configuration when comparing results.

Before installing or opening the Dev app, the runner checks the app target's
emitted Swift compiler command, including arguments from response files. It
rejects coverage instrumentation or missing compiler evidence. It does not treat
`CLANG_ENABLE_CODE_COVERAGE=NO` as proof that Swift coverage is disabled.
Ordinary test runs keep the scheme's coverage settings; the performance option
does not change the project or scheme.

The runner prints the path to a `build-performance.json` evidence file beside
the build log. With `--build-log /some/path/check.log`, it writes
`/some/path/check-performance.json`. The file records the configuration,
destination, test selector, actions, diagnostics mode, optimization flags,
coverage flags, raw app compiler commands, expanded arguments, and verification
result. A failed verification also writes its reason. Keep this file with the
build log and the corresponding `*-unit-test.log` or `*-ui-test.log` when
recording results. The evidence verifies app coverage instrumentation; it does
not establish a performance improvement or replace a measured test result.

To skip Xcode's failure diagnostic collection for an explicitly chosen test run:

```sh
./scripts/run.sh --ios-simulator --simulator-id "$SIMULATOR_ID" \
  --ui-test testSelectionPersistsAcrossLists --no-test-diagnostics
```

This passes `-collect-test-diagnostics never` to the test action. It also works
with `--unit-test`. Other runs collect diagnostics on failure. Test logs and
test failures are still reported. The option requires `--ui-test` or
`--unit-test` and can be combined with `--performance`. Leave it off when
investigating a failure that needs Xcode's verbose diagnostics.

## Cloud Dev and physical-device builds

For a local-only preview on a paired iPhone or iPad with Developer Mode enabled:

```sh
SNIP_SNAP_DEVELOPMENT_TEAM=<your-team> ./scripts/run.sh ios-device <device-udid>
```

This command signs, installs, and opens this worktree's Dev slot. It uses a
separate bundle ID and local store, with no CloudKit or App Group access.
Xcode needs a signed-in Apple developer account and an Apple Development
certificate. The command lets Xcode register the device and update its profiles.

Cloud-enabled physical-device builds need all of these inputs:

- An Apple development team
- A bundle ID registered to that team
- Registered App Group and CloudKit container names
- The lane's entitlement file

Keep the values in `Config/Local.xcconfig` on a development Mac. CI can pass
the same setting names as secret inputs. Set these names in the local file:

```text
DEVELOPMENT_TEAM = <your team>
SNIP_SNAP_PRODUCT_BUNDLE_IDENTIFIER = <your registered bundle root>
SNIP_SNAP_APP_GROUP_IDENTIFIER = <your registered App Group>
SNIP_SNAP_CLOUDKIT_CONTAINER_IDENTIFIER = <your registered iCloud container>
CODE_SIGN_ENTITLEMENTS = Config/LocalMac.entitlements
SNIP_SNAP_IOS_APP_CODE_SIGN_ENTITLEMENTS = Config/LocalIOS.entitlements
```

Copy the public Dev templates, then keep the copies out of Git:

```sh
cp Config/CloudDev.macOS.example.entitlements Config/LocalMac.entitlements
cp Config/CloudDev.iOS.example.entitlements Config/LocalIOS.entitlements
```

The two files use each platform's push entitlement key. They also include the
App Group and CloudKit capabilities and select the Development CloudKit
environment. Do not reuse them for an official release. Do not put a team ID,
profile name, device ID, certificate, or local path in a tracked file.

### Copy local signing settings into worktrees

Keep your local signing files in `Config` in the primary checkout—the original
clone, rather than a temporary worktree. Git ignores these files. Use regular
files, not symlinks, so each worktree gets its own copy.

The tracked `.codex/environments/environment.toml` configures Codex's macOS
worktree setup to run:

```sh
./scripts/setup-local-signing.sh
```

The script finds the primary checkout through Git and copies `Local.xcconfig`
and any of these files that exist: `Local.entitlements`, `LocalMac.entitlements`,
`LocalIOS.entitlements`, `MacRelease.entitlements`, and `TestFlight.entitlements`.
It checks that source and destination paths are ignored and untracked. It refuses
symlinks and conflicting files, and leaves matching copies alone on repeat runs.
Edits in one worktree do not change the primary checkout or other worktrees.
To refresh an edited copy, compare it with the primary copy and move it aside
before running setup again.

If the primary checkout has no `Local.xcconfig`, setup does nothing. Unsigned
contributors need no local signing files. CI still supplies its own protected
inputs. Certificates and private keys stay in Keychain; profiles stay in Xcode.
Only the setup script and Codex environment file belong in Git.

Codex's desktop app runs the configured setup when it creates a worktree. Other
clients must call the script themselves: in T3, add it as a project script and
turn on **Run on worktree create**. T3 does not share Codex's environment runner.
For an existing worktree, run the command above by hand. See the
[Codex local environment docs](https://learn.chatgpt.com/docs/environments/local-environment).

Setup copies files; it does not check Apple access. Check the chosen lane after
setup:

```sh
./scripts/signed-lane-preflight.sh cloud --destination 'platform=macOS'
```

Cloud Dev uses a separate installed-app identity. By default, the build adds
`.dev` to the resolved iOS app identifier and configured App Group. For example:

```text
App:             <bundle root>.ios.dev
Share extension: <bundle root>.ios.dev.share
App Group:       <App Group>.dev
CloudKit:        <the same container>, Development environment
```

Register the two Cloud Dev App IDs and the Cloud Dev App Group with the team.
Give both targets the Cloud Dev App Group. Give only the main app the existing
CloudKit container. If the registered names differ, set
`SNIP_SNAP_DEV_IOS_PRODUCT_BUNDLE_IDENTIFIER` and
`SNIP_SNAP_DEV_APP_GROUP_IDENTIFIER` in ignored `Local.xcconfig` or the
protected CI job.

The separate bundle IDs let Cloud Dev and TestFlight stay installed together.
The separate App Groups keep their device data apart. The shared CloudKit
container still keeps Development data apart from Production data.

The CloudKit entitlement grants access; it does not force sync on. The signed
Dev app still works from its local store when the user leaves iCloud Sync off.
Normal numbered Dev builds remain local-only and carry no CloudKit entitlement.

For a Mac Cloud Dev compile check, use the shared build command. Replace
`<registered-slot>` with this worktree's slot shown by `scripts/dev-slot.sh list`
and register its numbered Dev identity and App Group as described in
[Run Cloud Dev on Mac and iPhone](#run-cloud-dev-on-mac-and-iphone).
Leave the resulting build-output bundle unopened:

```sh
./scripts/cloud-dev.sh build --platform macos --slot '<registered-slot>'
```

For a signed Cloud Dev iPhone or iPad build, use the guarded command. A generic
device build checks signing without storing a device ID:

```sh
./scripts/cloud-dev.sh build
```

The command runs the Development-environment preflight, selects the fixed Cloud
Dev IDs, uses the orange-scissors `AppIconDev`, and labels the app **Snip Snap
Dev**. It embeds the matching Share extension. TestFlight keeps the plain
icon, production IDs, production App Group, and Production CloudKit data.

To check one registered phone without saving its ID in Git, pass Xcode's local
destination at run time:

```sh
./scripts/cloud-dev.sh build --destination 'id=<your local device ID>'
```

Build-only bundles stay unopened. Use the guarded run commands below to install
and open Cloud Dev apps. The preflight lists missing setting names but does not
print their values.

For Mac only, `SNIP_SNAP_DEV_APP_GROUP_IDENTIFIER` may use
`<configured signing team>.<group name>.cloud.dev<slot>` instead of a registered
`group.` identifier. The guard checks that this prefix matches the configured,
signed, and provisioned team. [Apple authorizes these Mac groups without registration](https://developer.apple.com/documentation/xcode/accessing-app-group-containers).
iPhone builds still need a registered `group.` identifier and profile grant.
The two platforms share their Development CloudKit container and collection;
their App Group identifiers may differ. Keep per-platform values in local command
environments when testing this option.

### Run Cloud Dev on Mac and iPhone

```sh
./scripts/run.sh cloud-mac
./scripts/run.sh cloud-ios-device <paired-device-udid>
```

Both commands claim this worktree's numbered Dev slot. Unlike the build-only
Cloud Dev identity above, the run path defaults to these registered identities:

```text
Mac app:         <bundle root>.cloud.dev<slot>
iOS app:         <iOS bundle root>.cloud.dev<slot>
Share extension: <iOS Cloud Dev app ID>.share
App Group:       <configured App Group>.cloud.dev<slot>
CloudKit:        <configured container>, Development environment
```

The app displays **Snip Snap Cloud Dev <slot>** and its existing numbered Dev
badge. Cloud Dev apps have separate bundle IDs and local stores from both
ordinary local-only Dev apps and release apps. Their iCloud data is shared with
other apps using the same Development container and iCloud account.

Register these App IDs and the App Group with your development team and grant
the main apps the CloudKit container. The iOS Share extension gets only the App
Group. Keep the entitlement input templates' build-setting placeholders so the
run command can select its isolated group. For custom registered names, set
`SNIP_SNAP_DEV_MAC_PRODUCT_BUNDLE_IDENTIFIER`,
`SNIP_SNAP_DEV_IOS_PRODUCT_BUNDLE_IDENTIFIER`, and
`SNIP_SNAP_DEV_APP_GROUP_IDENTIFIER` in ignored local settings or environment
variables. Each run identity must end in `.cloud.dev<slot>`. `scripts/dev-slot.sh list` shows slot
ownership. Never assign a slot already owned by another worktree.

The run command performs the Development signing preflight, builds, and checks
the actual signature, app identity, CloudKit environment, push entitlement,
App Group, embedded profile grants, and iOS Share extension access on the staged
copy. It moves that verified copy into the Dev slot's installed-app directory
before opening it. A failed launch or phone install preserves the previous app
in the backup directory reported by the command. The Mac's isolated store path is embedded in its
signed bundle and used for saved snips, clipboard history, and sync state on
ordinary relaunches as well. Builds and launches use a per-platform slot lock.
The Mac run confirms that the installed executable is running before reporting
success.
If an interrupted run leaves a lock, confirm that its recorded process and any
surviving build subprocesses using that cache have stopped before removing it.

The iPhone must be paired, connected, unlocked, and have Developer Mode enabled.
In Settings, open the **iCloud** tab on Mac or find the **iCloud** section on
iPhone, then turn on **Sync with iCloud**. Create a disposable snip on each device,
move one from Inbox into a test list on iPhone, and verify the changes on Mac.
Check automatic delivery first. If sync fails and **Try Again** appears, use it
and record the retry result separately. Relaunch and check again to verify
persistence. Record the build, OS versions, outcomes, and
any failures in ignored local evidence. These Development apps do not sync with
TestFlight or installed Production releases.

### Run the live CloudKit check

Maintainers with valid Cloud Dev signing and container access can run the
small fake-versus-real transport contract:

```sh
SNIP_SNAP_RUN_CLOUD_DEV_TRANSPORT_CONTRACT=1 \
  ./scripts/cloud-dev-transport-contract.sh
```

The command runs the signed Development preflight first. It uses a unique
temporary zone and two independent sync clients to check zone creation, the
initial fetch, text and attachment delivery, exact attachment bytes, record
deletion, and deletion delivery to the second client. Both the fake and real
CloudKit transports run the same checks. Against CloudKit, the contract also
checks that a clipboard fetch creates no zone: only a save creates it, and
deleting clipboard history removes it. It also remakes the zone during a first
and a later clipboard upload, and checks that each conflicts and the next one is
whole.
The test verifies the account on account events and before cleanup, then deletes
its temporary zone and checks that it is gone. Errors name the failed stage;
cleanup errors retain the original failure too.

This tests real CloudKit requests from a Mac test host. It does not replace a
Mac-to-iPhone app check for push delivery, background resume, or production
throttling. Use the guarded `scripts/run.sh cloud-mac` and `cloud-ios-device`
commands above for the physical app check. `scripts/run.sh ios-device` remains
local-only with CloudKit disabled. Report missing signing, account, device, or
interaction access as a device-proof gap. A Development run also cannot prove
Production throttling.
Contributor CI does not run the live command. If local signing or container
access is missing, leave the live check unchecked; a skip is not a pass.

Each run uses this worktree's ignored `.build/cloud-dev-transport-contract`
directory as its build cache. Set `SNIP_SNAP_DERIVED_DATA` to an absolute path
to use another cache. Runs cannot share a cache at the same time. A second run
reports the lock path and stops. If a killed process leaves a lock, confirm it
has stopped before removing that lock directory. The command keeps a new
ignored evidence directory under
`artifacts/cloud-dev-transport-contract` for every run. It contains the
`.xcresult`, its JSON summary, the `xcodebuild` log, and a local-store directory.
The host uses a unique store path there; the file appears only if it writes
local data. Set `SNIP_SNAP_CLOUD_DEV_TRANSPORT_CONTRACT_ARTIFACTS` to an absolute
path to put that evidence elsewhere. Once preflight passes, the command prints
the evidence path on success, failure, and skip. Setup and preflight errors
appear in the terminal before a run starts. A failed `xcodebuild` keeps its exit status and
prints the test totals and reported test failure text when it can read them.

### Probe a second iCloud account in Development

This optional Mac test uses two launches of the signed test host. It does
not change the device account or open a saved library. It needs the signed
Development setup above, a device iCloud account, a different test account,
and a [CloudKit Web Services API token](https://developer.apple.com/documentation/cloudkit/obtaining-an-api-token-for-an-icloud-container)
for the same container. The token's URL redirect must be
`https://snip-snap.invalid/cloud-dev`. The test intercepts that navigation in
a nonpersistent web view and cancels it. No callback server is needed.

First run `keychain` to check that the signed app can save, read, rotate,
and remove a temporary credential. This offline check needs no token or
Apple sign-in. Pipe the Development API token from a credential manager
for `write` and `verify`. These examples use an authorized 1Password
reference in `WEB_API_TOKEN_REF`.

```sh
export SNIP_SNAP_RUN_CLOUD_DEV_TRANSPORT_CONTRACT=1
SNIP_SNAP_WEB_PROBE=keychain ./scripts/cloud-dev-transport-contract.sh
op read "$WEB_API_TOKEN_REF" | SNIP_SNAP_WEB_PROBE=write ./scripts/cloud-dev-transport-contract.sh
op read "$WEB_API_TOKEN_REF" | SNIP_SNAP_WEB_PROBE=verify ./scripts/cloud-dev-transport-contract.sh
```

Sign in to Apple as the additional account during `write`. The test
checks both identities and uses private control, metadata and payload zones
with a random prefix. It saves a snip and a binary file through the app's
sync code. The second launch must restore the session from this Mac's Keychain,
check the account, compare text, metadata and all 8,192 downloaded bytes,
sync a deletion and confirm cleanup of all three zones and the Keychain
entries. Keep both test summaries. A pass covers
two processes on one Mac. It leaves iPhone delivery, background sync, and
native client compatibility unverified.

Verify encryption separately against the live Development schema. The adapter
sets `isEncrypted` on encrypted fields and checks that flag when Apple returns
it. CloudKit can omit this flag on reads. A matching
value alone cannot prove its storage class. With a fresh Development schema
export, compare it with the checked-in schema using
`ruby scripts/cloudkit-schema.rb CloudKit/SnipSnap.ckdb <exported-schema>`.

If interrupted, retry `verify`. If the session expired or setup failed after
saving it, use `cleanup` in place of `verify` with the same input pipe. It
requires interactive sign-in to the original test account and only removes
the recorded test zones and session. Cleanup alone proves no data transfer.

### Connect an additional account on Mac and iPhone

Use the signed Cloud Dev setup above. Provide the same Development API token
at each launch. The runner passes it to the verified installed app. Ordinary
contributor builds require no token.

```sh
op read "$WEB_API_TOKEN_REF" | SNIP_SNAP_CLOUD_DEV_WEB=1 ./scripts/run.sh cloud-mac
op read "$WEB_API_TOKEN_REF" | SNIP_SNAP_CLOUD_DEV_WEB=1 ./scripts/run.sh cloud-ios-device "$DEVICE_UDID"
```

These apps use the account's real Development library. In **Settings → iCloud**,
add the same additional test account on both devices. With the new library
open, save disposable text and a file on Mac. Compare the text and exported
file bytes on iPhone. Change both there and check them on Mac after relaunch.
Delete only the test snip and verify the deletion on iPhone. Record whether
each transfer arrived automatically or needed **Sync Now**. Switch back and
check that the device library and clipboard history stayed separate.

## Make an official release

Set the next planned marketing version in a normal reviewed change:

```sh
./scripts/set-release.sh 0.5.0
```

This updates `Config/release.json` and the public Xcode setting. It does not
change a build counter. Protected CI generates that number when it makes a beta.

Official releases use the team from `Local.xcconfig` or
`SNIP_SNAP_DEVELOPMENT_TEAM`. Copy the separate production entitlement template
once:

```sh
cp Config/MacRelease.example.entitlements Config/MacRelease.entitlements
```

The copied file stays out of Git. Set the run-only
`SNIP_SNAP_MAC_RELEASE_ENTITLEMENTS` environment variable if you keep it at
another path. The release command does not reuse the Development entitlement
file used by Cloud Dev. It requires the production CloudKit container and
checks both the archived and exported app's signed entitlements before
notarization.

Then provide the release credentials:

```sh
export SNIP_SNAP_SIGNING_IDENTITY='YOUR_SIGNING_IDENTITY'
export SNIP_SNAP_NOTARY_PROFILE='YOUR_NOTARY_PROFILE'
export SNIP_SNAP_MAC_PROVISIONING_PROFILE_SPECIFIER='YOUR_DEVELOPER_ID_PROFILE_NAME'
./scripts/release.sh --build-number 7
```

The release command runs `scripts/test.sh` after its signing preflight and
before archiving. If SimLock is installed, give it a Simulator as described in
[Run the iOS test gate on a lease](ios-testing.md#run-the-ios-test-gate-on-a-lease).

The identity can come from the local Keychain instead of the first variable;
the release command finds the matching Developer ID identity for the selected
team. The notary profile name points to credentials stored by `notarytool` in
the Keychain. CI can pass the same named inputs through its secret store.
The provisioning profile must be a Developer ID profile for the Mac App ID.
It must grant the production CloudKit container and production push. Xcode
embeds it in the app, and the release check reads it back before notarization.

The release command creates its export options in a private temporary folder.
No personalized entitlement file, export file, certificate name, profile, or
team ID belongs in Git.

## Prepare a TestFlight build

TestFlight uses a separate iOS lane. It does not change the Mac release path.
First, copy the production entitlement template:

```sh
cp Config/TestFlight.example.entitlements Config/TestFlight.entitlements
```

The copied file stays out of Git. Its names come from `Local.xcconfig` or the
same run-only `SNIP_SNAP_*` inputs used by protected CI. It selects CloudKit
Production for the main app. The Share extension keeps its App Group-only
entitlement. The main App ID must also have Push Notifications enabled, and its
current distribution profile must grant the production push entitlement.

Check the signed settings without uploading:

```sh
./scripts/signed-lane-preflight.sh testflight \
  --scheme SnipSnapiOS \
  --configuration Release \
  --destination 'generic/platform=iOS'
```

Create and inspect a release archive:

```sh
./scripts/testflight.sh archive --build-number 7
```

The command runs the public policy and package tests, then the Simulator build
matrix. If SimLock is installed, its iOS tests need a Simulator, as for the
release command. The iOS release gate leaves the Mac app-host tests to their normal CI
job. It checks the signed app and embedded Share extension for the expected
bundle IDs, team, App Group, production CloudKit access, version, build,
privacy manifests, and dSYM. It rejects CloudKit access on the Share extension
and asks Xcode to use App Store Connect distribution signing during export.
An automatically signed archive may still use Apple Development signing;
Xcode replaces that signature when it exports the build for App Store Connect.
The archive also records its source commit and whether the worktree was clean.
An upload rejects an archive that does not match the exact clean public commit.
You can create an archive on a feature branch to test the lane, but do not send
that archive through Organizer.

A maintainer can upload the checked archive:

```sh
SNIP_SNAP_CONFIRM_TESTFLIGHT_UPLOAD=YES \
  ./scripts/testflight.sh upload --build-number 7
```

The upload command runs only from a clean commit that equals `origin/main`.
It can use an Apple account already signed in to Xcode or the run-only
`SHOWROOM_APPLE_*` inputs supplied by the global Showroom Apple profile. The
command writes its export options in a private temporary folder, turns off
Xcode build-number changes, and keeps logs under the ignored `artifacts`
folder.

Never run the upload from pull-request CI. The protected beta workflow runs
only on `main`, and its `apple-release` environment keeps secrets away from
forks and pull requests. The numbers above are examples for a local maintainer
check. GitHub Actions generates the real number from its run number and the
offset in `scripts/release-build-number.sh`.

## Check tracked inputs

```sh
./scripts/tracked-input-policy.sh
```

This check reads files tracked by Git. It rejects personal signing settings,
home paths, device IDs, Apple credential files, and private-key blocks. It
permits public product names and clear fake test values. Existing Git history
stays as-is unless a separate security check finds a real credential. Rotate
any such credential before cleaning history.

Before staging new source files, include nonignored untracked files:

```sh
./scripts/tracked-input-policy.sh --include-untracked
```

Local `scripts/test.sh` runs include those files automatically. CI checks tracked
inputs only. Both modes exclude ignored local state.
