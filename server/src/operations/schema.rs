//! Audit log, per-share usage accounting and storage quotas, enforced by SQLite triggers
//! so every writer (server, admin CLI, retention) observes them without extra code.
use axum::http::StatusCode;
use rusqlite::{Connection, OptionalExtension, ffi, params};
use serde::Deserialize;
use std::collections::BTreeMap;

/// Message raised by the quota triggers. `sqlite_status` maps it to 507.
pub const QUOTA_MESSAGE: &str = "cairn: storage quota exceeded";
/// The quota row that applies to every share without its own row.
pub const DEFAULT_SHARE: &str = "*";
/// Reserved quota key, distinct from every 32-character share ID.
pub const TOTAL_SHARE: &str = "total";
/// Audit rows kept; older rows are pruned in batches as new ones arrive.
pub const AUDIT_KEEP: i64 = 10_000;
/// Refusal rows kept in `audit_denials_v1`, pruned the same way. They have their own
/// table so that requests anyone can send never evict the record of what
/// authenticated callers and administrators did.
pub const DENIALS_KEEP: i64 = 10_000;

/// Whether an audit status records a refused request (401, 403, 429 or a 507
/// quota refusal, which an editor of a full share can repeat without limit).
pub fn is_denial(status: u16) -> bool {
    matches!(status, 401 | 403 | 429 | 507)
}

