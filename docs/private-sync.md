# Phase 2 · Private sync alpha

Cairn syncs a whole vault or one folder between separate local copies. Local editing works offline. The first sync is manual. [Automatic sync](phase-7.md) is optional. A [headless viewer](headless.md) can poll for published snapshots. Start with disposable copies and independent backups. The protocol has not had an independent security review.

For other people, create a [dedicated shared folder](shared-folders.md) with separate credentials and history.

## Pair two devices

1. On an existing device with an administrator-issued whole-vault editor connection, open **Private sync → Pair another device → Generate pairing code**. Scan the QR code on the new device or privately share the text code. Each generated code grants a separate device read and write access and depends on the issuing grant remaining active. The app and server must both support device pairing. For initial setup or a read-only device, use the administrator commands below. Keep the recovery file offline. Anyone with a code has that device’s credentials and the share key.
2. Open a local vault. Save or discard edits and recovered drafts. Choose **Private sync** in Vault options or the note’s ☰ menu. Paste the code, verify the displayed server and share, then choose **Entire vault** or one folder. A folder becomes the root of the share. Avoid placing two sync services on the same files.
3. Select **Pair and preview**. Review the upload, local write, Trash and conflict lists. A preview reads encrypted history and saves credentials in Keychain. Only **Apply reviewed changes** followed by confirmation changes the vault or publishes a snapshot.
4. On the second device open an empty folder, use its own code, preview and apply. An already populated folder can produce recovered copies. Confirm the scope carefully. Matching names with different contents on first connection keep both versions.
5. After editing, save, open **Private sync**, preview and apply on the writer, then preview and apply on other devices. Recheck after another writer publishes. For subsequent changes, enable **Automatic sync** and choose a schedule.

The app uses the volume identifier, file number and creation time to recognize a vault renamed on the same filesystem. Providers lacking these identifiers use a container-relative or provider path. Moving across volumes, reinstalling or restoring onto a new device can require pairing again. Open the moved vault’s sync settings to refresh its registered scope before connecting another vault.

The app stores multiple non-overlapping folder connections per vault. A whole-vault connection must stand alone. **Disconnect device** removes the selected connection from Keychain and leaves files and encrypted history in place. Server access continues until the administrator revokes that token. Keep a separate backup of any unshared edits.

### Conflicts, deletion and restore

- A missing local file normally downloads again. To deliberately propagate a deletion, enable **Publish locally missing files as deletions** for that preview. Check each deletion before applying. Missing folders, unreadable entries, symlinks and detected cloud placeholders stop sync. A provider can still silently omit files.
- A unique unchanged file moved locally keeps its ID. Ambiguous moves and simultaneous edits can produce a recovered copy. Markdown uses a three-way word diff for disjoint edits up to 512 KiB. Concurrent changes to the same word, larger conflicting documents and binary conflicts preserve both versions. A concurrent delete and edit preserves the edit as a recovered file.
- Files removed during installation move into `.trash/Cairn` under the selected scope. Hidden settings such as `.obsidian` stay local. Empty folders and file metadata do not sync. Check embeds outside the scope manually.
- To restore, first sync current edits. Preview again and choose **Review restore** under **Revision history**. Review the file list and confirm. This publishes the entire selected revision as a new snapshot. Earlier snapshots remain available.
- After interruption, reopen **Private sync** and preview again. Accepted chunks can be reused. When no local files need to change, the Apple client saves a small encrypted recovery record and can reconstruct a committed upload from local encrypted history. For ordinary downloads, the encrypted record keeps the original bytes of replaced or deleted files and lists new paths. The client reads incoming bytes from encrypted history. Mixed uploads and installs, and plans with recovered copies, keep the full encrypted plan. A pending install can require a second preview to catch up. If the destination is blocked or history has advanced, back up local edits and choose **Discard pending sync** to clear the pending install and queued transfer. This leaves local files and server history intact. Review the next preview carefully before applying. If history is missing after a server rollback, keep local copies, stop writes and verify the backup. Recover into a fresh empty vault and compare before reconnecting an older device.

## Provisioning

Run these commands from the repository root on a trusted administrator machine. The tool prints a different secret pairing code each time. Transfer each privately. The default directory is `~/.cairn-admin`. Use a separate `--directory` per share.

```sh
python3 deploy/pair.py init mac --server https://notes.example.org
python3 deploy/pair.py issue phone --server https://notes.example.org
python3 deploy/pair.py issue ipad --server https://notes.example.org
```

