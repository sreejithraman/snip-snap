# 0033: Store clipboard content in separate files

Clipboard history was one JSON file. Every copy, repeat copy, pin, delete and
sync merge read all of it and wrote all of it back, so a 1 KB copy into a full
history could write more than 100 MB. History is now an index and one file per
piece of content, and a change writes the index and only the content that is
new.

This changes the local file only. The iCloud format, app-owned copies of pinned
files (`ClipboardFiles`) and the limits on history are unchanged.

## Layout

`clipboard.json` is the index. It holds a format number, each entry's details
in order, and the name of the file with that entry's items and text. The named
files are in `clipboard-content` beside it. A name is the SHA-256 of the file's
bytes, a named file never changes, and a load checks the bytes against the
name.

History keeps the date of every removal, so an old copy from another device
cannot return. Those dates grow without limit. The index holds up to 500 of
them. Beyond that, all of them move to a named file of their own.

The new files get the history file's permissions and take the folder's file
protection and backup setting, as the history file does.

## Saving

1. Write each new content file under a temporary name, flush it, rename it,
   then flush the folder.
2. Write the new index under a temporary name and flush it.
3. Rename it over `clipboard.json`. This commits the save. Flush that folder.
4. Remove files that neither this index nor a set-aside history names.

A flush is `F_BARRIERFSYNC`. It keeps later writes behind earlier ones in the
drive, so after a power failure the index never names content that was lost.
It does not promise that the last save survived: the history can be the one
from before it. `F_FULLFSYNC` would promise that at a much higher cost for each
copy.

A crash or a full disk before step 3 leaves the old history. After step 3 the
new one stands, and the next launch finishes step 4, including app-owned files
the save dropped. The store also compares the index with what it wrote for: if
an older build replaced the file meanwhile, the save fails and can be retried.

A missing or damaged content file makes the whole history unreadable. A part of
it must never pass for all of it, because sync and the next save would treat it
as complete.

## Writers

Only the Mac app and the iOS app write history. The command-line tool asks the
running app. Two copies of the Mac app can run at once, so a Mac save holds a
file lock from its read to its last removal. This also stops one copy from
undoing the other's change, which the single file allowed. iOS history is in the
App Group, where a file lock can end the app
([ADR 0031](0031-keep-ios-locks-out-of-the-app-group.md)), and one app process
writes it, so there the lock is in memory.

A load takes no lock. It starts over if the index changes while it reads, and
waits for the writers after two such tries.

The store keeps the last history it read or wrote, and uses it while the index
and every file it names have the same version on disk. The version includes the
change time, so a file repaired in place is read again. The apps already hold the
same history, and the two share its bytes.

## Conversion

The first change after an update converts the history. A load alone writes
nothing. The save above does the work, with one more step before the rename: it
reads the new history back from disk and compares it with the one it is
replacing plus the change. A failed try leaves the old file in use, and the next
starts again after it clears the leftovers. A history this build can't read is
left alone, as before.

## Older builds

Builds from 0.5.0 beta 50 through 0.6.1 can't decode the index. They report that
history couldn't be loaded, keep new copies only until they quit, and leave the
files alone. Their sync stops before it saves or uploads anything. After an
update the history is back, without those copies.

The exception is when such a build sets history aside: on an account reset,
when synced history is deleted (beta 50), or when its next sync finds that
iCloud sync was started over (0.6.1). It copies `clipboard.json` to a
`clipboard-quarantine` file and writes an empty history in the old format. A
later update starts from that history. The set-aside copy is then an index, so
cleanup keeps every file that a set-aside history names, and removes nothing
while one can't be read. Set-aside copies made by this build are indexes too.

No copy of the old file is kept. It would hold everything the user had copied,
so it would have to go at the first delete, clear or trim. A full history trims
at nearly every new copy, so the copy would rarely last a day, and no older
build would find it. Privacy wins over going back.

## Rejected

- **An append-only log.** A deleted entry's content would stay in the log until
  a rewrite. A full history trims at every new copy, so each would rewrite the
  log.
- **SQLite.** It locks files, which the App Group rules out. Deleted content
  also stays in free pages and the write-ahead log unless both are scrubbed.
- **Waiting to save repeat copies.** It would write less often, but still the
  whole file each time, and a crash could lose the order.
