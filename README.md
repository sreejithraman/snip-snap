<p align="center">
  <img src="SnipSnap/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="128" height="128" alt="Snip Snap app icon">
</p>

<h1 align="center">Snip Snap</h1>

<p align="center">
  Save text and files on your Mac. Use them when you need them.
</p>

<p align="center">
  <a href="https://sree.world/snip-snap">Website</a> ·
  <a href="https://github.com/sreejithraman/snip-snap/releases/latest">Latest release</a> ·
  <a href="docs/CHANGELOG.md">Changelog</a>
</p>

## Install

```sh
brew install --cask sreejithraman/tap/snip-snap
```

Snip Snap needs macOS 26 or later. Grant Accessibility access when asked so
system-wide capture, Shift shortcuts and direct paste can work.

## Keep snips ready

- Press Left Shift twice to capture selected text.
- Press Right Shift twice to open your snips.
- Save text and files, sort them into lists, and find them fast.
- Keep recent clipboard entries, pin favorites, and pause or skip capture.

Everything stays in a small panel where you can edit, copy, or drag snips back
into your work.

## Reuse a clipboard entry

Hold Command and press Left Shift twice to open Clipboard, or click its tab.
Type to filter and use ↑ or ↓ to select an entry. Return, the row's leading
button and Command-1 through 9 run the main action: copy, or paste into the
previous app. Snips in a list work the same way, and pasting a snip marks it
Done. The main action starts as Copy; change it in Settings → General.
Option-Return runs the other action, and Option-Shift-Return uses plain text;
hold Option to see the button change. Without Accessibility access or a destination app, Paste copies
instead so you can paste with Command-V. Command-C always copies the selection.

Use View options to show text, links, images or files. Press Command-Y for a
full preview, Command-P to pin or unpin, and Command-Delete to delete, with
Undo in the toast. Double-click a text entry or press Command-E to edit it in
place; double-click an image or file to preview it. Right-click a row for the
same commands, with their shortcuts.

In Clipboard or global Search, click an image thumbnail to preview it without
copying. Press Escape or click Done to return to the results. Long text is
selectable in the preview. For very long lines, use the section menu or arrows
to read the full entry. Copy on the row still copies all of it.

On the Clipboard tab, open More (…) to pause recording, skip the next copy
or clear unpinned history. Resume and Cancel Skip appear above the entries
while those controls are active. In Settings →
Clipboard, exclude apps, choose a recent history limit of 10, 25, 50 or 100,
or turn off image text recognition. Recognition runs locally on your Mac and
keeps the extracted text in memory. App exclusions check the frontmost app
and the source reported by the clipboard. Pause capture for background copies
whose source is unknown.

Pins stay until you remove them. Local files have their own history limit.
Lowering a limit can remove old unpinned entries on synced devices.
On iPhone and iPad, tap Paste to capture an entry, use View options to filter
by type, and tap the eye to preview it.

### Work with several entries on Mac

Clipboard selects like a list: click an entry, Command-click to add or remove
one, and hold Shift and click or press an arrow key to select a range. Click
empty space to clear the selection. Right-clicking a selected entry acts on
the whole selection, and dragging it takes them all; drop them on a list tab
to add them to that list.

- **Merge** joins the selected text entries with new lines into a new entry
  at the top of Clipboard. The originals stay.
- **Paste in Order** (Shift-Command-Return) pastes the first item into the
  previous app, in the order you clicked them, or list order for a range. Move
  to the next field and choose Paste Next, or press Control-Command-Return
  while the shortcut is shown. Switching apps, copying something else,
  reopening the panel, recording a shortcut or waiting two minutes stops
  automatic pasting.
- **Copy in Order** lets you paste each item with Command-V, then choose Copy
  Next. Without Accessibility access or a destination app, it appears in place
  of Paste in Order.

Switching libraries stops both Paste in Order and Copy in Order.

Edit changes a text entry in history, including on synced devices when
enabled. Copy it to use your changes. Saving a formatted entry as plain text
removes its formatting.

## Command-line access

The Homebrew cask installs the `snipsnap` CLI with the app. `add` saves text to
Inbox or a named list and marks its origin as Agent. Snip and list commands
run through the app, which the installed CLI starts when needed. Use
`snipsnap --help` for the full syntax and [CLI guide](docs/cli.md) for workflows.

