# iCloud sync work

## Choose the check

Read [ADR 0028](../adr/0028-let-cksyncengine-schedule-normal-sync.md) before
changing sync ownership, scheduling, retry timing, or event handling.
Read [ADR 0032](../adr/0032-libraries-for-additional-icloud-accounts.md)
for the additional-account transport and the boundaries between libraries.

Use [the live CloudKit check](../building.md#run-the-live-cloudkit-check) for
commands, signing setup, cache locks, and saved results. That guide owns the
run instructions. Use the existing runner for signed transport tests and the
repo's Dev run path for app checks; leave build-output bundles unopened.

[Normal tests](../building.md#build-and-test) use the existing fake transport
and need no account or signing.
It tests repeatable failures and ordering, but cannot prove CloudKit behavior.
For changes to the transport or downloaded-file access, run the live check when
signed Development access is available. If it is unavailable, report that gap
and keep the account-free tests usable.

A live pass proves the contract's text, attachment-byte, and deletion checks
between two clients in one Mac test host. Physical Mac-to-iPhone push delivery,
background resume, and Production throttling need separate evidence. Use the
linked run guide's guarded Cloud Dev Mac and iPhone commands for device checks;
report missing prerequisites rather than treating a local-only Dev run as cloud
proof.
Report the command, exit status, passed/skipped counts, and saved result path.
A skip or a prior run against changed code is not proof of the current change.

## Gotchas from live testing

- **First fetch:** the real transport withholds record writes until the initial
  fetch is confirmed. The contract creates its zone first, confirms queued
  events, fetches, then writes records. Keep explicit contract transfers and the
  user-run Try Again path separate from normal app scheduling described in ADR
  0028.
- **Try Again:** this is an awaited fetch followed by all ready send steps on the
  current engine, not a request to schedule later work. Test that launch and
  foreground schedule and request one background fetch without waiting, while
  Try Again can finish a two-step attachment, stops when a batch reports a retry issue, sends an edit made during an earlier
  send, and returns its current result. When the control record no longer
  describes the active collection, test that it keeps the library and reports
  the iCloud data reset without fetching or sending.
- **Event order:** checkpoints can precede a returned batch. Confirm in order,
  stop at the target batch, and reject a different batch. A fresh engine can
  report initial sign-in; the contract validates the current account before
  acknowledging an account event.
  A scheduled send can follow an empty incremental fetch before the app commits
  that fetch. Its empty batch must not withhold already planned records; keep
  its checkpoint ordered. Initial fetches, record changes, errors, zone events,
  and uncommitted sends still block the provider until they commit.
- **Shared fake logic:** both adapters use the record mapper. Matching fake and
  real responses can hide the same mapping bug. Compare received fields with the
  original draft and downloaded bytes with the original file.
- **File grants:** CloudKit can grant access to an attachment while denying
  reads of ancestor cache directories. `CloudAssetFileCopy` uses
  `AttachmentFileIO.copyGrantedRegularFile` for that trusted SDK URL. Keep its
  regular-file and leaf-symlink checks. Keep untrusted imports on `RootedDirectory`;
  the granted-file API trusts path ancestors.
- **Attachment caches:** Put re-downloadable attachment bytes in the app-group
  `Library/Caches` subtree on iOS and the user cache directory on macOS,
  isolated by sync-mode store and sync generation.
  Treat system eviction as a cache miss while retaining accepted metadata for
  re-download. Cache sweeps verify and copy legacy store-local downloads before
  removing the old file. Keep user-added attachment bytes and queued upload
  bytes in durable storage. Trust the app-owned cache namespace root when iOS
  reports it through a directory alias, but reject malformed relative paths and
  every symlink below that root through the cache-owned resolver. Upload and
  import roots retain their stricter validation. Before leaving iCloud, promote
  every attachment into durable local storage; recover cache misses while the
  account is available, and abort without deleting metadata when it is not.
- **Failure evidence:** read the runner's stage error and saved test summary
  before diagnosing an app failure. The original live test failed because its
  startup sequence was wrong; the expanded test then found a real file-access
  bug. A harness failure and an app failure need different fixes.
- **Recovered reads:** `storeReadFailed` records the current store health, not a
  past fault. A later checked read clears only that flag. When reads overlap,
  use their start order: an older result must not overwrite a newer one. Keep
  other attention reasons until the step that owns them proves recovery.
- **Corrupt accepted records:** keep the archived record bytes, reset the engine
  on Try Again, and fetch the full zone. Before that fetch, record the exact
  archive revisions and restore only missing accepted metadata. Never restore
  local content. This keeps a local deletion as a deletion; a changed server
  record takes the normal delete-versus-edit path and returns, even over a
  queued delete. Mark only the recorded,
  valid `corrupt-shadow-*` revisions as resolved, and only after CloudKit ends
  the first full fetch with no issue. Keep the attempt and resolved markers in
  formats older builds can read, and keep the archive bytes exact. A restart
  must resume the full fetch, while a new archive revision must start its own.
  Do not treat the broad `legacyBindingV1` label as proof: old builds also used
  it for corrupt canonical records.
  When the bytes cannot be read, restore no accepted metadata and compare without
  a base: a fetched record returns over a queued delete, a snip that is gone from
  iCloud becomes a recovered snip, and content that differs goes to review. Hold
  the record's saves, deletes, and file metadata until the archive is resolved.
- **Cleanup:** the contract deletes only its unique test zone and checks that it
  is gone. A killed process cannot run cleanup, and an account change can block
  it. If cleanup fails, preserve the reported zone and account context. Confirm
  the same account and the exact test zone before any manual removal; never
  clear app zones to get a passing test.

Keep signing values, device IDs, logs, and account data in ignored local state.
Commit durable lessons here, not machine-specific run receipts. Keep the live
contract and its focused tests together when changing these checks.
