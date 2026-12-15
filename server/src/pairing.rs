//! Whole-vault devices paired by an editor grant (`private_pairings`).
//!
//! A pairing starts pending: it carries an expiry and becomes permanent the first
//! time the paired device authenticates. Pending rows past their expiry never
//! authorize, never count as devices, and are deleted by [`prune`]. Rows whose
//! issuing grant is gone are deleted too, so restoring that grant later does not
//! revive them. Triggers write an audit row for every create, claim and removal.
use crate::Grant;
use rusqlite::{Connection, OptionalExtension, params};

/// How long a registered pairing code may wait for its first use.
pub const PENDING_SECONDS: i64 = 24 * 60 * 60;
/// Pending or claimed pairings one grant may hold.
pub const PER_PARENT: i64 = 128;

/// Creates or migrates the table and its audit triggers. Additive and idempotent.
///
/// Must run after `access_v1` and `audit_v1` exist. Rows that predate expiry and
/// have never been used get the normal pending window from now on, so an unused
/// code stops blocking retention without cutting off a device that syncs.
pub fn initialize(db: &Connection) -> rusqlite::Result<()> {
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS private_pairings(share TEXT NOT NULL, device TEXT NOT NULL, parent TEXT NOT NULL, PRIMARY KEY(share,device)) STRICT;
        CREATE INDEX IF NOT EXISTS private_pairings_parent ON private_pairings(share,parent);",
    )?;
    let migrated: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM pragma_table_info('private_pairings') WHERE name='expires')",
        [],
        |r| r.get(0),
    )?;
    if !migrated {
        db.execute_batch(&format!(
            "SAVEPOINT pairing_expiry;
            ALTER TABLE private_pairings ADD COLUMN expires INTEGER;
            UPDATE private_pairings SET expires=unixepoch()+{PENDING_SECONDS}
              WHERE NOT EXISTS(SELECT 1 FROM access_v1 a
                               WHERE a.share=private_pairings.share AND a.credential=private_pairings.device);
            RELEASE pairing_expiry;"
        ))?;
    }
    db.execute_batch(
        "CREATE TRIGGER IF NOT EXISTS audit_pairing_create_v1 AFTER INSERT ON private_pairings BEGIN
          INSERT INTO audit_v1 VALUES(unixepoch(),'pairing.create',NULL,NEW.share,200);
        END;
        CREATE TRIGGER IF NOT EXISTS audit_pairing_claim_v1 AFTER UPDATE OF expires ON private_pairings
        WHEN NEW.expires IS NULL AND OLD.expires IS NOT NULL BEGIN
          INSERT INTO audit_v1 VALUES(unixepoch(),'pairing.claim',NULL,NEW.share,200);
        END;
        CREATE TRIGGER IF NOT EXISTS audit_pairing_remove_v1 AFTER DELETE ON private_pairings BEGIN
          INSERT INTO audit_v1 VALUES(unixepoch(),'pairing.remove',NULL,OLD.share,200);
        END;",
    )
}

/// Why a registration was refused.
#[derive(Debug, PartialEq, Eq)]
pub enum Refusal {
    /// The parent already holds [`PER_PARENT`] pairings.
    Full,
    /// Another grant already paired this device.
    Taken,
}

/// Registers `device` as a pending pairing of `parent`. Repeating the same
/// registration succeeds and keeps the original expiry.
pub fn register(
    db: &Connection,
    share: &str,
    device: &str,
    parent: &str,
    now: i64,
) -> rusqlite::Result<Result<(), Refusal>> {
    db.execute(
        "DELETE FROM private_pairings WHERE expires IS NOT NULL AND expires<=?",
        [now],
    )?;
    // Count other codes so retrying the same registration still succeeds at the limit.
    let others: i64 = db.query_row(
        "SELECT count(*) FROM private_pairings WHERE share=? AND parent=? AND device<>?",
        params![share, parent, device],
        |row| row.get(0),
    )?;
    if others >= PER_PARENT {
        return Ok(Err(Refusal::Full));
    }
    let changed = db.execute(
        "INSERT INTO private_pairings(share,device,parent,expires) VALUES(?,?,?,?)
         ON CONFLICT(share,device) DO UPDATE SET parent=excluded.parent WHERE parent=excluded.parent",
        params![share, device, parent, now + PENDING_SECONDS],
    )?;
    Ok(if changed == 0 {
        Err(Refusal::Taken)
    } else {
        Ok(())
    })
}

