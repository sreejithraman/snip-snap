# 0032: Give each additional iCloud account its own library

The device library keeps its existing files, local-only option and native
CloudKit session. [ADR 0028](0028-let-cksyncengine-schedule-normal-sync.md)
still governs that session. Clipboard capture, history and optional clipboard
sync always belong to the device account.

An additional account signs in through Apple's CloudKit Web Services page in
a nonpersistent web view. Snip Snap intercepts the exact callback, verifies
the CloudKit identity and stores the session in this device's Keychain.
The client token in a distributed app identifies the container and environment.
Private requests also require an authenticated user. A restored session must
match the original user before it can access the private database.

Each local library has a stable UUID under its container and environment.
The account name is a device-local label. Selecting an account switches the
editor, drafts, lists, pending work and attachment storage together. An iOS
share keeps the destination it opened with and rejects a changed selection
before publishing. The device library remains the sole owner of clipboard
work during a switch.

Additional accounts use the same private record schema, collection generation,
merge rules and attachment checks as the device library. Their web sessions
cannot use the device's sync engine. The selected library fetches changes on
activation and periodically while active. Local edits schedule a transfer for
the library that owns them. Sync Now requests an immediate transfer. Each
transfer checks the collection before sending, and commits a change token only
after the corresponding records have been applied.

Signing out removes the session and hides the library. It preserves local
files and pending edits so an offline sign-out cannot lose work. Only the
same verified account can reopen that library. A locked Keychain or an
interrupted enrollment leaves a pending removal that resumes on activation.
An iCloud data reset keeps local content as in
[ADR 0024](0024-keep-the-local-library-after-icloud-data-reset.md).
Resuming sync after a reset requires confirmation because a merge can bring
back previously removed snips.
