# Retention contract · client and server cooperation

The Phase 7 client and server implement checkpoint publication, verified prefix pruning, cursor tracking and live-room retirement. [Server administration](server-admin.md) covers policy and backups. [Checkpoint retention](snapshot-retention.md) covers the app workflow.

## Why the server cannot prune alone

The server stores opaque envelopes. It sees share and operation IDs, sequence numbers, sizes, times and the key generation prefix. It cannot tell a snapshot from a part, read a manifest or know which parts a snapshot references. Version 1 clients also assume an unbroken log:

- `PrivateSync.pullOne` requires `X-Cairn-Sequence == cursor + 1`, starting at 1 for the cursor `start`.
- `SyncArchive.refresh` requires each snapshot's `parent` to equal the previous snapshot, starting from `nil`.
- Parts are deduplicated by content hash. A new snapshot can reference a part uploaded at any earlier sequence, so the oldest operations can still hold chunks of the current vault.
- A stored cursor names an operation ID. If that operation disappears, the server answers 409 and the client stops with `historyChanged`.

Deleting any `ops` row would break fresh pairing, existing cursors or the current snapshot. Live rooms have the same problem in another form. A room ID is an HMAC of the snapshot UUID, file ID and current folder key. The server cannot tell whether a dormant room's edits reached a later snapshot.

## 1 · Capability advertisement

- A client that follows this contract sends `X-Cairn-Retention: 1` on snapshot and live-room requests.
- Authorized snapshot and live-room responses carry `X-Cairn-Retention: 1`.
- For each credential (the SHA-256 of the bearer token), the server records first and last use and the last time it advertised the capability. It also records the highest sequence the credential confirmed with `GET next/{cursor}`, which is the cursor's own sequence. While a credential is still downloading, the server writes that cursor only every 256 operations (or when `last_seen` is a minute old); it always writes it when the credential reaches the end of the log. A lagging cursor only delays pruning. `cairn-server admin access list` shows these values.

Snapshot pruning stays blocked while any of the following holds:

- A credential has not advertised the capability within the policy window.
- A credential's confirmed cursor is below the checkpoint snapshot.
- An invitation is unexpired and unclaimed, because the recipient's app version is unknown.

The administrator can unblock a share only by updating or revoking those devices.

## 2 · Checkpoint snapshots (snapshot history)

A checkpoint is an ordinary snapshot whose manifest and parts are all uploaded at or after a boundary operation *B*.

Writer rules:

1. Let *B* be the first part uploaded for the checkpoint. Upload every part of every file and of the manifest again, even when `parts[hash]` already exists. Readers map each hash to its newest sequence.
2. Publish the snapshot *S* conditionally with `X-Cairn-Expected` as today. Also send `X-Cairn-Checkpoint: <B op id>` and `X-Cairn-Retention: 1`. `parent` stays the previous snapshot ID. The encrypted `SyncVersion` gains `"checkpoint": {"base": "<B op id>"}`, which older decoders ignore.
3. The server records the checkpoint in the same transaction as *S*, only if *B* is an earlier operation of the share. It answers 409 otherwise and 400 without `X-Cairn-Expected`. A replay of *S* returns the original sequence and never changes the recorded boundary.
4. If another writer appends anything first (412), discard the attempt and start over with a new *B*. The segment from *B* to *S* contains no other snapshot.
5. After a share has a checkpoint, never reference a part whose sequence is below the newest checkpoint's *B*. Re-upload it instead. A device that still has older revisions can restore one by publishing a new snapshot and re-uploading any parts that predate the boundary. To enforce it, the server answers **426** to any snapshot-log append without `X-Cairn-Retention: 1` once the share has a checkpoint. **Update every device of a share before any device creates a checkpoint.** A version 1 device keeps reading but can no longer publish.

Reader rules:

1. When `GET next/start` returns an operation with sequence above 1, the server adds `X-Cairn-Base: <seq>`. The share has been pruned. Sequences are never renumbered.
2. After a pruned start, the first snapshot must be a checkpoint whose authenticated `base` equals the first operation ID received. Its `parent` is treated as an unverifiable, pruned predecessor. Any other first snapshot is `historyChanged`.
3. A cursor that was pruned returns 409, the same as an unknown cursor. The client keeps its local files and envelopes and must reconnect from the checkpoint into a review, like a new device.

Pruning (`cairn-server admin retention`) checks all of the following in one transaction, after taking a verified backup:

- A registered checkpoint is at least `snapshot_history.keep_days` old. The newest one that qualifies is used.
- Every grant and claimed member device of the share advertised the capability within `snapshot_history.capability_window_days`.
- Each of those devices has a confirmed cursor at or above the checkpoint snapshot's sequence.
- No unexpired invitation is pending.
- The operations to delete are identical in the backup.

Only operations below *B* and their timing rows are deleted. Checkpoints whose base was removed are deleted with them.

A malicious editor can already publish an empty snapshot. A checkpoint adds nothing beyond hiding older history from new devices. Devices keep their local envelope copies.

## 3 · Retiring live rooms

A dormant room may hold the only copy of an edit, and only a key holder can tell whether the room's text reached a snapshot.

`POST /v1/shares/{share}/live/{room}/retire` with `{"head": N, "snapshot": "<S op id>"}`:

- requires editor access (and the folder scope and current epoch headers for shared folders);
- returns 412 if `N` is not the room's current head, 409 if *S* is not in the share's log, 400 for malformed input and 410 for a pruned room;
- returns 204 on success. A replay keeps the original retirement time.

Client rules:

1. Retire only after installing a snapshot *S* whose file text equals the room's confirmed text at head *N*, as determined by comparing decrypted bytes.
2. Never retire a room with local unconfirmed edits. Publish them first.
3. Before revocation, let open edits reach a snapshot if circumstances allow. Revocation does not wait for active editors. Rooms written under an earlier generation become unreachable after rotation, because the room ID changes and the server rejects the stale `X-Cairn-Epoch`.

Server behavior:

- Any append after retirement voids it, in the same transaction as the append.
- A retired room becomes eligible after `retired_live_rooms.after_days` if its head still equals the retired head.
- Pruning leaves a tombstone. `GET`, `PUT` and `retire` on that room then return **410 Gone** instead of an empty room. Version 1 clients surface 410 as an HTTP error and keep their local `live-*` cache.

## 4 · Compatibility

- Shares used only by version 1 clients are never pruned. `admin retention plan` reports them as blocked and gives the reason.
- Tracking tables and triggers are additive. An older server binary still runs against a migrated database, but it ignores tombstones and checkpoints. Do not downgrade after pruning.
- Changing this contract requires updating `server/src/retention.rs`, `server/src/retire.rs`, `tests/admin_retention.py` and this file together.
