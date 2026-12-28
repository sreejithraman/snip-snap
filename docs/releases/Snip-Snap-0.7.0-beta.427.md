# Snip Snap 0.7.0 Beta 427

## Mac

- Fetch new snips when the app opens or returns to the front
- Sync large snip libraries with iCloud much faster, especially on a new device.
- Keep `snipsnap` commands fast no matter how many you have run before.
- Use less CPU when syncing saved snips with iCloud, especially with a large library.
- Stop `snipsnap` commands with a clear error when they can't reach the command queue for 10 seconds, instead of hanging.
- 10WH (10x Win Hunt): Stop re-reading clipboard history on idle sync passes
- 10WH (10x Win Hunt): Stop two devices re-uploading the same clipboard files
- 10WH (10x Win Hunt): Stop downloading the whole clipboard at every launch
- 10WH (10x Win Hunt): Wait longer between clipboard uploads iCloud refuses
- 10WH (10x Win Hunt): Resume a partly failed clipboard upload
- 10WH (10x Win Hunt): Read the library once per sync plan
- 10WH (10x Win Hunt): Skip decoding synced snips that haven't changed
- Show new snips from your other devices as soon as they download.
- 10WH (10x Win Hunt): Load the snip library once per action
- 10WH (10x Win Hunt): Save only the snips a command changes
- 10WH (10x Win Hunt): Read the snip library without building SwiftData objects
- 10WH (10x Win Hunt): Skip reading the snip library when nothing changed
- 10WH (10x Win Hunt): Read iCloud's accepted records without SwiftData objects
- 10WH (10x Win Hunt): Stop rewriting the whole clipboard history on every copy
- Clean up unused attachment files with every Mac library change
- Give each device's iCloud sync one owner
- Keep a Mac snip's row in step when it moves in or out of Done
- Let Dev launches open the panel on another display without taking focus
- Show Mac snips and Clipboard entries as flat rows, like iOS

## iOS

- Fetch new snips when the app opens or returns to the front
- Sync large snip libraries with iCloud much faster, especially on a new device.
- Keep `snipsnap` commands fast no matter how many you have run before.
- Use less CPU when syncing saved snips with iCloud, especially with a large library.
- Stop `snipsnap` commands with a clear error when they can't reach the command queue for 10 seconds, instead of hanging.
- 10WH (10x Win Hunt): Stop re-reading clipboard history on idle sync passes
- 10WH (10x Win Hunt): Stop two devices re-uploading the same clipboard files
- 10WH (10x Win Hunt): Stop downloading the whole clipboard at every launch
- 10WH (10x Win Hunt): Wait longer between clipboard uploads iCloud refuses
- 10WH (10x Win Hunt): Resume a partly failed clipboard upload
- 10WH (10x Win Hunt): Read the library once per sync plan
- 10WH (10x Win Hunt): Skip decoding synced snips that haven't changed
- Show new snips from your other devices as soon as they download.
- 10WH (10x Win Hunt): Load the snip library once per action
- 10WH (10x Win Hunt): Save only the snips a command changes
- 10WH (10x Win Hunt): Read the snip library without building SwiftData objects
- 10WH (10x Win Hunt): Skip reading the snip library when nothing changed
- 10WH (10x Win Hunt): Read iCloud's accepted records without SwiftData objects
- 10WH (10x Win Hunt): Stop rewriting the whole clipboard history on every copy
- Clean up unused attachment files with every Mac library change
- Give each device's iCloud sync one owner
- Show Mac snips and Clipboard entries as flat rows, like iOS
