# Retaining encrypted snapshot history

A snapshot may use chunks uploaded in any earlier revision. Deleting old operations by age can destroy the latest copy. A **retention checkpoint** uploads all referenced chunks again and sets the earliest reusable chunk for subsequent writers. It temporarily requires space for an extra complete copy. Existing devices retain their own encrypted history.

1. Upgrade all devices and the server. Use one credential per device. Publish pending changes and wait for all writers to finish. Keep an independent vault backup. **Creating a checkpoint blocks older writers on this share.**
2. As the folder owner or private vault editor, preview a clean sync in **Private sync → Revision history** and choose **Create retention checkpoint**. Record the three IDs the app displays after verifying the uploaded snapshot. Only use IDs from your own verified checkpoint. The encrypted server cannot inspect the manifest for you.
3. Have every active device sync through the checkpoint. Resolve pending invitations and unused pairing codes. An unused code expires after 24 hours, or revoke it. Keep a checkpoint for at least the configured window before pruning. The default is 90 days. Devices must have reported support within the last 30 days. An offline credential blocks cleanup until it reconnects or is revoked.
4. Run a dry run on the host. The [administration guide](server-admin.md) describes optional policy files. Check the share ID and checkpoint base against the verified app output, and review every other proposed deletion.

```sh
cairn-server admin retention plan --db log.sqlite --grants grants.json
```

5. To prune, supply the plan digest printed by the dry run and a protected backup directory. Use the same policy for both commands.

```sh
cairn-server admin retention apply --db log.sqlite --grants grants.json \
  --plan DIGEST --backup-dir backups
```

The tool verifies a fresh backup and rechecks the plan. Snapshot cleanup deletes the prefix before the chosen checkpoint. SQLite reuses freed pages. Verify a restore to an empty vault with a separate device credential. Existing clients use their stored cursor. A new client validates the encrypted checkpoint against the first returned operation. If a credential was shared or an old device backup has a missing cursor, preserve local files and reconnect in a separate vault before reconciliation.

Protect backups like the running database. Restoring one can restore revoked access. Keep the server isolated during recovery. Live rooms have separate retention rules. Review those carefully because a room can contain edits that never reached a snapshot.