Only copy `grants.json` to the server, using a private channel. It contains SHA-256 hashes of random device tokens, share IDs and permissions. Earlier PR builds used plaintext tokens. Run `python3 deploy/pair.py export` on the trusted administrator machine to regenerate the grants from existing recovery material without rotating credentials. Export writes `grants.json` (mode 0600) in the administrator directory and prints nothing to stdout. Never `cat` or paste grants into terminals, chat or CI logs; copy the file itself. Replace the old file before starting the new server. If you tested an earlier path-based Apple build, disconnect it before upgrading, then pair again and review the initial preview. **Never deploy recovery.json.** It contains the encryption key and device tokens. Protect it separately from the server and refresh its offline backup after changes. The pairing code is base64-encoded JSON, reusable until revoked. It is not a single-use invitation.

For local testing use `--server http://127.0.0.1:47392` when creating codes. Loopback works on the Mac and its simulators. A physical device needs HTTPS and a reachable hostname.

```sh
umask 077
mkdir -p "$HOME/.cairn-server"
cargo run --locked -p cairn-server -- "$HOME/.cairn-server/log.sqlite" "$HOME/.cairn-admin/grants.json"
```

The process listens on loopback by default. Keep the raw HTTP port private. The server refuses to start if grants.json is readable or writable by group or others; keep it mode 0600. It checks the file for changes on each request. Replace the file atomically. Use `python3 deploy/pair.py revoke phone` to remove a device and distribute the updated grants file. Issue a replacement with `issue` and the original server URL. An empty JSON array denies all devices. If the file is missing or malformed, requests fail until it is repaired. Revocation cannot retract existing keys or copies. To replace a compromised share key, provision a new share and database from verified local files.

### Docker Compose and HTTPS

Point a DNS hostname at the host. Allow Caddy to accept HTTP and HTTPS on ports 80 and 443. Run the following on the Docker host, substituting the actual hostname and the securely transferred grants file. The container runs as UID 10001. The named volume stores the SQLite database.

```sh
mkdir -p deploy/config
sudo install -m 600 -o 10001 grants.json deploy/config/grants.json
export CAIRN_HOST=notes.example.org
docker compose -f deploy/compose.yaml up -d --build
docker compose -f deploy/compose.yaml logs https cairn
```

`CAIRN_HOST` must be a single DNS name such as `notes.example.org`. Caddy obtains a certificate for exactly that name, so the Compose file refuses to start Caddy for wildcards (`*`, `*.example.org`), lists, IP addresses or other values. Never point it at a name you do not control.

grants.json must be mode 0600 and owned by UID 10001, as in the `install` command above. The server refuses to start otherwise. To update grants, install a temporary file in deploy/config with the same ownership and permissions, then rename it over grants.json. The running service picks up the change on the next request. The Compose setup publishes only Caddy’s ports. The server uses plaintext HTTP on the internal network. Use a dedicated host or trusted Docker network.

The edge applies these limits:

- Caddy sets HSTS, `nosniff`, `DENY` framing, `no-referrer` and a deny-all CSP; caps request bodies at 2 MB; times out slow headers (10 s), bodies (30 s), writes (60 s) and idle connections (2 min); and answers `/healthz` with 404 publicly.
- The server admits at most 64 concurrent API requests and answers others with 503 at once instead of queueing them. Clients retry.
- Both containers drop all Linux capabilities (Caddy keeps only `NET_BIND_SERVICE`), forbid privilege escalation and have memory and process limits. The server's root filesystem is read-only.
- Stock Caddy has no per-client rate limiting. For exposure beyond a few known devices, add it at the host firewall (for example nftables `limit rate`), a fronting CDN, or a Caddy build with the `caddy-ratelimit` plugin.

Base images are pinned by digest in `deploy/Dockerfile` and `deploy/compose.yaml`. Dependabot proposes digest and crate updates weekly, and the Supply chain workflow runs `cargo audit` and builds a CycloneDX SBOM on dependency changes and every Monday. Review digest bumps like code changes.

### Backup and recovery

Stop the writer before copying the database. In Compose use `docker compose -f deploy/compose.yaml stop cairn`, then `docker compose -f deploy/compose.yaml cp cairn:/data/log.sqlite ./log.sqlite.backup` and start the service again. All committed attachment chunks are in SQLite. Keep a protected copy of grants and a separate offline recovery file. Never copy an active SQLite file on its own.

To test restore, use a **new** data directory and a copy of the stopped database. Set ownership for the service user. Generate a fresh device grant with the original recovery file and the restored server URL. Install updated grants, start the restored service, and pair a clean client to an empty folder. Verify filenames, links and hashes before redirecting other clients. Do not run two writable copies of the same share.

## Protocol and limits

The versioned endpoints require a share-specific bearer token. The server enforces viewer and writer access. The Apple client allows HTTPS and explicit IPv4 loopback HTTP, rejects redirects, and encrypts revisions with CryptoKit AES-256-GCM. The server sees share and operation identifiers, access grants, order, sizes and timing. Filenames, note bytes, attachment contents and manifest references are inside encrypted envelopes. The vault, local drafts, recovery files and local scope registry remain readable on the device.

