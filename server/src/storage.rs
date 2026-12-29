//! Metadata the server keeps about stored data so administrators can account for it
//! and retention can prove what is safe to remove.
//!
//! Every table here is additive. Triggers fill the timing tables, so the request
//! handlers that append operations stay unchanged and an older binary keeps
//! working against a migrated database. Missing rows mean "unknown", never "old".
use rusqlite::{Connection, OptionalExtension, params};

/// Seconds between `last_seen` refreshes for one credential, bounding write traffic.
const SEEN_GRANULARITY: i64 = 60;
/// How far a confirmed cursor must advance before it is written mid-download.
/// A client replaying a long history otherwise commits one write per envelope.
/// A lagging cursor only makes retention more conservative.
pub const CURSOR_STRIDE: i64 = 256;

/// Creates the tracking tables and triggers. Idempotent.
///
/// Must run after the `ops`, `groups_v1` and `live_ops_v1` tables exist.
///
/// # Errors
/// Returns any SQLite error; the server refuses to start rather than run untracked.
pub fn initialize(db: &Connection) -> rusqlite::Result<()> {
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS op_times_v1 (
          share TEXT NOT NULL, seq INTEGER NOT NULL, at INTEGER NOT NULL,
          PRIMARY KEY(share,seq)
        ) STRICT;
        CREATE TRIGGER IF NOT EXISTS op_times_v1_track AFTER INSERT ON ops BEGIN
          INSERT OR REPLACE INTO op_times_v1(share,seq,at) VALUES(NEW.share,NEW.seq,unixepoch());
        END;
        CREATE TABLE IF NOT EXISTS live_rooms_v1 (
          share TEXT NOT NULL, room TEXT NOT NULL,
          created INTEGER, updated INTEGER, epoch INTEGER,
          retired_head INTEGER, retired_snapshot TEXT, retired_at INTEGER,
          PRIMARY KEY(share,room)
        ) STRICT;
        CREATE TRIGGER IF NOT EXISTS live_rooms_v1_track AFTER INSERT ON live_ops_v1 BEGIN
          INSERT INTO live_rooms_v1(share,room,created,updated,epoch)
          VALUES(NEW.share,NEW.room,unixepoch(),unixepoch(),
                 COALESCE((SELECT epoch FROM groups_v1 WHERE share=NEW.share),0))
          ON CONFLICT(share,room) DO UPDATE SET
            created=COALESCE(live_rooms_v1.created,excluded.created),
            updated=excluded.updated, epoch=excluded.epoch,
            retired_head=NULL, retired_snapshot=NULL, retired_at=NULL;
        END;
        INSERT OR IGNORE INTO live_rooms_v1(share,room)
          SELECT DISTINCT share,room FROM live_ops_v1;
        CREATE TABLE IF NOT EXISTS live_tombstones_v1 (
          share TEXT NOT NULL, room TEXT NOT NULL, pruned_at INTEGER NOT NULL,
          PRIMARY KEY(share,room)
        ) STRICT;
        CREATE TABLE IF NOT EXISTS access_v1 (
          share TEXT NOT NULL, credential TEXT NOT NULL,
          first_seen INTEGER NOT NULL, last_seen INTEGER NOT NULL,
          capable_at INTEGER, cursor INTEGER NOT NULL DEFAULT 0,
          PRIMARY KEY(share,credential)
        ) STRICT;",
    )?;
    let migrated: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('live_rooms_v1') WHERE name='checkpoint')",
        [],
        |r| r.get(0),
    )?;
    if !migrated {
        db.execute_batch("ALTER TABLE live_rooms_v1 ADD COLUMN checkpoint INTEGER")?;
    }
    Ok(())
}

