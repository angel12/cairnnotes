//! The grants file remains the operator's enable/disable switch. A transferred
//! folder substitutes a fresh owner hash only for that exact original grant.
//! The server never holds a plaintext folder key or a browser private key.
use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};
use sha2::{Digest, Sha256};
use std::path::Path;

pub fn initialize(db: &Connection) -> rusqlite::Result<()> {
    db.execute_batch(
        "
        CREATE TABLE IF NOT EXISTS console_owners(
            share TEXT PRIMARY KEY, original TEXT NOT NULL, hash TEXT NOT NULL,
            previous TEXT NOT NULL, recipient TEXT NOT NULL, salt TEXT NOT NULL,
            pending INTEGER NOT NULL
        ) STRICT;
        CREATE TABLE IF NOT EXISTS console_browsers(
            id TEXT PRIMARY KEY, user TEXT NOT NULL, public TEXT NOT NULL
        ) STRICT;
        CREATE TABLE IF NOT EXISTS console_envelopes(
            share TEXT NOT NULL, original TEXT NOT NULL, browser TEXT NOT NULL,
            sealed TEXT NOT NULL, PRIMARY KEY(share,original,browser)
        ) STRICT;",
    )
}

pub(crate) fn effective(db: &Connection, share: &str, original: &str) -> rusqlite::Result<String> {
    Ok(db
        .query_row(
            "SELECT hash FROM console_owners WHERE share=? AND original=?",
            params![share, original],
            |r| r.get(0),
        )
        .optional()?
        .unwrap_or_else(|| original.to_owned()))
}

// Called under the same immediate write transaction as account deletion. No
// matching bearer exists for the random placeholder while recovery is pending.
pub(super) fn transfer(
    db: &Connection,
    path: &Path,
    target: &str,
    actor: &str,
) -> Result<Vec<String>, Status> {
    let grants = crate::load_grants(path).map_err(internal)?;
    let mut moved = Vec::new();
    for g in grants.iter().filter(|g| g.owner) {
        let old = effective(db, &g.share, &g.token_hash).map_err(internal)?;
        let pending = random()?;
        let changed = db
            .execute(
                "UPDATE console_devices SET user=?,hash=?
            WHERE share=? AND hash=? AND user=?",
                params![actor, pending, g.share, old, target],
            )
            .map_err(internal)?;
        if changed == 0 {
            continue;
        }
        // If a second transfer happens before activation, the placeholder
        // has no pairing code. Keep accepting the last real code for recovery.
        let previous = db
            .query_row(
                "SELECT previous FROM console_owners WHERE share=? AND hash=? AND pending=1",
                params![g.share, old],
                |r| r.get::<_, String>(0),
            )
            .optional()
            .map_err(internal)?
            .unwrap_or_else(|| old.clone());
        db.execute(
            "INSERT OR REPLACE INTO console_owners
            (share,original,hash,previous,recipient,salt,pending) VALUES(?,?,?,?,?,?,1)",
            params![g.share, g.token_hash, pending, previous, actor, random()?],
        )
        .map_err(internal)?;
        // Fail closed even if an old grant is restored or a former owner
        // credential is also presented as a member device.
        db.execute(
            "INSERT INTO console_devices VALUES(?,?,?)",
            params![g.share, old, target],
        )
        .map_err(internal)?;
        // The departed owner may still hold copies of unredeemed tickets.
        db.execute(
            "DELETE FROM members_v1 WHERE share=? AND device IS NULL",
            [&g.share],
        )
        .map_err(internal)?;
        db.execute(
            "UPDATE groups_v1 SET version=version+1 WHERE share=?",
            [&g.share],
        )
        .map_err(internal)?;
        moved.push(g.share.clone());
    }
    Ok(moved)
}

pub(super) fn forget(db: &Connection, id: &str) -> Result<(), Status> {
    db.execute(
        "DELETE FROM console_envelopes WHERE browser IN
        (SELECT id FROM console_browsers WHERE user=?)",
        [id],
    )
    .map_err(internal)?;
    db.execute("DELETE FROM console_browsers WHERE user=?", [id])
        .map_err(internal)?;
    Ok(())
}

fn blob(v: &Value, size: usize) -> Result<&str, Status> {
    v.as_str()
        .filter(|s| STANDARD.decode(s).is_ok_and(|b| b.len() == size))
        .ok_or(Status::BAD_REQUEST)
}

fn root(path: &Path, share: &str) -> Result<String, Status> {
    crate::load_grants(path)
        .map_err(internal)?
        .into_iter()
        .find(|g| g.owner && g.share == share)
        .map(|g| g.token_hash)
        .ok_or(Status::FORBIDDEN)
}

