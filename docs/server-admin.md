# Server administration · Phase 7

## Web console

The sync server embeds a web console at **/app/**. It is off by default. It works with Cairn accounts and device grants. A VaultMesh login or database cannot be used here.

### Enable it

Use an existing server database and grants file. For a first local test, run the following from the checkout in a private terminal. This creates an empty, temporary server with a writable grants directory. Keep the printed setup key private.

```sh
demo=$(mktemp -d)
umask 077
printf '[]\n' > "$demo/grants.json"
key=$(openssl rand -hex 32)
printf 'Setup key %s\n' "$key"
CAIRN_WEB_ORIGIN=http://127.0.0.1:47392 CAIRN_WEB_BOOTSTRAP="$key" \
  cargo run --locked -p cairn-server -- "$demo/log.sqlite" "$demo/grants.json"
```

Open <http://127.0.0.1:47392/app/>. Enter the setup key, display name, email and a password of at least 5 characters. The first account is an administrator. Remove the bootstrap variable from the service environment after setup and restart with the same database. The server ignores further setup attempts once any account exists. Keep a second administrator available for password recovery.

For an existing deployment, use its normal start command and set these variables on the sync service.

| Variable | Purpose |
| --- | --- |
| `CAIRN_WEB_ORIGIN` | Exact browser origin, e.g. `https://notes.example.org`. Omit a path, trailing slash and default port. HTTP is limited to `127.0.0.1` for local use. |
| `CAIRN_WEB_BOOTSTRAP` | Initial setup key, 32 random bytes encoded as 64 lowercase hex characters. Generate with `openssl rand -hex 32`. |
| `CAIRN_TRUSTED_PROXIES` | Optional comma-separated addresses or CIDR ranges of reverse proxies whose `X-Forwarded-For` header names the client for sign-in limits, or `none`. Defaults to loopback and private networks, which covers the bundled Caddy service. A forwarding header from any other peer is ignored. If clients on a private network reach the server directly, list only your proxy. |
| `CAIRN_WEB_BACKUPS` | Directory for console backups. Defaults to the database path with extension `.backups`, e.g. `$HOME/.cairn-server/log.backups`. The supplied Compose file sets `/backups`, a separate volume. Keep it private, outside any served directory and preferably on another disk. |
| `CAIRN_WEB_BACKUP_KEEP` | How many of the newest console backups to keep, default 14. `0` never prunes. See [Pruning backups](#pruning-backups). |

The supplied Compose file passes through the origin and setup key. Set them alongside `CAIRN_HOST` and run `docker compose -f deploy/compose.yaml up -d --build`. Caddy forwards both `/app/` and `/v1/`. Use a dedicated HTTPS origin you control. Keep the internal HTTP port private. Restrict `/app/*` at the reverse proxy to trusted networks when appropriate. Avoid logging request bodies, cookies and authorization headers. Only use pairing codes on a server whose operator and delivered JavaScript you trust.

**Grant writes** require permission to create and rename files in the grants directory and preserve their ownership. Compose mounts `./config:/run/cairn:ro` by default. For web folder creation and private grant revocation, use a dedicated directory containing only server grants and their backups, owned along with the grants file by the service user (UID 10001). Change that mount to `./config:/run/cairn:rw` and recreate the service. Never place recovery material in it. Keep the default read-only mount if you manage grants offline. Other web features work with read-only grants.

### Manage access

To pair a new device with a private vault, open **Shares**, select the vault, and choose **Pair another device**. Enter an existing administrator-issued editor pairing code for that vault and choose **Generate pairing code**. Scan the QR in Cairn’s **Private sync** screen or copy the text code. The browser generates a new device token and keeps the vault key local. The code is registered as unused. It must be used within 24 hours: the first request from the new device makes the pairing permanent, and an unused code then stops working and is deleted. Unused codes are listed with their expiry. Use **Revoke** on a paired device to remove it individually, including an unused code. Revoking the issuing grant deletes all its paired devices. They do not come back if the same grant is restored later, for example by an older `pair.py export`. Pair them again instead. Creating, first use and removal of a pairing are recorded in the audit log as `pairing.create`, `pairing.claim` and `pairing.remove`.

- **Users** lets administrators create accounts, edit email and display names, grant administrator rights, reset passwords, block, unblock and delete. Give the initial password to the user privately. They can change it after signing in, which asks for their current password. An administrator resetting someone else's password does not need it. There is no public registration or outbound email. You cannot block, delete or demote yourself.
- **Sign-ins** lists native app sessions. Revoke a device to stop its linked non-owner credentials. See [account identity](identity.md) for owner exceptions and sign-out behavior.
- **Monitoring** shows HTTP errors, share usage, quotas and recent audit events to administrators. See [operations](operations.md) for Prometheus access, quotas and restore drills.
- **Shares → Link device** accepts an existing pairing code. It sends the bearer token to this server to prove possession. A user can link an unassigned credential to their own account. An administrator can also assign or reassign a credential by its hash on the share page. This records which account controls access. It does not deliver keys to the account.
- **Blocking** denies web access and subsequent requests with linked device credentials. Unlinked credentials still work. Deleting an account [transfers its linked folders](#automatic-ownership-transfer) and leaves its other linked credentials blocked. Reassigning a blocked device reactivates that same secret for anyone holding it. To permanently revoke a folder member, use owner controls. Changing a web password invalidates web sessions but leaves device credentials intact. Disabling the console leaves existing device restrictions in force.
- **New share** creates a managed folder. Save the owner code immediately in a secure location. It is the only copy issued. Paste it into Cairn or use it under **Owner controls**. Create private whole-vault grants with the [offline pairing tool](private-sync.md). Preserve web-created grants when merging an offline export: run `pair.py` with `--grants` pointing at a copy of the server's current file, which keeps grants it did not issue and does not re-add revoked ones. Replacing the whole file with a fresh export can remove web-created shares or re-enable revoked private grants.
- **Owner controls** requires the matching owner code. Owners can invite viewers or editors, change roles and remove devices. The browser derives and wraps keys locally. Removal rotates the folder key for future changes. Lock the controls when finished. A recipient can redeem a code directly in Cairn or open the private invitation link, sign in, accept, then paste the resulting device code into Cairn. Invitations work once and last 1–720 hours, default 24. Never publish a link or paste it into a public tracker. A URL fragment can be read by browser extensions or retained by other apps.
- **Backups** creates and verifies copies on the server. Include the manifest and grants when moving backups off-site. Protect them like the live database. They contain password hashes, account details, share names and device links. **Retention** previews one cleanup, including blocked items. Approving a plan verifies a new backup before removing the reviewed data. Use the CLI for purge and compaction, and the recovery procedure below for restore.

Sessions expire after eight hours or a server restart. Each account keeps its 10 newest web sessions; signing in again ends the oldest. Password, profile, role and block changes end the account's web sessions at once.

Failed sign-ins, setup attempts and wrong current passwords count against three limits, each answered with HTTP 429: 10 per minute from one client address (IPv6 clients share a /64), 10 per 15 minutes against one email address, and 300 per minute across the instance. An address that signed in to an account in the last 30 days, since the last restart, has its own limit of 10 per 15 minutes for that account, so guessing from elsewhere cannot lock out its regular users. Changing the account's password ends that allowance. After a restart, or from an address the account has not used, a correct password is refused while the account's limit is exhausted. Unknown and known email addresses get the same responses and take the same time. Console actions run one at a time. A busy console can return 503 during a backup. Refresh after a conflicting change. Blocking access cannot remove earlier local copies. Share names and linked display names are visible to other members of that folder. Use neutral names if they are sensitive.

### Automatic ownership transfer

Deleting an account transfers its linked managed folders to the administrator who confirms deletion. Blocking or changing roles leaves completed ownership unchanged. A transfer still waiting for its recipient's new owner code can only be completed by that recipient while they remain an active administrator. Demoting or blocking them parks it. Restoring their role, or deleting their account, which passes the folders on to the deleting administrator, releases it. Only owner grants linked to the account participate. Private vaults and ordinary member devices have no transferable owner grant. A share that has already lost its server grant is outside this process.

1. **Prepare a successor.** Have another trusted administrator sign in on a browser profile they will keep. Each administrator browser generates a non-exportable RSA-OAEP private key in IndexedDB and registers its public key. There is space for 12 profiles per administrator. Avoid private browsing for recovery.
2. **Prepare existing folders.** After the successor has signed in, open **Shares → Owner controls** with the current owner pairing code. Linking an owner code and creating a new folder also prepare recovery. The browser encrypts the folder key separately for each enrolled, active administrator browser. Repeat this step after adding administrators or changing browser profiles. Always keep the owner code offline.
3. **Review the deletion.** Under **Users**, select the departing account and choose **Delete**. The confirmation lists its linked folders and whether this browser has a recovery copy for each. If a folder requires a saved code, locate it before deleting or cancel and prepare recovery first. The server cannot recreate a missing encryption key.
4. **Save the replacement codes.** After confirmation, each available encrypted copy is opened in the deleting administrator's browser. Use **Get owner code** for each folder, save it privately, and connect in Cairn. If the session was interrupted, reopen the folder from **Shares**. **Recover owner code** can use the previous or original owner code locally when this browser lacks a usable recovery copy. The former bearer remains disabled.

Account deletion, ownership reassignment, revocation of the old owner credential and cancellation of outstanding invitations happen in one SQLite transaction. Members who already joined keep their existing access, subject to their own account restrictions. Review the member roster and issue fresh invitations as needed. The transfer changes the owner credential and preserves the folder's encryption history. It cannot erase keys or files already held by a former owner. If the root key itself is compromised, move the data to a fresh share with a new root key.

The server releases a recovery copy through the console only to the successor account for its registered browser. Deleting or demoting an administrator removes that account's registrations and encrypted copies from the live database. Clearing browser storage loses the local private key. Treat database backups and administrator browsers as sensitive, and use a trusted server and a dedicated origin.

The original grant remains in the grants file. SQLite records its replacement, so transfers also work on a read-only grants mount and remain effective with the web UI disabled. Removing the original grant disables the entire folder. After transfer, `admin access list` reports the effective owner hash. The emergency CLI grant removal command still takes the original hash from the grants file. Restore the database and grants together. Running an older server or restoring an older database can restore a former owner's access.

### Verification

`scripts/private-sync.sh` includes the HTTP integration tests in `tests/admin_web.py`. For the browser and Swift interoperability test, first run that script on macOS, then run `node tests/admin_browser.cjs` with `playwright-core` available to Node and its matching Chromium installed. The test starts a disposable loopback service and exercises web setup, role changes, invitation redemption on both clients, key rotation, backup verification, cleanup preview, automatic ownership transfer and legacy key recovery.

## Local CLI

`cairn-server admin` is a local command-line tool for one Cairn server's database and grants. It reports storage per share, reviews and revokes access, takes verified backups and applies retention. The CLI runs locally with filesystem access and works with the console disabled. Run it as the service user (UID 10001 in Compose), or as root, on the server host.

Destructive commands are dry runs unless you pass `--apply` or a reviewed plan digest. Every removal first creates a backup, verifies it, checks that each item to be removed is identical in that backup, then deletes in one SQLite transaction. If any check fails, nothing is removed.

## Running it

Native:

```sh
cairn-server admin stats --db "$HOME/.cairn-server/log.sqlite" --grants "$HOME/.cairn-admin/grants.json"
# from a checkout
cargo run --locked -p cairn-server -- admin --help
```

Docker Compose (`deploy/compose.yaml`):

```sh
docker compose -f deploy/compose.yaml exec cairn \
  cairn-server admin stats --db /data/log.sqlite --grants /run/cairn/grants.json
```

The server keeps running during admin commands. Requests wait up to 5 seconds for an admin transaction, and admin commands wait up to 30 seconds for the server. `compact` is the exception: it blocks writes while it runs, so run it in a quiet period or with the server stopped.

Admin commands never create a database. A wrong `--db` path is an error. They apply the same additive schema migration as server startup (see [Upgrading](#upgrading)).

## Commands

| Command | Effect |
| --- | --- |
| `stats [--json]` | Per share: kind (private, folder or **UNGRANTED**), grants, members, invitations, key generation, snapshot-log operations and bytes, live rooms and bytes, retired rooms, rooms from an earlier key generation, checkpoints and last activity. Also reports file, journal and free-page sizes. |
| `access list [--share ID] [--json]` | Every grant, owner, member device and invitation, with last use, highest confirmed cursor and whether the device advertised the [retention contract](retention-contract.md). |
| `access revoke --grants F [--db F] --share ID --token-hash PREFIX [--apply]` | Emergency removal of one grant from `grants.json`, or of one paired device with `--db`. |
| `backup create --db F [--grants F] --out DIR` | Consistent copy taken while the server runs, verified before it returns. |
| `backup verify FILE` | Re-checks a backup against its manifest. |
| `backup prune --dir DIR [--keep N] [--apply]` | Removes old backups that the newest verified backup makes redundant. Keeps pinned backups. |
| `retention policy` | Prints the default policy as JSON. |
| `retention plan [--policy F] [--json]` | Shows what the policy would remove and what is blocked, with reasons. Changes nothing. |
| `retention apply [--policy F] --plan DIGEST --backup-dir DIR` | Removes exactly the reviewed plan. |
| `purge-share --share ID [--confirm ID --backup-dir DIR --apply] [--min-idle-days N]` | Removes every row of a share that no grant names. |
| `compact --db F` | Runs `VACUUM` to return free pages to the filesystem. |

All commands except `retention policy`, `backup verify`, `backup prune` and `compact` also take `--grants`. `access revoke` needs only `--grants`, plus `--db` for paired devices.

### Access

Private grants are issued with `deploy/pair.py` on the administrator machine. Owners can manage folder members in Cairn or the console. `access revoke` covers the case where you must cut off a lost device from the server immediately:

- It needs at least 8 leading hex digits of the token hash shown by `access list`, and it refuses ambiguous matches.
- It refuses a shared folder's owner grant unless you pass `--allow-owner-lockout`, because that locks out every member.
- It writes the new file atomically with the old file's owner and mode, validates it exactly as the server does, and keeps the previous file as `grants.json.<time>.bak`. The five newest of these copies are kept (console share creation rewrites the file too); older ones are deleted. A failed or abandoned rewrite leaves no `.bak` or temporary file behind.
- The server applies the change on the next request.
- With `--db`, the prefix may also select a device paired with **Pair another device**, which is then deleted from the database without touching `grants.json`. Revoking a grant with `--db` also deletes the devices it paired. Without `--db`, the server deletes them on its next request.

Afterwards also run `python3 deploy/pair.py revoke <device>` on the administrator machine. `pair.py` does not add back a device whose grant is missing from the grants file it updates, but an export without an existing grants file regenerates every device in `recovery.json`, including this one, until you record the revocation. In Compose the grants directory is read-only inside the container, so run `revoke` on the host against `deploy/config/grants.json`, using `sudo` so the file keeps UID 10001.

Member devices of a shared folder cannot be revoked server-side. Revocation must rotate the folder key, and only the owner's app holds it. Use **Members → Revoke** in the app. `access list` shows each member's last use, to help find unused devices.

### Backups

`backup create` uses SQLite `VACUUM INTO`, which copies a single read transaction. The copy is therefore consistent even while clients write. The server keeps its database in SQLite WAL mode, so clients can keep syncing while a backup runs. WAL needs a local filesystem. On a network share that cannot support it, the server logs a warning and a backup delays writes. The command then:

- runs `PRAGMA integrity_check` on the copy;
- records a SHA-256 chain over every stored operation and live-room operation;
- checks that the live database still holds exactly that prefix of every share and room, or a later checkpoint that replaced a room's operations;
- copies the validated grants file.

It writes `cairn-<UTC time>.sqlite`, `….sqlite.json` (the manifest) and `….grants.json`. Files are created with mode 0600 in a directory with mode 0700. Existing files are never overwritten. If any step fails, the files of that attempt are removed again.

`backup verify FILE` re-checks the file digests, integrity and contents against the manifest. Backups contain ciphertext, share and device hashes and wrapped member key bundles. They do not contain folder keys or tokens. Protect them like the database.

Keep backups off the database's disk, and copies off the server. The supplied Compose file mounts a separate `backups` volume at `/backups` for console backups; replace it with a bind mount on another disk (owned by UID 10001, mode 0700) so one failed disk cannot take both. Use `--out /backups` and `--backup-dir /backups` for CLI backups in Compose. To copy backups off the server, run `mkdir -p cairn-backups && docker compose -f deploy/compose.yaml cp cairn:/backups/. ./cairn-backups` on the host and move that directory to protected storage. See [operations](operations.md#backups-in-docker-compose) for a scheduled job.

An existing Compose deployment kept console backups in `/data/log.backups` on the database volume. The console no longer lists or prunes that directory. Move those files once with `docker compose -f deploy/compose.yaml exec cairn sh -c 'mv /data/log.backups/* /backups/'`, or copy them off the server before removing them.

#### Pruning backups

After each console backup the server prunes the backup directory, keeping the newest `CAIRN_WEB_BACKUP_KEEP` backups (default 14; `0` turns pruning off). For CLI backups run `backup prune`, a dry run unless you pass `--apply`:

```sh
cairn-server admin backup prune --dir /backups --keep 14
```

An older backup is removed only if the newest backup, verified first, still holds every snapshot-log and live-room operation the older one recorded. When an editor compacts a live room, its checkpoint replaces the earlier operations and counts as holding them. A room compacted before the server recorded checkpoints keeps its older backups until it is compacted again. Accounts, memberships and invitations are not compared, so an account or invitation deleted since then is gone once its last backup is pruned; copy a backup off the server first if you may need one back. Nothing is removed if the newest backup fails verification. Two kinds of backup are always kept:

- **Pinned backups.** `retention apply` and `purge-share` pin the backup they take with a `….sqlite.pin` file, because it may be the only copy of what they delete.
- **Backups holding data the newest backup lacks**, for example history removed by retention before pinning existed, or data removed by hand.

Delete a pinned backup yourself, with its `.json`, `.grants.json` and `.pin` files, once you no longer need to recover what that removal deleted. A database copy without a manifest is a leftover of an interrupted backup; pruning removes it after a day. Other files in the directory are never touched.

### Retention

The policy is JSON. A missing key uses its default, and `null` disables a category. Unknown keys are rejected.

```json
{
  "expired_invitations": { "after_days": 7 },
  "retired_live_rooms": { "after_days": 30 },
  "unreachable_live_rooms": null,
  "snapshot_history": { "keep_days": 90, "capability_window_days": 30 }
}
```

| Category | Removed when | Why it is safe | Floor |
| --- | --- | --- | --- |
| `expired_invitations` | An invitation expired unclaimed more than `after_days` ago | Expired tickets can no longer be claimed, so their holders never got the folder key. The roster version advances so owner apps refresh. | 0 days |
| `retired_live_rooms` | An editor [retired](retention-contract.md#3--retiring-live-rooms) the room after publishing its text, at least `after_days` ago, with no edit since | The key holder confirmed a snapshot holds the text, and any later edit voids the retirement. A tombstone makes later requests fail with 410 instead of showing an empty room. | 7 days |
| `unreachable_live_rooms` | **Off by default.** The room was written under an earlier key generation and last edited more than `after_days` ago | No client can open it after key rotation, but it **may hold edits never published to a snapshot**. Enable it only if losing them is acceptable, and keep the backup. Rooms that predate tracking are never eligible. | 30 days |
| `snapshot_history` | All conditions in the [retention contract](retention-contract.md#2--checkpoint-snapshots-snapshot-history) hold for a checkpoint at least `keep_days` old | Every device advertised the contract and has synced past the checkpoint, and writers no longer reference earlier parts. | 7 days |

Workflow:

```sh
cairn-server admin retention plan --db … --grants … --policy policy.json
# review every "remove" line and every "keep … blocked" reason, then:
cairn-server admin retention apply --db … --grants … --policy policy.json \
  --plan 3f9c0d1e2a4b5c6d --backup-dir /backups
```

The 16-digit digest commits to the policy and to a fingerprint of every row each item removes. `apply` recomputes the plan and refuses if anything changed since review, for example an edit that voided a retirement or a newly eligible item. Run `plan` again in that case. `apply` then takes and verifies a backup and recomputes the plan inside the write transaction. It checks each item's fingerprint against the backup before deleting.

### Never removed

The tool never removes:

- snapshot-log operations of any share that is not fully on the retention contract;
- the current snapshot chain or any part a device could still request;
- live rooms that are not retired, including dormant rooms, unless you enable `unreachable_live_rooms`;
- rooms whose key generation is unknown;
- claimed memberships, groups, grants and used paired devices (only `access revoke` and the console remove these);
- any share that a grant names (`purge-share` refuses it).

### Purging a share

`purge-share` is for data left behind after every grant of a share was removed. It shows UNGRANTED in `stats` and is unreachable by any client. It deletes the snapshot log, live rooms, tombstones, checkpoints, memberships, key-generation state and access records. It refuses while:

- any grant names the share;
- the share showed activity within `--min-idle-days` (default 30);
- `--confirm` does not repeat the share ID;
- `--backup-dir` is missing.

Without `--apply` it only reports, including why applying would be refused.

## Recovery

Every removal leaves a verified backup taken immediately before it. To recover:

1. Run `cairn-server admin backup verify <backup>.sqlite`.
2. Stop the server. In Compose, run `docker compose -f deploy/compose.yaml stop cairn`. The server finishes open requests and exits on SIGTERM.
3. Move the current database aside together with any `-journal`, `-wal` and `-shm` file beside it, for example `log.sqlite-journal`. **Do not** delete them, and do not leave them next to the restored file, where SQLite could apply a leftover journal to it. Copy the backup to the database path with the service user's ownership and mode 0600. Restore `…grants.json` too if grants were changed.
4. Pin every backup newer than the restored one by creating an empty `….sqlite.pin` file beside it. They can hold the only copy of live-room edits that the restore rolled back, and pruning cannot tell once those rooms are compacted again.
5. Start the server and run `admin stats`.

[Operations](operations.md#restore) gives the exact commands for Compose, where the database is `/data/log.sqlite` in the `data` volume.

Restoring a backup rolls the whole server back. It brings back revoked grants, used invitations and earlier key generations. It also drops everything written after the backup was taken. Clients that synced later detect the rollback (409 on their cursor). See [private sync](private-sync.md#backup-and-recovery) and [shared folders](shared-folders.md) for client-side recovery. To recover only one pruned room or share, start a second server on a copy of the backup, bound to loopback, with a grants file for a recovery device. Read the data with a client, then publish it again to the production share. Never run two writable copies of the same share for longer than the recovery.

Recovering an unreachable room's text needs the earlier folder key. Current apps keep earlier keys but do not open earlier-generation rooms. Such a recovery would need a dedicated tool, which does not exist yet.

## Upgrading

Server startup and admin commands add these tables. Existing tables only gain columns.

| Table | Contents |
| --- | --- |
| `op_times_v1` | Arrival time per snapshot-log operation, filled by a trigger |
| `live_rooms_v1` | First and last edit, key generation, retirement and latest compaction checkpoint per room |
| `live_tombstones_v1` | Rooms removed by retention |
| `console_users`, `console_devices`, `console_names` | Accounts, device assignments and share labels |
| `console_browsers`, `console_envelopes`, `console_owners` | Recovery public keys, encrypted folder keys and transferred owner grants |
| `access_v1` | Per-credential first and last use, retention capability and confirmed cursor |
| `checkpoints_v1` | Checkpoints registered by clients |

Data stored before the upgrade has no times. `stats` reports it as "predates tracking". Retention treats unknown times as ineligible, except that `purge-share` relies on the absence of grants.

An older binary still runs against an upgraded database, but it ignores tombstones and checkpoints. Do not downgrade after pruning. The existing `cairn-server DB GRANTS` invocation is unchanged.

## Limits

- The server cannot verify a client's claim that a checkpoint or retirement is complete. A malicious editor could already publish an empty snapshot, and the backup taken before each removal is the safeguard.
- `access_v1` tracks credentials by token digest. A device that never connects after the upgrade blocks snapshot pruning until it does or is revoked. This is intended.
- There is no automatic schedule. Run `retention plan` and `apply` deliberately, for example monthly, after checking `stats`.
- `compact` rewrites the whole file. It needs free space of up to twice the database size on the database's disk, and as much as the database size in SQLite's temporary directory.
- A pruned cursor answers 409, like an unknown cursor. The device must reconnect from the checkpoint into a review.
- The tool was tested on macOS. Linux behavior is the same apart from file ownership, which `access revoke` preserves.

## Tests

`python3 tests/admin_retention.py` (part of `scripts/private-sync.sh`) runs a real server and covers:

- migration of a database created before tracking;
- the retire endpoint;
- stats and access listing;
- plan digests and refusal of stale plans, including while the server runs;
- removal with tombstones and 410 responses, and backup contents and tamper detection;
- checkpoint pruning gated on capability and cursors;
- share purge guards;
- atomic grant revocation;
- `compact`.

`cargo test -p cairn-server` covers the triggers, cursor tracking, policy validation and digests.