/// Records that the operation at `seq` replaced every earlier one in its room, so
/// a backup can tell compaction from lost operations.
pub fn room_compacted(db: &Connection, share: &str, room: &str, seq: i64) -> rusqlite::Result<()> {
    db.execute(
        // In-place compaction must refresh the same fields as an append.
        "UPDATE live_rooms_v1 SET checkpoint=?3,updated=unixepoch(),
           created=coalesce(created,unixepoch()),
           epoch=coalesce((SELECT epoch FROM groups_v1 WHERE share=?1),0),
           retired_head=NULL,retired_snapshot=NULL,retired_at=NULL
         WHERE share=?1 AND room=?2",
        params![share, room, seq],
    )?;
    Ok(())
}

/// Whether the client advertised the retention contract with `X-Cairn-Retention: 1`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Capability {
    /// No or unknown header: a version 1 client.
    Legacy,
    /// The client follows `docs/retention-contract.md`.
    Retention,
}

impl Capability {
    pub fn from_headers(headers: &axum::http::HeaderMap) -> Self {
        match headers.get("x-cairn-retention").map(|v| v.as_bytes()) {
            Some(b"1") => Self::Retention,
            _ => Self::Legacy,
        }
    }
}

/// Records that `credential` (a token digest) was authorized for `share`.
///
/// `cursor` is the sequence the client confirmed it has stored, when known. Writes
/// only when `last_seen` is stale, the capability is new, or the cursor advanced by
/// at least `stride` (pass 1 to record any advance), so polling stays cheap.
///
/// # Errors
/// Returns any SQLite error. Callers log and continue: missing tracking only makes
/// retention more conservative.
pub fn record_access(
    db: &Connection,
    share: &str,
    credential: &str,
    capability: Capability,
    cursor: Option<i64>,
    stride: i64,
) -> rusqlite::Result<()> {
    db.execute(
        "INSERT INTO access_v1(share,credential,first_seen,last_seen,capable_at,cursor)
         VALUES(?1,?2,unixepoch(),unixepoch(),CASE WHEN ?3 THEN unixepoch() END,COALESCE(?4,0))
         ON CONFLICT(share,credential) DO UPDATE SET
           last_seen=excluded.last_seen,
           capable_at=COALESCE(excluded.capable_at,access_v1.capable_at),
           cursor=MAX(access_v1.cursor,excluded.cursor)
         WHERE access_v1.last_seen<=excluded.last_seen-?5
            OR excluded.cursor>=access_v1.cursor+MAX(?6,1)
            OR (excluded.capable_at IS NOT NULL
                AND COALESCE(access_v1.capable_at,0)<=excluded.capable_at-?5)",
        params![
            share,
            credential,
            capability == Capability::Retention,
            cursor,
            SEEN_GRANULARITY,
            stride
        ],
    )?;
    Ok(())
}

/// Whether retention pruned this room. Clients get 410 rather than an empty room.
///
/// # Errors
/// Returns any SQLite error.
pub fn room_pruned(db: &Connection, share: &str, room: &str) -> rusqlite::Result<bool> {
    Ok(db
        .query_row(
            "SELECT 1 FROM live_tombstones_v1 WHERE share=?1 AND room=?2",
            params![share, room],
            |_| Ok(()),
        )
        .optional()?
        .is_some())
}