/// Creates the operations tables and triggers. Additive and idempotent.
///
/// Must run after the `ops`, `live_ops_v1`, `checkpoints_v1`, `members_v1`,
/// `live_rooms_v1` and `live_tombstones_v1` tables exist.
pub fn initialize(db: &Connection) -> rusqlite::Result<()> {
    let fresh_usage = !crate::admin::has_table(db, "share_usage_v1")?;
    db.execute_batch(&format!(
        "CREATE TABLE IF NOT EXISTS audit_v1 (
          at INTEGER NOT NULL, action TEXT NOT NULL, actor TEXT, share TEXT, status INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS quotas_v1 (
          share TEXT PRIMARY KEY, max_bytes INTEGER NOT NULL CHECK(max_bytes >= 0)
        ) STRICT;
        CREATE TABLE IF NOT EXISTS share_usage_v1 (
          share TEXT PRIMARY KEY, bytes INTEGER NOT NULL
        ) STRICT;

        CREATE TRIGGER IF NOT EXISTS audit_cap_v1 AFTER INSERT ON audit_v1
        WHEN NEW.rowid % 256 = 0 BEGIN
          DELETE FROM audit_v1 WHERE rowid <= NEW.rowid - {AUDIT_KEEP};
        END;
        CREATE TABLE IF NOT EXISTS audit_denials_v1 (
          at INTEGER NOT NULL, action TEXT NOT NULL, actor TEXT, share TEXT, status INTEGER NOT NULL
        );
        CREATE TRIGGER IF NOT EXISTS audit_denials_cap_v1 AFTER INSERT ON audit_denials_v1
        WHEN NEW.rowid % 256 = 0 BEGIN
          DELETE FROM audit_denials_v1 WHERE rowid <= NEW.rowid - {DENIALS_KEEP};
        END;

        CREATE TRIGGER IF NOT EXISTS quota_ops_v1 BEFORE INSERT ON ops
        WHEN length(NEW.envelope) + coalesce((SELECT bytes FROM share_usage_v1 WHERE share=NEW.share),0)
          > coalesce((SELECT max_bytes FROM quotas_v1 WHERE share=NEW.share),
                     (SELECT max_bytes FROM quotas_v1 WHERE share='{DEFAULT_SHARE}'), 9223372036854775807)
        BEGIN SELECT RAISE(ABORT,'{QUOTA_MESSAGE}'); END;
        CREATE TRIGGER IF NOT EXISTS quota_live_ops_v1 BEFORE INSERT ON live_ops_v1
        WHEN length(NEW.data) + coalesce((SELECT bytes FROM share_usage_v1 WHERE share=NEW.share),0)
          > coalesce((SELECT max_bytes FROM quotas_v1 WHERE share=NEW.share),
                     (SELECT max_bytes FROM quotas_v1 WHERE share='{DEFAULT_SHARE}'), 9223372036854775807)
        BEGIN SELECT RAISE(ABORT,'{QUOTA_MESSAGE}'); END;

        -- Separate triggers also cover stores with existing per-share triggers.
        -- Only sum the per-share counters when the total limit is configured.
        CREATE TRIGGER IF NOT EXISTS quota_total_ops_v1 BEFORE INSERT ON ops
        WHEN length(NEW.envelope) > (SELECT max_bytes - (SELECT coalesce(sum(bytes),0) FROM share_usage_v1)
          FROM quotas_v1 WHERE share='{TOTAL_SHARE}')
        BEGIN SELECT RAISE(ABORT,'{QUOTA_MESSAGE}'); END;
        CREATE TRIGGER IF NOT EXISTS quota_total_live_v1 BEFORE INSERT ON live_ops_v1
        WHEN length(NEW.data) > (SELECT max_bytes - (SELECT coalesce(sum(bytes),0) FROM share_usage_v1)
          FROM quotas_v1 WHERE share='{TOTAL_SHARE}')
        BEGIN SELECT RAISE(ABORT,'{QUOTA_MESSAGE}'); END;

        CREATE TRIGGER IF NOT EXISTS usage_ops_insert_v1 AFTER INSERT ON ops BEGIN
          INSERT INTO share_usage_v1(share,bytes) VALUES(NEW.share,length(NEW.envelope))
            ON CONFLICT(share) DO UPDATE SET bytes=bytes+excluded.bytes;
        END;
        CREATE TRIGGER IF NOT EXISTS usage_ops_delete_v1 AFTER DELETE ON ops BEGIN
          UPDATE share_usage_v1 SET bytes=bytes-length(OLD.envelope) WHERE share=OLD.share;
          DELETE FROM share_usage_v1 WHERE share=OLD.share AND bytes<=0;
        END;
        CREATE TRIGGER IF NOT EXISTS usage_ops_update_v1 AFTER UPDATE OF envelope ON ops BEGIN
          UPDATE share_usage_v1 SET bytes=bytes-length(OLD.envelope)+length(NEW.envelope)
            WHERE share=NEW.share;
        END;
        CREATE TRIGGER IF NOT EXISTS usage_live_insert_v1 AFTER INSERT ON live_ops_v1 BEGIN
          INSERT INTO share_usage_v1(share,bytes) VALUES(NEW.share,length(NEW.data))
            ON CONFLICT(share) DO UPDATE SET bytes=bytes+excluded.bytes;
        END;
        CREATE TRIGGER IF NOT EXISTS usage_live_delete_v1 AFTER DELETE ON live_ops_v1 BEGIN
          UPDATE share_usage_v1 SET bytes=bytes-length(OLD.data) WHERE share=OLD.share;
          DELETE FROM share_usage_v1 WHERE share=OLD.share AND bytes<=0;
        END;
        CREATE TRIGGER IF NOT EXISTS usage_live_update_v1 AFTER UPDATE OF data ON live_ops_v1 BEGIN
          UPDATE share_usage_v1 SET bytes=bytes-length(OLD.data)+length(NEW.data)
            WHERE share=NEW.share;
        END;

        CREATE TRIGGER IF NOT EXISTS audit_checkpoint_v1 AFTER INSERT ON checkpoints_v1 BEGIN
          INSERT INTO audit_v1 VALUES(unixepoch(),'checkpoint.create',NULL,NEW.share,200);
        END;
        CREATE TRIGGER IF NOT EXISTS audit_prune_v1 AFTER INSERT ON live_tombstones_v1 BEGIN
          INSERT INTO audit_v1 VALUES(unixepoch(),'live.room.prune',NULL,NEW.share,200);
        END;
        CREATE TRIGGER IF NOT EXISTS audit_retire_insert_v1 AFTER INSERT ON live_rooms_v1
        WHEN NEW.retired_at IS NOT NULL BEGIN
          INSERT INTO audit_v1 VALUES(unixepoch(),'live.room.retire',NULL,NEW.share,200);
        END;
        CREATE TRIGGER IF NOT EXISTS audit_retire_update_v1 AFTER UPDATE OF retired_at ON live_rooms_v1
        WHEN NEW.retired_at IS NOT NULL AND OLD.retired_at IS NULL BEGIN
          INSERT INTO audit_v1 VALUES(unixepoch(),'live.room.retire',NULL,NEW.share,200);
        END;
        CREATE TRIGGER IF NOT EXISTS audit_member_add_v1 AFTER INSERT ON members_v1 BEGIN
          INSERT INTO audit_v1 VALUES(unixepoch(),'member.add',NULL,NEW.share,200);
        END;
        CREATE TRIGGER IF NOT EXISTS audit_member_role_v1 AFTER UPDATE OF role ON members_v1
        WHEN NEW.role IS NOT OLD.role BEGIN
          INSERT INTO audit_v1 VALUES(unixepoch(),'member.role',NULL,NEW.share,200);
        END;
        CREATE TRIGGER IF NOT EXISTS audit_member_remove_v1 AFTER DELETE ON members_v1 BEGIN
          INSERT INTO audit_v1 VALUES(unixepoch(),'member.remove',NULL,OLD.share,200);
        END;
        CREATE TRIGGER IF NOT EXISTS audit_quota_set_v1 AFTER INSERT ON quotas_v1 BEGIN
          INSERT INTO audit_v1 VALUES(unixepoch(),'quota.set',NULL,NEW.share,200);
        END;
        CREATE TRIGGER IF NOT EXISTS audit_quota_change_v1 AFTER UPDATE ON quotas_v1
        WHEN NEW.max_bytes IS NOT OLD.max_bytes BEGIN
          INSERT INTO audit_v1 VALUES(unixepoch(),'quota.set',NULL,NEW.share,200);
        END;
        CREATE TRIGGER IF NOT EXISTS audit_quota_clear_v1 AFTER DELETE ON quotas_v1 BEGIN
          INSERT INTO audit_v1 VALUES(unixepoch(),'quota.clear',NULL,OLD.share,200);
        END;"
    ))?;
    if fresh_usage {
        recount(db)?;
    }
    Ok(())
}