```sh
snipsnap lists create Research
snipsnap add "Follow up tomorrow"
printf '%s' "Review the release notes" | snipsnap add \
  --list Research --session-title "Release follow-ups"
snipsnap list --json
snipsnap show SNIP_UUID --json
printf '%s' "Revised note" | snipsnap update SNIP_UUID \
  --if-updated-at UPDATED_AT
snipsnap show SNIP_UUID --json
snipsnap delete SNIP_UUID --if-snip-revision SNIP_REVISION --yes
snipsnap lists list
snipsnap lists show Research --json
snipsnap lists rename LIST_UUID Reading --if-list-revision LIST_REVISION
snipsnap lists show LIST_UUID --json
snipsnap lists delete LIST_UUID --if-list-revision LATEST_LIST_REVISION --yes
```

Agent snips show a sparkle and their session title. When no title is supplied,
the CLI records the current Git branch instead. Session IDs are never shown.

Agents running in this checkout discover the repo skill at
`.agents/skills/snip-snap`. An explicit request UUID lets you check a pending
or uncertain command with `snipsnap status REQUEST_UUID`. Retry a pending add
with the same ID, text, and options. If the outcome is unknown, inspect the
library and use a new ID only if another add is needed.
For snip updates, copy `updatedAt` from the latest `list` or `show --json`
result. For deletion, copy that snip's value from `snipRevisions` in the same
result. A content or metadata change invalidates the deletion revision.
For list rename and delete, copy `listRevision` from the latest
`lists show --json` result. A change to the list settings or its membership
invalidates that revision; reread after a conflict.
List create and rename return `resultListID` in JSON, including on a retry.
The CLI asks the running app to process reads and edits. The app updates
the UI and schedules iCloud sync after writes. If the app cannot start, a new
command is not left queued. Compact write results and uncertain request markers
remain on disk so reusing an old request UUID cannot run a mutation twice. Successful
read results are removed after display.
The private command handoff directory is excluded from backups. Expired pending
requests and read results are pruned while the app runs, at its next launch, or
on a later CLI command or `status` check. `help` does not prune this directory.

## Private by default

Snip Snap needs no sign-in and has no tracking. Snip Snap does not send
local-only data to CloudKit. Turn on iCloud Sync to sync saved snips and
attachments.

To use another iCloud account, choose **Add iCloud Account** in Settings
(in the **iCloud** tab on Mac).
Give the library a name on this device and sign in with Apple. Use the account
menu above your snips to switch back to the device library or to another
account. Each keeps its own snips, lists, attachments and drafts. Clipboard
history always belongs to the device account.

Add the same account separately on each device. Leave that library open in
the foreground to receive changes, or choose **Sync Now** from its menu in
Settings. Signing out hides the library and removes its sign-in from this
device. Local files and pending edits stay on the device for the next sign-in
to that account. Signing out leaves iCloud data alone.

Snip Snap stores synced snips and attachments in each account’s private
iCloud database. Snip Snap’s maintainers cannot inspect your private records
in CloudKit Console. Apple encrypts synced data in transit and at rest.

The device account uses Apple’s native CloudKit sync. Its encrypted fields
and attachments are end-to-end encrypted only with
[Advanced Data Protection](https://support.apple.com/en-us/102651).
Additional accounts use CloudKit Web Services. Snip Snap sends text and
files directly to Apple over HTTPS and asks CloudKit to encrypt user fields.
Snip Snap cannot guarantee end-to-end encryption for these web transfers.

Snip Snap supports iCloud Sync attachments up to 25 MiB each and 100 MiB total
per snip. These are Snip Snap limits, not Apple limits. Local-only attachments
do not use these sync limits.

Release builds contact the public update feed to check for new versions.

## Build from source

Use Xcode 27.1 or later with Apple’s Metal toolchain. A clean checkout needs no Apple Developer account:

```sh
xcodebuild -downloadComponent MetalToolchain
./scripts/build.sh
./scripts/test.sh
./scripts/run.sh
```

The Dev app uses ad hoc signing by default. See
[Build and signing setup](docs/building.md) for optional developer signing,
Cloud and device needs, fork identifiers, and official releases.

## License

Snip Snap uses the MIT License. See [LICENSE](LICENSE) and
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