/// The issuing grant's hash for a usable pairing of `device`, claiming it if pending.
pub fn authenticate(
    db: &Connection,
    share: &str,
    device: &str,
    now: i64,
) -> rusqlite::Result<Option<String>> {
    let Some((parent, expires)) = db
        .query_row(
            "SELECT parent,expires FROM private_pairings WHERE share=? AND device=?",
            params![share, device],
            |row| Ok((row.get::<_, String>(0)?, row.get::<_, Option<i64>>(1)?)),
        )
        .optional()?
    else {
        return Ok(None);
    };
    match expires {
        None => Ok(Some(parent)),
        Some(at) if at <= now => Ok(None),
        Some(_) => Ok(Some(parent)),
    }
}

/// Makes a pending pairing permanent. Call only once the request is authorized.
pub fn claim(db: &Connection, share: &str, device: &str) -> rusqlite::Result<()> {
    db.execute(
        "UPDATE private_pairings SET expires=NULL WHERE share=? AND device=? AND expires IS NOT NULL",
        params![share, device],
    )
    .map(drop)
}

/// A usable pairing of an editor grant.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Pairing {
    pub device: String,
    /// When an unused code stops working; `None` once the device has authenticated.
    pub expires: Option<i64>,
}

/// The usable pairings issued by `parent`.
pub fn children(
    db: &Connection,
    share: &str,
    parent: &str,
    now: i64,
) -> rusqlite::Result<Vec<Pairing>> {
    let mut stmt = db.prepare_cached(
        "SELECT device,expires FROM private_pairings
         WHERE share=? AND parent=? AND (expires IS NULL OR expires>?) ORDER BY device",
    )?;
    stmt.query_map(params![share, parent, now], |row| {
        Ok(Pairing {
            device: row.get(0)?,
            expires: row.get(1)?,
        })
    })?
    .collect()
}

/// Deletes one pairing. Returns whether it existed.
pub fn remove(db: &Connection, share: &str, device: &str) -> rusqlite::Result<bool> {
    Ok(db.execute(
        "DELETE FROM private_pairings WHERE share=? AND device=?",
        params![share, device],
    )? > 0)
}

/// Deletes every pairing issued by `parent`. Returns how many there were.
pub fn remove_children(db: &Connection, share: &str, parent: &str) -> rusqlite::Result<usize> {
    db.execute(
        "DELETE FROM private_pairings WHERE share=? AND parent=?",
        params![share, parent],
    )
}

/// Whether `grant` may issue pairings.
pub fn can_pair(grant: &Grant) -> bool {
    grant.write && !grant.folder_only && !grant.owner
}

/// Deletes expired pending pairings and every pairing whose issuing grant no
/// longer exists or can no longer pair. Returns the number of rows removed.
pub fn prune(db: &Connection, grants: &[Grant], now: i64) -> rusqlite::Result<usize> {
    let mut removed = db.execute(
        "DELETE FROM private_pairings WHERE expires IS NOT NULL AND expires<=?",
        [now],
    )?;
    let parents: Vec<(String, String)> = db
        .prepare("SELECT DISTINCT share,parent FROM private_pairings")?
        .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))?
        .collect::<rusqlite::Result<_>>()?;
    for (share, parent) in parents {
        if !grants
            .iter()
            .any(|g| g.share == share && g.token_hash == parent && can_pair(g))
        {
            removed += remove_children(db, &share, &parent)?;
        }
    }
    Ok(removed)
}

#[cfg(test)]
mod tests {
    use super::*;

    const SHARE: &str = "0123456789abcdef0123456789abcdef";

