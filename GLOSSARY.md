# Snip Snap

Snip Snap keeps saved snips apart from temporary clipboard history and groups those snips into lists.

## Language

**Snip**:
A saved piece of text with optional file attachments.
_Avoid_: Clip, item, capture item

**Snip (action)**:
Capture content as a saved snip. Its confirmation says **Snipped**.

**Snap (action)**:
Put content back on the system clipboard. Its confirmation says **Snapped**
and explicitly says what was copied. Menu actions keep the familiar **Copy**
label. Copying an eligible saved snip also marks it Done.

**Clipboard entry**:
A record of content captured from the Mac clipboard or added through Paste on iOS, kept in clipboard history.
_Avoid_: Snip, clipboard snip

**Pinned snip**:
A saved snip kept at the top of its list for quick reuse. A pinned snip cannot be Done.
_Avoid_: Favorite, clipboard entry

**Pinned clipboard entry**:
A clipboard entry kept at the top of clipboard history for quick reuse. It stays through history trimming and Clear History until the user unpins or deletes it.
_Avoid_: Pinned snip, saved snip

**List**:
A named group that owns an ordered set of snips.
_Avoid_: Section, folder

**Inbox**:
The built-in list that receives snips when no other list applies.
_Avoid_: Panel, snip list

**Panel**:
The main Snip Snap window that shows lists, snips, and clipboard history.
_Avoid_: Inbox, inbox window

**Local-only mode**:
A per-device storage choice that keeps saved snips on that device and does not use iCloud.
_Avoid_: Offline mode, local account

**iCloud sync**:
A per-device storage choice that keeps saved snips in a local cache and syncs them through the user's private iCloud database.
_Avoid_: Cloud mode, online mode, Snip Snap account

**Device library**:
The original library on this device. It can stay local or sync with the Apple
Account signed in to the system. Clipboard history stays with this account.

**Additional account**:
An iCloud account signed in through Snip Snap. It has its own library and
a name chosen on this device. Selecting it leaves the device account unchanged.

**Recovered snip**:
A saved copy created when a three-way merge finds different edits to the same field. It links to the current snip until the user chooses which edit to keep or keeps both as normal snips.
_Avoid_: Conflict, error copy

**Done / Not Done**:
The two completion states for a snip. Compact controls use these labels;
menu actions use **Mark Done / Mark Not Done** to name the next action.
_Avoid_: Complete, Incomplete

**Agent context**:
Human-readable work context saved with an agent-created snip. Its display label
uses the session title when available and otherwise the Git branch name.
_Avoid_: Session ID, agent badge

**Sync generation**:
A random identity for one version of the user's synced collection. Devices must match it before they may upload.
_Avoid_: Schema version, account ID

**iCloud data reset**:
A CloudKit notice that synced data was purged or its encrypted data was reset, or a control record that no longer describes this device's collection, such as a different sync generation. Snip Snap stops sync, keeps the library on this device in local-only mode, and retires the old sync generation.
_Avoid_: Recovery choice, sync conflict

**Marketing version**:
The public three-part app version, such as `0.5.0`. It names one planned stable release across iOS and Mac.
_Avoid_: Release number, short version

**Build number**:
One internal positive integer for a set of iOS and Mac files built from the same commit. It always rises and never resets.
_Avoid_: Beta number, run attempt

**Beta**:
A tested build offered through TestFlight, the Sparkle beta channel, a GitHub prerelease, or the `snip-snap@beta` cask before stable release.
_Avoid_: Prerelease version in an Apple bundle

**Promotion**:
Publishing the exact tested beta files as stable without rebuilding them or changing their marketing version or build number.
_Avoid_: Rebuild, rerelease
