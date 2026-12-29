# Operations (Phase 7.3)

Health checks, metrics, monitoring, the audit log, storage quotas, load testing and
disaster recovery for `cairn-server`. Code: `server/src/operations.rs` (+ `operations/`).

## Environment

`cairn-server DB GRANTS` reads these variables. Unset means the default; `CAIRN_BIND` and `CAIRN_PORT` must not be empty.

| Variable | Default | Purpose |
| --- | --- | --- |
| `CAIRN_BIND` | `127.0.0.1` | Address to listen on. The Compose image sets `0.0.0.0` so Caddy can reach the server on the Compose network. Never expose the plain HTTP port publicly. |
| `CAIRN_PORT` | `47392` | Port to listen on. `0` picks a free port and prints it. `cairn-server --healthcheck` probes this port on `127.0.0.1`. |
| `CAIRN_QUOTAS` | unset | Path of a [quota file](#storage-quotas) applied at startup. |
| `CAIRN_METRICS_TOKEN` | unset | Enables the token-protected [endpoints](#endpoints); at least 32 characters. |
| `CAIRN_WEB_ORIGIN`, `CAIRN_WEB_BOOTSTRAP`, `CAIRN_WEB_BACKUPS`, `CAIRN_WEB_BACKUP_KEEP` | unset | The [web console](server-admin.md#enable-it). |

## Endpoints

| Path | Auth | Purpose |
| --- | --- | --- |
| `GET /healthz` | internal, unauthenticated (Caddy blocks external access) | `200 ok` when the database answers and `grants.json` parses, else `503 unavailable`. Reveals nothing else. |
| `GET /metrics` | monitor token | Prometheus text format (`version=0.0.4`). |
| `GET /ops/v1/status` | monitor token | JSON: request/error/denial/quota counters, latency quantile buckets, storage totals, largest 20 shares with quota use, audit size. |
| `GET /ops/v1/audit?limit=N&share=ID` | monitor token | Newest audit rows first. `limit` 1–1000 (default 100); `share` is a share ID, `*` (quota defaults) or `total` (combined quota). |

Administrators can open **Monitoring** in the web console to view HTTP request totals, errors, combined payload usage and limit, per-share usage and the 50 latest audit events. HTTP counters include socket upgrades and exclude individual WebSocket messages. Compose passes both environment variables through. For a quota file at `deploy/config/quotas.json`, use `CAIRN_QUOTAS=/run/cairn/quotas.json`.

The three token-protected endpoints are **off** unless `CAIRN_METRICS_TOKEN` is set (at least 32 characters; use
`openssl rand -hex 32`). Then send `Authorization: Bearer <token>`; anything else gets 401,
and when unset the three endpoints answer 404. The token is compared as a SHA-256 digest in
constant time and is unrelated to share grants and console passwords. All responses are
`Cache-Control: no-store`.

Prometheus scrape example. The server listens on `127.0.0.1` unless `CAIRN_BIND` says
otherwise (see [Environment](#environment)); the Compose image sets `0.0.0.0` so the
Compose network can reach port 47392, which Compose does not publish on the host. A
scraper must share that network or reach the port another private way:

```yaml
scrape_configs:
  - job_name: cairn
    authorization: { credentials_file: /etc/cairn/metrics-token }
    static_configs: [{ targets: ["cairn.internal:47392"] }]
```

### Metrics

* `cairn_http_requests_total{route,class}` — `route` is a fixed family (`ops`, `next`,
  `live`, `presence`, `retire`, `members`, `console`, `health`, `monitor`, `other`); share
  IDs never become labels.
* `cairn_http_request_duration_seconds` histogram, `cairn_http_in_flight`.
* `cairn_http_denied_total` (401/403), `cairn_quota_rejections_total` (507),
  `cairn_audit_dropped_total` (denials not audited because the audit queue was full).
* `cairn_storage_payload_bytes`, `cairn_database_file_bytes` (the database file plus its
  `-wal` file, which the server folds in when it stops; a rollback journal is not counted),
  `cairn_database_wal_bytes`, `cairn_quota_total_bytes` (if configured),
  `cairn_shares_with_data`, `cairn_shares_near_quota` (≥90%), `cairn_shares_over_quota`,
  `cairn_quota_default_bytes`, `cairn_audit_rows`, `cairn_up`, `cairn_uptime_seconds`.

The status response reports `latency_seconds` bucket upper bounds in seconds.
Each of `p50_le`, `p95_le` and `p99_le` is a number for a finite bucket,
`"+Inf"` above the ten-second bucket, or `null` before any observations.

"Errors" everywhere (status JSON, the console dashboard) means 5xx responses, including
507 quota refusals. Counters are per process and reset on restart.

Suggested alerts: `cairn_up == 0` or `/healthz` failing; `rate(cairn_http_requests_total{class="5xx"}[5m]) > 0`;
`cairn_shares_near_quota > 0`; `histogram_quantile(0.95, …) > 0.5`; a sudden rise in
`cairn_http_denied_total` (revoked or stolen device).

For a combined limit, alert on
`cairn_storage_payload_bytes >= 0.9 * cairn_quota_total_bytes`.
This also fires for a zero-byte limit. With no combined limit the quota gauge
is absent. The per-share pressure counters only evaluate individual limits.

Track the WAL separately with `storage.wal_bytes` in the status API or
`cairn_database_wal_bytes`. The combined database size already includes it.
A long reader such as an online backup can keep WAL pages in use. SQLite can
reuse the file after a checkpoint, so its length alone does not measure
uncommitted work. Check disk space and long-running readers if it keeps growing.
On a filesystem without WAL support, the server logs a warning and backups
can delay writes.

## Storage quotas

Quotas bound the bytes a share stores in `ops` envelopes plus `live_ops_v1` payloads.
Metadata is not counted: member key bundles (`members_v1.wrapped`, up to 64 KiB per member),
access tracking (`access_v1`), live room records (`live_rooms_v1`) and paired private
devices (at most 128 per issuing grant).
They are enforced by SQLite `BEFORE INSERT` triggers, so the sync protocol, live rooms and
every other writer are bound alike. Usage is kept in `share_usage_v1` by triggers (and
recounted once when the table is first created); retention, compaction and purges free
budget immediately.

Configure with a JSON file named by `CAIRN_QUOTAS`, applied atomically at startup:

```json
{ "total": 21474836480, "default": 1073741824, "shares": { "0123456789abcdef0123456789abcdef": 10737418240 } }
```

* `total` (optional) limits the combined payload bytes of **all** shares, including
  those with overrides. Both limits apply. In the example the server can hold
  20 GiB of payloads, with 1 GiB per ordinary share and 10 GiB for the named share.
  Omit `total` for no combined limit. A rejected batch commits no frames.
  Leave disk space for SQLite pages, WAL, metadata and backups. Allow enough
  payload headroom for checkpoints before pruning earlier revisions.
* Monitor `cairn_storage_payload_bytes` against `cairn_quota_total_bytes` (present
  when configured). The status API reports `total_quota_bytes` or null.
* `default` (optional) applies to every share without its own entry; omit for unlimited.
  With no stored limits and no quota file, every share is unlimited. Any editor,
  including an invited folder editor, can grow the database
  by up to 1 MiB per request until the disk fills. Set a `default` on any server whose
  editors you do not fully trust.
* The file **replaces** all stored quotas. Without `CAIRN_QUOTAS` the stored quotas are
  kept, so restarts and restores do not silently lift them.
* Lowering a quota below current use keeps existing data; only further growth is refused
  (`cairn_shares_over_quota` counts individual shares). Live checkpoints that
  replace a room with an equal or smaller payload can still commit. A new
  snapshot upload needs room for the new parts before it can prune old data.
* Before downgrading to a release that predates `total`, save the quota file
  and remove that field from the older server’s configuration. Older servers
  reject the field and applying their quota file clears the combined limit.
  Reapply the saved file on upgrade.
* A refused write returns **507 Insufficient Storage** and is audited as
  `http.<route>.put` with status 507. Clients keep the operation queued and retry later.
  Disk-full errors also map to 507; busy/locked databases to 503.

## Audit log

`audit_v1(at, action, actor, share, status)` keeps the newest ~10,000 rows (older rows are
pruned in batches of 256). Refusals (status 401, 403, 429 or 507) go to `audit_denials_v1`, a
separate table with the same columns and its own ~10,000-row cap, so requests anyone can
send never evict the record of what members and administrators did. `GET /ops/v1/audit`,
`cairn_audit_rows` and the console show both tables merged, newest first. Rows come from:

* Triggers: `checkpoint.create`, `live.room.prune`, `live.room.retire`, `member.add`,
  `member.role`, `member.remove`, `pairing.remove`,
  `quota.set`, `quota.clear` (actor empty).
* New `pairing.create` events identify the issuing grant and `pairing.claim`
  identifies the device on first use. Match the 16-character hash prefix in
  `actor` with the start of `hash` from `admin access list --json`. The default
  table shows only the first 12 characters. Older events keep their empty actor.
  A removal may be automatic, so it has no attributed actor.
* The request middleware: every 401, 403 and 507, as `http.<route>.<method>`, except a 401
  from `/v1/account`, which the console records within [its limits](identity.md#tokens). `actor` is
  the first 16 hex digits of the bearer token's SHA-256 — match it against the
  `token_hash` prefixes in `grants.json` or `admin access list`. Never a usable secret.
  At most 32 of these writes wait for the database at once; beyond that a denial is
  counted in `cairn_audit_dropped_total` instead of recorded.
* Console identity events, written by the console via `operations::audit` with the signed-in
  user as actor. Unauthenticated account requests are recorded as `account.unauthenticated`,
  never under the command name the client sent.

Operation payloads, notes and tokens are never written to the audit log.

## Load testing

See the [resource baseline](performance.md) for canvas parsing, replica edits and SQLite compaction.

```sh
cargo build -p cairn-server
scripts/load-test.py --shares 4 --writers 8 --ops 200 --readers 4 --max-p95-ms 250
```

The script starts a server on a fresh temporary store (so a given `--seed` and arguments
always do identical work), runs concurrent writers and draining readers, then replays every
share and compares each acknowledged envelope byte for byte and checks sequences are
strictly increasing. It cross-checks the server's `/ops/v1/status` (requests counted, zero
errors, payload bytes) and prints a JSON summary with throughput and p50/p95/p99 append
latency. It exits non-zero on any integrity failure, any 5xx, or a breached
`--max-p95-ms`. `--keep DIR` keeps the store (`cairn.sqlite`, `grants.json`) in `DIR` for inspection; `DIR` must be new or empty, and the script refuses anything else so it can never replace a real or restored store. Reference on a laptop debug
build: ~1,200 appends/s, p95 ≈ 5 ms for 6 writers across 3 shares.

## Disaster recovery

Backups come from `cairn-server admin backup create --db … --grants … --out DIR`. It
takes a consistent copy while the server runs and writes `cairn-<time>.sqlite`, its
`.sqlite.json` manifest and `.grants.json`, all verified (see
[server administration](server-admin.md#backups)). Never copy a live `log.sqlite` with
`cp`: a copy is only consistent while the server is stopped, and only together with any
`log.sqlite-journal`, `log.sqlite-wal` or `log.sqlite-shm` file beside it.

### Backups in Docker Compose

The Compose file keeps the database at `/data/log.sqlite` in the `data` volume and
mounts a separate `backups` volume at `/backups` (see
[keeping backups off the database's disk](server-admin.md#backups)). The image contains
`cairn-server` but no checkout, `bash` or `curl`, so run admin commands inside the
container and the scripts below on another machine. From the checkout on the Docker host:

```sh
compose="docker compose -f deploy/compose.yaml"
$compose exec -T cairn cairn-server admin backup create \
  --db /data/log.sqlite --grants /run/cairn/grants.json --out /backups
$compose exec -T cairn cairn-server admin backup prune --dir /backups --keep 14 --apply
mkdir -p cairn-backups
$compose cp cairn:/backups/. ./cairn-backups   # then move it to protected off-host storage
```

To run this on a schedule, put the same commands in a root-owned script on the host
and call it from cron or a systemd timer, for example
`15 3 * * * /usr/local/sbin/cairn-backup` in root's crontab, with the script `cd`ing to
the checkout first. `exec -T` keeps the commands usable without a terminal. A non-zero
exit means no new verified backup was written.

### Restore

Block client traffic before recovery. Keep it blocked until you have checked
current grants, account sessions, device pairings and group membership. A
snapshot can bring back revoked access or consumed invitations. Reconcile
changes since the snapshot before reconnecting clients. If you cannot establish
the current permissions, recover files in isolation and provision a fresh share.

For a rehearsal, use a disposable database copy and its matching backup grants
on a host isolated from clients. Empty grants can prune all private pairings.
For production, keep the **current authorized grants** at
`deploy/config/grants.json` (mode 0600, owner UID 10001). Preserve the backup
grants separately for verification. Check the current file **before starting
Cairn**. The first health probe can prune pairings whose issuing grants are
missing, even while ingress is blocked.

With ingress blocked, stop Cairn and wait for running backups to finish. Pin newer backups by
creating an empty file beside it with `.pin` added to its name. They can hold the only
copy of live-room edits that the restore rolls back, and pruning cannot tell once those
rooms are compacted again. With the bundled Compose configuration, stop the
HTTPS proxy first. For an external proxy, disable the Cairn route instead
and omit the `https` service commands.

```sh
backup=cairn-20261215T070000Z.sqlite
$compose stop https &&
$compose stop cairn && $compose run --rm --no-deps --entrypoint sh cairn -ec "
  for f in /backups/cairn-*.sqlite; do
    if ! [ \"\${f%Z*}\" \\< /backups/${backup%Z*} ]; then touch \"\$f.pin\"; fi
  done
" && echo pinned
```

This also pins the restored backup and any other from the same second. Continue only if it
printed `pinned`. Then restore, for a backup in the `backups` volume:

```sh
# Confirm deploy/config/grants.json has the current authorized grants first.
$compose run --rm --no-deps --entrypoint sh cairn -ec "
  cairn-server admin backup verify /backups/$backup
  aside=/data/replaced-\$(date -u +%Y%m%dT%H%M%SZ)
  mkdir \"\$aside\"
  for f in /data/log.sqlite /data/log.sqlite-journal /data/log.sqlite-wal /data/log.sqlite-shm; do
    if [ -e \"\$f\" ]; then mv \"\$f\" \"\$aside/\"; fi
  done
  install -m 600 /backups/$backup /data/log.sqlite
" &&
  $compose start cairn &&
  $compose exec -T cairn cairn-server admin stats --db /data/log.sqlite --grants /run/cairn/grants.json
```

If installation fails, leave Cairn stopped. Check both `/data` and the timestamped
replacement directory for the original database and its matching journal files before retrying.

For a backup kept off the host, copy its `.sqlite`, `.sqlite.json` and `.grants.json`
into a host directory owned by UID 10001 (`sudo install -d -m 700 -o 10001 restore`, then
`sudo install -m 600 -o 10001 cairn-20261215T070000Z.* restore/`) and add
`-v "$PWD/restore:/backups:ro"` after `--no-deps` in this second `run` command only.

`docker compose stop` sends SIGTERM; the server finishes open requests and exits (see
`init: true` in the Compose file). Moving a leftover journal together with its database
keeps the pair usable, and keeps it from being applied to the restored file. Quotas and
the audit log travel with the database. Confirm server health with
`$compose exec -T cairn cairn-server --healthcheck` and check claimed devices
and permissions. After reconciling access, restrict ingress to a test device
at the firewall or proxy, then run `$compose start https` or re-enable the
external route. Verify a controlled sync before lifting the restriction.
Keep the preserved original until the recovery is confirmed.

On a native install, `scripts/disaster-recovery.sh restore` does the copying with a
built server (`CAIRN_SERVER`, else `target/debug/cairn-server`, else `cairn-server` on
`PATH`), after stopping the service. Before running it, pin every backup from the restored
backup's timestamp or later, as above:

```sh
# Start only after a successful restore, with reviewed current grants.
scripts/disaster-recovery.sh restore /backups/cairn-20261215T070000Z.sqlite /srv/cairn-restored &&
cairn-server /srv/cairn-restored/cairn.sqlite /srv/cairn/grants.json
```

The script verifies the backup against its manifest, refuses a non-empty target, copies
database, grants and manifest with mode 0600 into a 0700 directory, re-verifies the copy
(byte-identical), then opens it once (`admin stats`) to migrate the schema. Keep the copied
grants for verification. Point the service at the restored database and reviewed grants.

### Drill

`drill` backs up a store, restores the backup into `<work>/restored`, starts a
throwaway server on a random loopback port, checks `/healthz` and stops the server on
every exit path. It ignores inherited bind, quota file, dashboard origin and
metrics token settings. The health check verifies startup only. Run the drill
on a trusted machine since other local processes can reach loopback. It needs bash, curl and a built
`cairn-server`, so for Compose run it on another machine against a backup you copied off
the host. Verify the original manifest before drilling that copy.

```sh
cairn-server admin backup verify ./cairn-backups/cairn-20261215T070000Z.sqlite &&
scripts/disaster-recovery.sh drill ./cairn-backups/cairn-20261215T070000Z.sqlite \
  ./cairn-backups/cairn-20261215T070000Z.grants.json "$(mktemp -d)/drill"
```

On a native install it can also run against the live store, for example
`scripts/disaster-recovery.sh drill /srv/cairn/log.sqlite /srv/cairn/grants.json /var/tmp/cairn-drill`
(a new or empty work directory each time). Run it on a schedule; investigate a non-zero
exit before relying on that backup.

Recovery objectives: data written after the latest backup is lost on the server, but
clients keep their local vaults and re-upload unacknowledged operations; a restored log that
lacks a client's cursor answers 409 and the client re-anchors (see `docs/private-sync.md`).

## Tests

* `cargo test -p cairn-server operations` — quota triggers, usage recount, audit triggers
  and cap, quota file validation, error mapping, route labels.
* `python3 tests/operations_server.py` — against a running server: health, monitor auth,
  quotas (507) and persistence across restarts, metrics/status/audit content, health on a
  broken grants file, DR drill and restore with byte-identical replay, and a short load run.
