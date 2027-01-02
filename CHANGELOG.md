# Changelog

This file lists changes that matter to people who run or build Cairn. The server, the agent CLI and the Apple apps share one version number.

## Unreleased

- Coediting now waits for the open note to load changes that sync just installed. Before, it could treat the older text in the editor as a new edit and undo a change from another device.
- Formatted mode continues lists on Return, offers block commands when you type `/` and previews nearby images, tables and callouts. Indent and Outdent are available in Commands and the mobile toolbar settings.

- Theme, keyboard shortcuts and the mobile editing toolbar moved from Bookmarks and workspaces to **Settings** in Vault options (⌘, on Mac).
- The note menu now groups its less common actions under Insert, Go to and Manage note.
- Reading view shows links to other notes by their label and opens them. Choose between matching notes when a link is ambiguous. Standalone local image embeds display in place.
- Private sync shows status and errors first, with separate pages for schedules and revision history. Opening a nested note reveals it in the sidebar.
- Links and buttons use a deeper teal in light appearance. The mobile editing toolbar uses icons, and toolbar and tab buttons on iPhone and iPad are at least 44 points.
- To-dos (⌃⌘T) collects the checkboxes from all notes, or from the notes and folders you choose, in one list, grouped by note and heading. All vaults adds the other vaults you have opened on this device. Checking an item updates the note it came from.
- To-dos can have due dates. Cairn stores them in the note as `📅 2027-01-08`, the format used by the Obsidian Tasks plugin, and the to-do list can show what is overdue or due soon.
- Bookmarks and saved workspaces now follow notes renamed on another device through private sync.
- Tapping a checkbox indented with extra tabs now checks it instead of overwriting a tab.
- The Mac and iOS apps now use `com.spencermcguire.cairnnotes`. Save recovered drafts before switching builds, then reopen your vaults, pair each device and sign in again. See the [migration instructions](docs/private-sync.md#moving-from-the-comcairnnotesphasezero-builds).
- Cairn is now licensed under the Apache License 2.0.
- Draw together now shows other participants' finished strokes right away, before their save reaches the server, and picks up new commits as soon as a participant announces them instead of on a fixed poll.
- Saving in Draw together now usually takes 2 requests to the server instead of 5. A save that conflicts with another participant's, or a large drawing, takes more. The app records its own accepted commit instead of downloading it again, and it skips the check for newer commits when it already has the latest one. The server still rejects a save from an out-of-date drawing, and the app then retries with the newer version.
- Added a security policy. Follow the [security policy](SECURITY.md) to report vulnerabilities privately.
- Each window editing a drawing now keeps its own recovery draft. Saving or discarding in one window no longer deletes another window's unsaved strokes.
- The server now uses SQLite WAL mode, so a backup no longer blocks sync and health checks while it copies a large database. An existing database switches on the next start. Keep the database on a local disk, and copy a running server's database only with `admin backup create`.
- Backups from before a live note was compacted can now be pruned. Previously they were kept forever. A note compacted before this version keeps its older backups until it is compacted again.
- Requests to `/v1/account` with unknown or ended tokens no longer keep the server's database busy or make the web console answer 503.
- Losing the connection during an account token refresh no longer signs the device out or stops its linked shares from syncing.

## 0.1.0

Preview builds before the first tagged release. See the [roadmap](docs/roadmap.md) and the phase guides in `docs/` for what each phase added.