/// Rebuilds `share_usage_v1` from the stored payloads. Triggers keep it exact afterwards.
pub fn recount(db: &Connection) -> rusqlite::Result<()> {
    db.execute_batch(
        "SAVEPOINT recount;
        DELETE FROM share_usage_v1;
        INSERT INTO share_usage_v1(share,bytes)
          SELECT share,SUM(n) FROM (
            SELECT share,length(envelope) n FROM ops
            UNION ALL SELECT share,length(data) FROM live_ops_v1)
          GROUP BY share HAVING SUM(n)>0;
        RELEASE recount;",
    )
}

/// Quota configuration file named by `CAIRN_QUOTAS`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct QuotaConfig {
    /// Bytes allowed for every share without its own entry; `null` means unlimited.
    #[serde(default)]
    pub default: Option<u64>,
    /// Combined payload budget across all shares, including overrides.
    #[serde(default)]
    pub total: Option<u64>,
    /// Per-share overrides, keyed by the 32-character share ID.
    #[serde(default)]
    pub shares: BTreeMap<String, u64>,
}

impl QuotaConfig {
    /// Parses and validates a quota file.
    ///
    /// # Errors
    /// Fails on malformed JSON, unknown fields, invalid share IDs or values above `i64::MAX`.
    pub fn parse(bytes: &[u8]) -> anyhow::Result<Self> {
        let config: Self = serde_json::from_slice(bytes)?;
        for (share, limit) in &config.shares {
            anyhow::ensure!(
                crate::valid_id(share),
                "invalid share ID {share:?} in quotas"
            );
            anyhow::ensure!(
                i64::try_from(*limit).is_ok(),
                "quota for {share} is too large"
            );
        }
        if let Some(limit) = config.default {
            anyhow::ensure!(i64::try_from(limit).is_ok(), "default quota is too large");
        }
        if let Some(limit) = config.total {
            anyhow::ensure!(i64::try_from(limit).is_ok(), "total quota is too large");
        }
        Ok(config)
    }
}