- `PUT /v1/shares/{share}/ops/{id}` accepts up to 1 MiB. A SQLite transaction allocates the next sequence per share. The server acknowledges after commit. Identical retries return the original sequence. Reusing an ID with different data returns 409. A missing prior cursor also returns 409. Conditional snapshot publication uses `X-Cairn-Expected` and returns 412 on a race.
- Servers that advertise `X-Cairn-Upload-Batch: 1` on `next` support `PUT /v1/shares/{share}/parts` with `X-Cairn-Retention: 1`. A request contains up to 64 frames totaling at most 1792 KiB. Each frame contains a 32-byte lowercase hex operation ID, a big-endian 32-bit length and an encrypted envelope of up to 1 MiB. The server commits the entire group in order and returns its first sequence. A retry must match the stored bytes and order. Snapshot publication still uses a separate conditional PUT. Older servers receive individual uploads.
- Share IDs are 32 lowercase hex characters; any other value returns 400. Every response carries `Cache-Control: no-store`. Storage failures return 500 and are safe to retry; 409 always means a genuine conflict.
- `GET /healthz` returns 200 when the grants file parses and the database answers, and 503 otherwise. It needs no credentials and returns no data. `cairn-server --healthcheck` probes it on the loopback port for container health checks. In Compose, Caddy starts only after the server reports healthy, so a malformed grants file at boot leaves the whole stack down until it is repaired.
- The server caches grants and re-reads the file only when its device, inode, size, modification time or change time differs. Every request re-checks the file after it acquires the database lock, so a request queued during a revocation is refused. A missing or malformed replacement, or one that keeps changing while it is read, fails closed with 503 rather than reusing the cached grants.
- One SQLite connection behind a process-wide lock serializes every request. This keeps sequence allocation and membership changes simple and safe, and it is the throughput ceiling: expect one request at a time per server. That suits a handful of devices; larger groups need a connection pool or a read/write split first.
- `GET /v1/shares/{share}/next/{cursor}` returns the next envelope with `X-Cairn-Id` and `X-Cairn-Sequence`, or 204 at the end. The initial cursor is `start`. Subsequent cursors identify the last authenticated envelope captured on disk. Captured and installed revisions have separate checkpoints.
- Apple vault sync requests `X-Cairn-Batch: 1` on that GET. A supporting server echoes the header on a 200 response and returns up to 64 consecutive records totaling at most 2 MiB. Each frame contains a 32-byte lowercase hex operation ID, a big-endian 64-bit sequence, a big-endian 32-bit envelope length and the encrypted envelope. The client verifies the entire batch before saving records in sequence. A 204 still marks the end. Without the header on either side, sync uses the original single-record response. Upgrade both client and server to reduce download round trips. No database migration is required.
- Each envelope authenticates `cairn/v1/{share}/{id}`. A snapshot references an ordered, hash-verified manifest containing stable UUIDs, paths and file chunk hashes. Clients split files and manifests into 384 KiB parts. Only a committed snapshot makes parts visible. Removal from a successor manifest represents deletion. Readers verify the parent chain and hashes before installation.
- The Apple client keeps encrypted history and an encrypted chunk index on the device. New local history records store the operation ID followed by the original ciphertext. Existing JSON records remain readable in place. Older builds cannot read the new binary records on the same device. Other devices can keep using older builds. The cursor advances once all records in a batch are on disk. A retry checks any records left by an interrupted write before advancing. It rebuilds a missing, damaged or stale index from local history. During preview it reuses scanned file bytes when all chunk hashes match the encrypted manifest. Older chunks are authenticated when read, so a preview does not check the integrity of every historical file. Use small vaults for this alpha. Large histories require more memory, storage and round trips. For storage management see [checkpoint retention](snapshot-retention.md). The protocol detects missing anchors and some restores but cannot establish completeness against a malicious server. Private vaults and managed shared folders support coediting and presence. Private live rooms derive a 256-bit key from the vault key using HKDF-SHA256, the share ID as salt and `cairn/private/live/v1` as context. Managed folders use their current membership epoch key and support key rotation.

## Verification

After the normal Apple build preparation, run `scripts/check.sh` and `scripts/roundtrip.sh <simulator-UDID>`. The first exercises process death mid-upload, replay, altered ciphertext, denied access, stale cursors and a cold restore. The second runs app-hosted Mac and mobile tests, then starts a different server from a stopped database copy. Each platform restores the other’s snapshot with fresh viewer credentials and checks that writes are refused. Disposable test credentials appear in build logs. Never supply real credentials to test scripts.
