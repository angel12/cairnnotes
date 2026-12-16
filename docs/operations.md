# Operations (Phase 7.3)

Health checks, metrics, monitoring, the audit log, storage quotas, load testing and
disaster recovery for `cairn-server`. Code: `server/src/operations.rs` (+ `operations/`).

## Endpoints

| Path | Auth | Purpose |
| --- | --- | --- |
| `GET /healthz` | internal, unauthenticated (Caddy blocks external access) | `200 ok` when the database answers and `grants.json` parses, else `503 unavailable`. Reveals nothing else. |
| `GET /metrics` | monitor token | Prometheus text format (`version=0.0.4`). |
| `GET /ops/v1/status` | monitor token | JSON: request/error/denial/quota counters, latency quantile buckets, storage totals, largest 20 shares with quota use, audit size. |
| `GET /ops/v1/audit?limit=N&share=ID` | monitor token | Newest audit rows first. `limit` 1–1000 (default 100); `share` is a share ID or `*` (quota defaults). |

Administrators can open **Monitoring** in the web console to view HTTP request totals, errors, per-share usage and the 50 latest audit events. HTTP counters include socket upgrades and exclude individual WebSocket messages. Compose passes both environment variables through. For a quota file at `deploy/config/quotas.json`, use `CAIRN_QUOTAS=/run/cairn/quotas.json`.

The three token-protected endpoints are **off** unless `CAIRN_METRICS_TOKEN` is set (at least 32 characters; use
`openssl rand -hex 32`). Then send `Authorization: Bearer <token>`; anything else gets 401,
and when unset the three endpoints answer 404. The token is compared as a SHA-256 digest in
constant time and is unrelated to share grants and console passwords. All responses are
`Cache-Control: no-store`.

Prometheus scrape example:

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
* `cairn_storage_payload_bytes`, `cairn_database_file_bytes` (database + WAL),
  `cairn_shares_with_data`, `cairn_shares_near_quota` (≥90%), `cairn_shares_over_quota`,
  `cairn_quota_default_bytes`, `cairn_audit_rows`, `cairn_up`, `cairn_uptime_seconds`.

"Errors" everywhere (status JSON, the console dashboard) means 5xx responses, including
507 quota refusals. Counters are per process and reset on restart.

Suggested alerts: `cairn_up == 0` or `/healthz` failing; `rate(cairn_http_requests_total{class="5xx"}[5m]) > 0`;
`cairn_shares_near_quota > 0`; `histogram_quantile(0.95, …) > 0.5`; a sudden rise in
`cairn_http_denied_total` (revoked or stolen device).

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
{ "default": 1073741824, "shares": { "0123456789abcdef0123456789abcdef": 10737418240 } }
```

* `default` (optional) applies to every share without its own entry; omit for unlimited.
  There is **no default quota**: without `CAIRN_QUOTAS` (or with no `default`) every share
  is unlimited, and any editor — including an invited folder editor — can grow the database
  by up to 1 MiB per request until the disk fills. Set a `default` on any server whose
  editors you do not fully trust.
* The file **replaces** all stored quotas. Without `CAIRN_QUOTAS` the stored quotas are
  kept, so restarts and restores do not silently lift them.
* Lowering a quota below current use keeps existing data; only further growth is refused
  (`cairn_shares_over_quota`).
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
  `member.role`, `member.remove`, `pairing.create`, `pairing.claim`, `pairing.remove`,
  `quota.set`, `quota.clear` (actor empty).
* The request middleware: every 401, 403 and 507, as `http.<route>.<method>`. `actor` is
  the first 16 hex digits of the bearer token's SHA-256 — match it against the
  `token_hash` prefixes in `grants.json` or `admin access list`. Never a usable secret.
  At most 32 of these writes wait for the database at once; beyond that a denial is
  counted in `cairn_audit_dropped_total` instead of recorded.
* Console identity events, written by the console via `operations::audit` with the signed-in
  user as actor. Unauthenticated account requests are recorded as `account.unauthenticated`,
  never under the command name the client sent.

Operation payloads, notes and tokens are never written to the audit log.

## Load testing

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
`--max-p95-ms`. `--keep DIR` keeps the store for inspection. Reference on a laptop debug
build: ~1,200 appends/s, p95 ≈ 5 ms for 6 writers across 3 shares.

## Disaster recovery

Backups come from `cairn-server admin backup create --db … --grants … --out DIR`, which
writes `cairn-<time>.sqlite`, its `.sqlite.json` manifest and `.grants.json`, all verified.

**Restore** (server stopped or on a new host):

```sh
scripts/disaster-recovery.sh restore /backups/cairn-20261215T070000Z.sqlite /srv/cairn-restored
cairn-server /srv/cairn-restored/cairn.sqlite /srv/cairn-restored/grants.json
curl -fsS http://127.0.0.1:47392/healthz
```

The script verifies the backup against its manifest, refuses a non-empty target, copies
database, grants and manifest with mode 0600 into a 0700 directory, re-verifies the copy
(byte-identical), then opens it once (`admin stats`) to migrate the schema. Quotas and the
audit log travel with the database. Point the service at the restored files, then confirm
`/healthz`, `/ops/v1/status` storage totals and a client sync.

**Drill** (safe on a live server; never modifies the source):

```sh
scripts/disaster-recovery.sh drill /srv/cairn/cairn.sqlite /srv/cairn/grants.json /tmp/cairn-drill
```

backs up, restores into `<work>/restored`, starts a throwaway server on a random port and
checks `/healthz`. Run it on a schedule; a non-zero exit means backups cannot be trusted.

Recovery objectives: data written after the latest backup is lost on the server, but
clients keep their local vaults and re-upload unacknowledged operations; a restored log that
lacks a client's cursor answers 409 and the client re-anchors (see `docs/private-sync.md`).

## Tests

* `cargo test -p cairn-server operations` — quota triggers, usage recount, audit triggers
  and cap, quota file validation, error mapping, route labels.
* `python3 tests/operations_server.py` — against a running server: health, monitor auth,
  quotas (507) and persistence across restarts, metrics/status/audit content, health on a
  broken grants file, DR drill and restore with byte-identical replay, and a short load run.
