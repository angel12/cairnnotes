# Shared folders

Use backed-up copies for this beta. Each shared folder has its own owner, encryption keys, members and revision history. Each member is one device. Viewers can download the folder. Editors can publish, delete and restore files. Everyone joining can read the **full history** of that share.

## Provision an owner

Use the current server and apps. Start a new share in a new administrator directory for each folder. This keeps private sync history separate. On a trusted machine, run the following example for a Mac and its simulators. Use a reachable HTTPS address for physical devices.

```sh
admin="$HOME/.cairn-trips"
server=http://127.0.0.1:47392
python3 deploy/pair.py init my-mac --shared-folder --directory "$admin" --server "$server"
```

Store the printed owner code privately with an offline backup of `recovery.json`. It contains reusable owner credentials and the seed for every generation of keys. Never send it to a member or put it on the server. Use the app to create invitations.

For a disposable local instance, start the service in a separate terminal.

```sh
umask 077
mkdir -p "$HOME/.cairn-trips-server"
cargo run --locked -p cairn-server -- "$HOME/.cairn-trips-server/log.sqlite" "$HOME/.cairn-trips/grants.json"
```

For remote devices follow the [HTTPS deployment guide](private-sync.md#docker-compose-and-https). Transfer only the grants file to the host. A server can serve multiple shares. Combine each administrator directory’s grants array into a single array, keeping the unrelated grants. Replace that file atomically. Removing an owner grant disables the entire group.

## Invite a device

1. In Cairn, open a vault and create a dedicated subfolder such as Trips. Open **Private sync** from Vault options or the note menu. Choose **Add connection** if already paired. Paste the owner code and choose Trips. Inspect the server and share ID, preview the files and apply the first snapshot.
2. Open the connection again. Choose **Members and invitations**, enter a device label and pick Viewer or Editor. Create an invitation and use **Share invitation** to transfer it privately. The code can be claimed once within 24 hours. The first person to claim it gains access. Expired, unclaimed invitations are removed when the owner creates another invitation.
3. The recipient creates an empty subfolder, opens **Private sync**, pastes the invitation, selects the subfolder and chooses **Pair and preview**. Cairn saves the device credential in Keychain before claiming the invitation. If interrupted, retry **Preview changes** on the saved connection. If access is denied, disconnect and ask the owner to revoke the old entry and issue a new invitation. Verify the server and intended folder before pairing. Review the downloaded changes before applying them.
4. Repeat with other folders using **Add connection**. Sibling folders may use different servers. Cairn rejects duplicate shares and overlapping folders, including a whole-vault connection covering a shared folder. Disconnecting removes only the selected connection from Keychain. It leaves local files and server access intact. A disconnected member needs a new invitation to rejoin. Ask the owner to revoke the old device entry.

The owner can refresh the roster, change a role or revoke a device. Revocation also rotates the key for future changes. Remaining devices retrieve new keys automatically on their next preview. Requests already authorized can finish. Revocation cannot remove existing copies, earlier keys or local edits. A viewer with local edits can move them outside the shared folder and restore the synced contents, or ask for editor access.

## Live changes

Enable **Live sync while open** separately on each device and connection after reviewing the first sync. Cairn polls membership and the remote log head every five seconds while the vault is active. Saved local changes and new files in the selected folder can be published automatically, including attachments. Other windows reload after a sync installs files, once any unsaved edits are resolved. Refresh the vault after external edits. There is no continuous background service or simultaneous keystroke editing.

Live sync waits for five seconds after typing and pauses for unsaved edits, unresolved drafts and open sheets. First sync, conflicting edits, deletions, moves, interrupted installs and flagged embeds require manual review. Look in Vault options for status and open **Private sync** to inspect a folder. Cairn rechecks folders awaiting review about once a minute. If a shared folder moves or is replaced, verify the local files and reconnect the correct folder. When offline, files remain editable. New previews check the current role before writing. A device that lost access can still export its local files.

## Protocol and recovery limits

- The server stores device labels, roles, hashed bearer tokens, invitation expiry, encrypted key bundles, opaque operations and timing. Folder paths are selected locally. The server cannot verify which local files an editor chooses to publish.
- Each invite carries a redemption secret and an independent wrapping key. The app registers the hash of a fresh device token on redemption. The server consumes the ticket in a SQLite transaction. Only the owner grant can issue invitations, change roles or rotate keys.
- The owner derives separate generation and member keys with HKDF-SHA256. Each member receives an AES-GCM encrypted bundle bound to the share ID, member ID and generation. Revocation replaces all remaining bundles and advances the generation in the same transaction. Stale writes must retry. Folder-share requests to `ops` and `next` must send `X-Cairn-Scope: folder` and `X-Cairn-Epoch` set to the current generation from `GET /v1/shares/{share}/members`. A missing or stale epoch returns 412 with a JSON body `{"error":"stale_epoch","epoch":N}`; the client should refresh membership, retrieve its new key bundle and retry with that epoch. Owner changes carry the roster `version` and return 412 when another change landed first. The service reserves rotation capacity within its request limit and 1,024-generation bound. Start a fresh share when capacity is reached.
- Back up the stopped database and grants together. **Restoring an older database can restore revoked access and used invitations.** Keep a restored server isolated. For shared recovery, use a trusted owner copy to recover files, provision a fresh group and invite current members again before reopening access. Keep independent backups. The protocol has not had an independent security audit.
- Run `scripts/check.sh` for the server and Swift integration suite. Run `scripts/roundtrip.sh <simulator-UDID>` for the app-hosted Keychain, live update, sync and restore tests.
