# Phase 7 · Seamless sync

Use updated clients and a matching server on backed-up copies. The sync protocol is experimental. Cairn uses its own encrypted protocol and credentials. VaultMesh is a feature reference.

## Set up a vault

1. Follow [private sync](private-sync.md) to pair two local copies of an entire vault, or [shared folders](shared-folders.md) to invite other people. Each device needs its own credential. You can [scan or import a QR code](qr-pairing.md).
2. Preview and apply a first snapshot on each device. In **Private sync**, choose the connection and enable **Automatic sync**. This publishes new files and attachments in the selected scope. Hidden settings stay local.
3. Pick a check interval of 5, 15, 30, 60 or 300 seconds. This device setting applies to all automatic connections. The editor footer shows sync activity, and Vault options reports the last result. Progress measures checking and applying each connection, not bytes transferred.
4. **Background sync** is optional. On Mac it keeps checking open vaults while Cairn is inactive. On iPhone and iPad, Cairn requests a background refresh no earlier than 15 minutes later. iOS decides whether and when it runs. Access requires an available file provider, readable bookmark and unlocked Keychain. Open sync settings for each previously paired vault to register background access. Use **Refresh background access** after permission changes. A closed Mac app or force-quit mobile app cannot promise updates.

You can keep typing during automatic uploads, downloads and indexing. Automatic installation waits for local drafts to clear and five seconds of quiet after typing. When an incoming update changes the open Markdown note, Cairn updates the text in place and adjusts the selection. Clean remote moves and deletions apply automatically, up to a limit: a pass that would move more than ten files, or more than one in ten of the files in the connection (always allowing one), to Trash waits for review instead. Moves to a new path do not count. Cairn records local moves and Trash actions within the connection so they can propagate safely. A Trash record only counts while the note is still in Cairn’s Trash and has not reappeared at its old path, so a note restored from Trash and later lost another way needs review. Records expire once a sync advances past them. Removed files remain in the receiving vault’s Trash. Initial baselines, ambiguous moves, conflicts, unexpected missing files, interrupted installs and suspect embeds require review. An upload interrupted before the server committed it (an app switch or a dropped network) is simply retried on the next check; an upload whose reply was lost after the server committed it finishes automatically when the files still match what was published, and otherwise asks for review. Files whose names contain `\ : < > | ? *` or a line break cannot sync. They stay untouched on this device, the rest of the connection keeps syncing, and the sync status names them until they are renamed. If a coediting history in a snapshot does not match its file, that note is merged as ordinary text, its history is dropped and the sync asks for review naming the note. To propagate an external deletion, preview with the deletion toggle on. When two versions conflict at the same path, expand **Resolve conflicts**. Compare the Markdown previews or file sizes, then choose which version keeps the original path. The other version gets a recovered filename. Applying rechecks both the local files and the remote head.

## 7.1 · Work on one note together

Enable **Coedit open notes** on the connection on each device, for a private vault or a managed shared folder. This is separate consent to exchange unsaved text and cursor positions with other connected devices. Choose a cursor name, or use the default editor label. Open the same synced Markdown note on both devices. A new note must first reach a shared snapshot. The active editor displays peer names, carets and highlighted selections. Viewer credentials receive edits and cannot broadcast. Editing a viewer's local copy pauses coediting until it is reconciled.

Cairn uses WebSockets to announce changes, reconnects automatically and falls back to HTTP polling about every 350 ms if needed. Allow WebSocket upgrades through the reverse proxy. Relative positions track Unicode text through edits. The app defers remote updates during marked input. A remote edit that would invalidate undo ranges clears undo history. Cursor names are self-reported. Presence refreshes every three seconds and expires after ten. The server sees timing, room IDs and sizes. It holds encrypted presence in memory and encrypted edits in SQLite.

For Markdown up to 512 KiB, coediting clients can carry Yrs document history inside encrypted snapshots. This keeps the same room across unrelated vault changes and merges offline edits with a common history. A restore or key rotation starts a new room. Keep clients online through a completed file sync before restoring, revoking access or changing devices. Larger files and incompatible histories use ordinary file reconciliation. Closed notes and attachments continue to use file sync.

Update all coediting clients together. Every 128th live operation can replace the preceding log with a full encrypted checkpoint when a WebSocket writer’s document state fits within 760 KiB. The server trusts the editor to supply complete state. Older clients may need an upgrade to read compacted rooms. Larger states skip compaction. Live operations have a 1 MiB encoded limit.

## 7.2 · Manage devices

Use [Cairn account](identity.md) to sign in, link paired connections, list shares and revoke app sessions. Pairing still delivers encryption keys. Revoking a linked device stops ordinary sync access on its next request. Owner credentials remain active to prevent lockout. Transfer ownership or rotate credentials separately.

## 7.3 · Operate a server

Open **Monitoring** in the admin console to check request errors, quota usage and recent audit events. See [operations](operations.md) for health checks, Prometheus, quota configuration, load testing and a restore drill.

Enable the [web console](server-admin.md#web-console) for accounts, device access, shared-folder invitations, storage, backups and retention. The [local CLI](server-admin.md#local-cli) also handles purge and compaction. Use [checkpoint retention](snapshot-retention.md) to trim encrypted snapshot history. Take independent backups before changing retention or membership.

## Verification

Run `scripts/prepare.sh`, `scripts/check.sh` and `scripts/roundtrip.sh <simulator-UDID>`. The integration suite tests two simultaneous writers, a viewer, reconnect, cursor movement, permission changes and a fresh restore after pruning. Native tests cover caret placement, scroll and undo, QR image import, conflict choices and automatic whole-vault publication. On physical devices, check camera permission, background refresh delivery, provider access, battery consumption and network handoff before wider rollout.