/// Replaces every configured quota atomically. Existing data above a new quota is
/// kept; only further growth is refused.
pub fn apply_quotas(db: &Connection, config: &QuotaConfig) -> rusqlite::Result<()> {
    let tx = rusqlite::Transaction::new_unchecked(db, rusqlite::TransactionBehavior::Immediate)?;
    let mut wanted: BTreeMap<&str, i64> = config
        .shares
        .iter()
        .map(|(s, b)| (s.as_str(), *b as i64))
        .collect();
    if let Some(limit) = config.default {
        wanted.insert(DEFAULT_SHARE, limit as i64);
    }
    if let Some(limit) = config.total {
        wanted.insert(TOTAL_SHARE, limit as i64);
    }
    let existing: Vec<String> = tx
        .prepare("SELECT share FROM quotas_v1")?
        .query_map([], |r| r.get(0))?
        .collect::<rusqlite::Result<_>>()?;
    for share in existing.iter().filter(|s| !wanted.contains_key(s.as_str())) {
        tx.execute("DELETE FROM quotas_v1 WHERE share=?1", [share])?;
    }
    for (share, limit) in wanted {
        tx.execute(
            "INSERT INTO quotas_v1(share,max_bytes) VALUES(?1,?2)
             ON CONFLICT(share) DO UPDATE SET max_bytes=excluded.max_bytes",
            params![share, limit],
        )?;
    }
    tx.commit()
}

/// The quota that applies to `share`, if any.
pub fn quota_for(db: &Connection, share: &str) -> rusqlite::Result<Option<i64>> {
    db.query_row(
        "SELECT coalesce((SELECT max_bytes FROM quotas_v1 WHERE share=?1),
                         (SELECT max_bytes FROM quotas_v1 WHERE share=?2))",
        params![share, DEFAULT_SHARE],
        |r| r.get(0),
    )
}

/// The default quota, if one is configured.
pub fn default_quota(db: &Connection) -> rusqlite::Result<Option<i64>> {
    exact_quota(db, DEFAULT_SHARE)
}

pub(super) fn exact_quota(db: &Connection, key: &str) -> rusqlite::Result<Option<i64>> {
    db.query_row(
        "SELECT max_bytes FROM quotas_v1 WHERE share=?1",
        [key],
        |r| r.get(0),
    )
    .optional()
}

/// Appends one audit row. Refusals (see [`is_denial`]) go to `audit_denials_v1`;
/// readers see both tables merged.
pub fn audit(
    db: &Connection,
    action: &str,
    actor: Option<&str>,
    share: Option<&str>,
    status: u16,
) -> rusqlite::Result<()> {
    let sql = if is_denial(status) {
        "INSERT INTO audit_denials_v1(at,action,actor,share,status) VALUES(unixepoch(),?1,?2,?3,?4)"
    } else {
        "INSERT INTO audit_v1(at,action,actor,share,status) VALUES(unixepoch(),?1,?2,?3,?4)"
    };
    db.execute(sql, params![action, actor, share, status])
        .map(drop)
}

/// Maps a storage error to the HTTP status a client should see.
pub fn sqlite_status(err: rusqlite::Error) -> StatusCode {
    match &err {
        rusqlite::Error::SqliteFailure(_, Some(message)) if message.contains(QUOTA_MESSAGE) => {
            StatusCode::INSUFFICIENT_STORAGE
        }
        rusqlite::Error::SqliteFailure(failure, _) => match failure.extended_code.get() {
            ffi::SQLITE_FULL => StatusCode::INSUFFICIENT_STORAGE,
            code if code & 0xff == ffi::SQLITE_BUSY || code & 0xff == ffi::SQLITE_LOCKED => {
                StatusCode::SERVICE_UNAVAILABLE
            }
            _ => StatusCode::INTERNAL_SERVER_ERROR,
        },
        _ => StatusCode::INTERNAL_SERVER_ERROR,
    }
}