impl Console {
    pub(super) fn enroll(&self, v: &Value, actor: &str) -> Reply {
        // SPKI encoding of a WebCrypto 3072-bit RSA key with exponent 65537.
        let public = blob(&v["public"], 422)?;
        let id = crate::backup::hex(&Sha256::digest(public.as_bytes()));
        let n = self
            .db
            .execute(
                "INSERT INTO console_browsers
            SELECT ?1,?2,?3 WHERE (SELECT count(*) FROM console_browsers WHERE user=?2)<12
            ON CONFLICT(id) DO NOTHING",
                params![id, actor, public],
            )
            .map_err(internal)?;
        if n == 0
            && !self
                .db
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM console_browsers WHERE id=? AND user=?)",
                    params![id, actor],
                    |r| r.get::<_, bool>(0),
                )
                .map_err(internal)?
        {
            return Err(Status::CONFLICT);
        }
        Ok(json!({"id":id}))
    }

    pub(super) fn protect(&mut self, v: &Value) -> Reply {
        let share = required(v, "share")?;
        let original = root(&self.grants, share)?;
        let hash = crate::backup::hex(&Sha256::digest(required(v, "token")?.as_bytes()));
        // Reading first and then upgrading fails at once if another writer commits.
        let tx = self
            .db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(internal)?;
        if effective(&tx, share, &original).map_err(internal)? != hash {
            return Err(Status::FORBIDDEN);
        }
        check_device(&tx, share, &hash)?;
        if let Some(boxes) = v.get("boxes") {
            for (id, sealed) in boxes.as_object().ok_or(Status::BAD_REQUEST)? {
                tx.execute(
                    "INSERT OR IGNORE INTO console_envelopes
                    SELECT ?,?,b.id,? FROM console_browsers b JOIN console_users u ON b.user=u.id
                    WHERE b.id=? AND u.admin=1 AND u.blocked=0",
                    params![share, original, blob(sealed, 384)?, id],
                )
                .map_err(internal)?;
            }
            tx.commit().map_err(internal)?;
            return Ok(json!({}));
        }
        let mut stmt = tx
            .prepare(
                "SELECT b.id,b.public FROM console_browsers b
            JOIN console_users u ON u.id=b.user WHERE u.admin=1 AND u.blocked=0",
            )
            .map_err(internal)?;
        let keys = stmt
            .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
            .map_err(internal)?
            .collect::<rusqlite::Result<HashMap<_, _>>>()
            .map_err(internal)?;
        Ok(json!({"keys":keys,"original":original}))
    }

    /// Transfers wait for their recipient. Demoting or blocking the recipient
    /// parks them: only a current administrator can complete one, and deleting
    /// the parked recipient passes its folders on to the deleting administrator.
    pub(super) fn recover_owner(&mut self, v: &Value, actor: &str) -> Reply {
        let share = required(v, "share")?;
        let original = root(&self.grants, share)?;
        let tx = self
            .db
            .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
            .map_err(internal)?;
        let (current, previous, salt, pending) = tx
            .query_row(
                "SELECT o.hash,o.previous,o.salt,o.pending FROM console_owners o
             JOIN console_devices d ON d.share=o.share AND d.hash=o.hash
             JOIN console_users u ON u.id=o.recipient AND u.admin=1 AND u.blocked=0
             WHERE o.share=? AND o.original=? AND o.recipient=? AND d.user=o.recipient",
                params![share, original, actor],
                |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, String>(1)?,
                        r.get::<_, String>(2)?,
                        r.get::<_, bool>(3)?,
                    ))
                },
            )
            .optional()
            .map_err(internal)?
            .ok_or(Status::FORBIDDEN)?;
        if let Some(hash) = v.get("hash") {
            let hash = hash
                .as_str()
                .filter(|s| valid_hex(s, 64))
                .ok_or(Status::BAD_REQUEST)?;
            if required(v, "expected")? != current
                || (!pending && hash != current)
                || hash == original
                || hash == previous
            {
                return Err(Status::CONFLICT);
            }
            tx.execute(
                "UPDATE console_devices SET hash=? WHERE share=? AND hash=?",
                params![hash, share, current],
            )
            .map_err(internal)?;
            tx.execute(
                "UPDATE console_owners SET hash=?,pending=0 WHERE share=?",
                [hash, share],
            )
            .map_err(internal)?;
            tx.commit().map_err(internal)?;
            return Ok(json!({}));
        }
        let sealed = tx
            .query_row(
                "SELECT e.sealed FROM console_envelopes e
            JOIN console_browsers b ON e.browser=b.id
            WHERE e.share=? AND e.original=? AND b.user=? AND b.id=?",
                params![share, original, actor, v["browser"].as_str()],
                |r| r.get::<_, String>(0),
            )
            .optional()
            .map_err(internal)?;
        Ok(
            json!({"share":share,"original":original,"previous":previous,"salt":salt,"sealed":sealed,"current":current}),
        )
    }
}

impl Console {
    pub(super) fn transfer_preview(&self, v: &Value, actor: &str) -> Reply {
        let target = required(v, "id")?;
        let mut folders = Vec::new();
        for g in crate::load_grants(&self.grants)
            .map_err(internal)?
            .into_iter()
            .filter(|g| g.owner)
        {
            let hash = effective(&self.db, &g.share, &g.token_hash).map_err(internal)?;
            let ready = self
                .db
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM console_envelopes e
                 JOIN console_browsers b ON b.id=e.browser
                 WHERE e.share=?1 AND e.original=?2 AND b.user=?3 AND b.id=?4)
                 FROM console_devices WHERE share=?1 AND hash=?5 AND user=?6",
                    params![
                        g.share,
                        g.token_hash,
                        actor,
                        v["browser"].as_str(),
                        hash,
                        target
                    ],
                    |r| r.get::<_, bool>(0),
                )
                .optional()
                .map_err(internal)?;
            if let Some(ready) = ready {
                folders.push(json!({"share":g.share,"ready":ready}));
            }
        }
        Ok(json!({"folders":folders}))
    }
}