    fn database() -> Connection {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(
            "CREATE TABLE ops (
              share TEXT NOT NULL, id TEXT NOT NULL, seq INTEGER NOT NULL,
              envelope BLOB NOT NULL, PRIMARY KEY(share,seq), UNIQUE(share,id)
            ) STRICT;",
        )
        .unwrap();
        crate::initialize(&db).unwrap();
        db
    }

    fn grant(hash: &str, write: bool) -> Grant {
        Grant {
            share: SHARE.to_owned(),
            token_hash: hash.to_owned(),
            write,
            folder_only: false,
            owner: false,
        }
    }

    fn audit(db: &Connection) -> Vec<String> {
        db.prepare("SELECT action FROM audit_v1 WHERE action LIKE 'pairing.%' ORDER BY rowid")
            .unwrap()
            .query_map([], |r| r.get(0))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap()
    }

    #[test]
    fn pending_pairing_expires_unless_claimed() {
        let db = database();
        let now = 1_000;
        assert_eq!(
            register(&db, SHARE, "phone", "parent", now).unwrap(),
            Ok(())
        );
        assert_eq!(
            register(&db, SHARE, "tablet", "parent", now).unwrap(),
            Ok(())
        );
        // A retry keeps the original expiry instead of extending it.
        assert_eq!(
            register(&db, SHARE, "phone", "parent", now + 10).unwrap(),
            Ok(())
        );
        assert_eq!(
            children(&db, SHARE, "parent", now).unwrap(),
            [
                Pairing {
                    device: "phone".into(),
                    expires: Some(now + PENDING_SECONDS)
                },
                Pairing {
                    device: "tablet".into(),
                    expires: Some(now + PENDING_SECONDS)
                },
            ]
        );
        assert_eq!(
            authenticate(&db, SHARE, "phone", now + 60)
                .unwrap()
                .as_deref(),
            Some("parent")
        );
        claim(&db, SHARE, "phone").unwrap();
        claim(&db, SHARE, "phone").unwrap();
        let later = now + PENDING_SECONDS;
        assert_eq!(
            authenticate(&db, SHARE, "phone", later).unwrap().as_deref(),
            Some("parent")
        );
        assert_eq!(authenticate(&db, SHARE, "tablet", later).unwrap(), None);
        assert_eq!(
            children(&db, SHARE, "parent", later).unwrap(),
            [Pairing {
                device: "phone".into(),
                expires: None
            }]
        );
        assert_eq!(prune(&db, &[grant("parent", true)], later).unwrap(), 1);
        assert_eq!(
            audit(&db),
            [
                "pairing.create",
                "pairing.create",
                "pairing.claim",
                "pairing.remove"
            ]
        );
    }

    #[test]
    fn registration_is_capped_and_bound_to_one_parent() {
        let db = database();
        for i in 0..PER_PARENT {
            assert_eq!(
                register(&db, SHARE, &format!("d{i}"), "parent", 0).unwrap(),
                Ok(())
            );
        }
        assert_eq!(
            register(&db, SHARE, "extra", "parent", 0).unwrap(),
            Err(Refusal::Full)
        );
        assert_eq!(register(&db, SHARE, "d0", "parent", 0).unwrap(), Ok(()));
        assert_eq!(
            register(&db, SHARE, "d0", "other", 0).unwrap(),
            Err(Refusal::Taken)
        );
        // Expired codes free their slots.
        assert_eq!(
            register(&db, SHARE, "extra", "parent", PENDING_SECONDS).unwrap(),
            Ok(())
        );
        assert_eq!(
            children(&db, SHARE, "parent", PENDING_SECONDS)
                .unwrap()
                .len(),
            1
        );
    }

    #[test]
    fn prune_removes_pairings_of_missing_or_weakened_grants() {
        let db = database();
        for (device, parent) in [("a", "kept"), ("b", "gone"), ("c", "reader")] {
            register(&db, SHARE, device, parent, 0).unwrap().unwrap();
            claim(&db, SHARE, device).unwrap();
        }
        let grants = [grant("kept", true), grant("reader", false)];
        assert_eq!(prune(&db, &grants, 0).unwrap(), 2);
        assert_eq!(children(&db, SHARE, "kept", 0).unwrap().len(), 1);
        // Restoring the grant does not bring its pairings back.
        assert!(children(&db, SHARE, "gone", 0).unwrap().is_empty());
        assert!(remove(&db, SHARE, "a").unwrap());
        assert!(!remove(&db, SHARE, "a").unwrap());
    }

    #[test]
    fn migration_starts_the_window_for_unused_legacy_rows() {
        let db = Connection::open_in_memory().unwrap();
        db.execute_batch(
            "CREATE TABLE private_pairings(share TEXT NOT NULL, device TEXT NOT NULL, parent TEXT NOT NULL, PRIMARY KEY(share,device)) STRICT;
            CREATE TABLE access_v1(share TEXT NOT NULL, credential TEXT NOT NULL);
            CREATE TABLE audit_v1(at INTEGER NOT NULL, action TEXT NOT NULL, actor TEXT, share TEXT, status INTEGER NOT NULL);",
        )
        .unwrap();
        db.execute(
            "INSERT INTO private_pairings VALUES(?1,'used','p'),(?1,'unused','p')",
            [SHARE],
        )
        .unwrap();
        db.execute("INSERT INTO access_v1 VALUES(?,'used')", [SHARE])
            .unwrap();
        initialize(&db).unwrap();
        initialize(&db).unwrap();
        let rows: Vec<(String, Option<i64>)> = db
            .prepare("SELECT device,expires FROM private_pairings ORDER BY device")
            .unwrap()
            .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        assert_eq!(rows[0], ("unused".to_owned(), rows[0].1));
        assert!(rows[0].1.is_some());
        assert_eq!(rows[1], ("used".to_owned(), None));
    }
}