/// Logs a tracking failure without failing the request it belongs to.
pub fn log_tracking(result: rusqlite::Result<()>) {
    if let Err(err) = result {
        eprintln!("Tracking error (request still served): {err}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn database() -> Connection {
        let db = Connection::open_in_memory().expect("in-memory database opens");
        db.execute_batch(
            "CREATE TABLE ops (share TEXT NOT NULL, id TEXT NOT NULL, seq INTEGER NOT NULL,
               envelope BLOB NOT NULL, PRIMARY KEY(share,seq), UNIQUE(share,id)) STRICT;
             CREATE TABLE groups_v1 (share TEXT PRIMARY KEY, epoch INTEGER NOT NULL,
               version INTEGER NOT NULL) STRICT;
             CREATE TABLE live_ops_v1 (share TEXT NOT NULL, room TEXT NOT NULL,
               seq INTEGER NOT NULL, id TEXT NOT NULL, data BLOB NOT NULL,
               PRIMARY KEY(share,room,seq), UNIQUE(share,room,id)) STRICT;
             INSERT INTO live_ops_v1 VALUES('s','old',1,'a',x'00');",
        )
        .expect("base schema");
        initialize(&db).expect("tracking schema");
        initialize(&db).expect("tracking schema is idempotent");
        db
    }

    #[test]
    fn triggers_track_ops_and_rooms_without_guessing_old_rows() {
        let db = database();
        let unknown: (Option<i64>, Option<i64>) = db
            .query_row(
                "SELECT updated,epoch FROM live_rooms_v1 WHERE room='old'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .expect("backfilled room");
        assert_eq!(unknown, (None, None), "pre-existing rooms stay unknown");

        db.execute_batch(
            "INSERT INTO groups_v1 VALUES('s',3,1);
             INSERT INTO ops VALUES('s','a',1,x'01');
             INSERT INTO live_ops_v1 VALUES('s','new',1,'a',x'00');
             UPDATE live_rooms_v1 SET retired_head=1,retired_at=1 WHERE room='new';
             INSERT INTO live_ops_v1 VALUES('s','new',2,'b',x'00');",
        )
        .expect("appends");
        let timed: i64 = db
            .query_row("SELECT COUNT(*) FROM op_times_v1", [], |r| r.get(0))
            .expect("op times");
        assert_eq!(timed, 1);
        let (epoch, retired): (i64, Option<i64>) = db
            .query_row(
                "SELECT epoch,retired_head FROM live_rooms_v1 WHERE room='new'",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .expect("tracked room");
        assert_eq!(epoch, 3, "room records the key generation at append time");
        assert_eq!(retired, None, "an append voids retirement");
    }

    #[test]
    fn access_records_capability_and_monotonic_cursor() {
        let db = database();
        record_access(&db, "s", "d", Capability::Legacy, Some(5), 1).expect("first");
        record_access(&db, "s", "d", Capability::Legacy, Some(3), 1).expect("lower cursor");
        let (cursor, capable): (i64, Option<i64>) = db
            .query_row("SELECT cursor,capable_at FROM access_v1", [], |r| {
                Ok((r.get(0)?, r.get(1)?))
            })
            .expect("row");
        assert_eq!((cursor, capable), (5, None));
        record_access(&db, "s", "d", Capability::Retention, None, 1).expect("capable");
        let capable: Option<i64> = db
            .query_row("SELECT capable_at FROM access_v1", [], |r| r.get(0))
            .expect("row");
        assert!(capable.is_some());
    }

    #[test]
    fn small_cursor_advances_wait_for_the_stride() {
        let db = database();
        let cursor = |db: &Connection| -> i64 {
            db.query_row("SELECT cursor FROM access_v1", [], |r| r.get(0))
                .expect("row")
        };
        record_access(&db, "s", "d", Capability::Legacy, Some(1), CURSOR_STRIDE).expect("first");
        record_access(&db, "s", "d", Capability::Legacy, Some(2), CURSOR_STRIDE).expect("small");
        assert_eq!(
            cursor(&db),
            1,
            "a small advance is not written mid-download"
        );
        record_access(
            &db,
            "s",
            "d",
            Capability::Legacy,
            Some(1 + CURSOR_STRIDE),
            CURSOR_STRIDE,
        )
        .expect("stride");
        assert_eq!(cursor(&db), 1 + CURSOR_STRIDE);
        record_access(
            &db,
            "s",
            "d",
            Capability::Legacy,
            Some(2 + CURSOR_STRIDE),
            1,
        )
        .expect("end");
        assert_eq!(
            cursor(&db),
            2 + CURSOR_STRIDE,
            "the end of a download is always written"
        );
    }
}
