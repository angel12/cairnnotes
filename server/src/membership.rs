//! Owner-managed encrypted folder shares. Only the clients see folder keys.
use super::*;
use axum::Json;
use serde::Serialize;

pub fn initialize(db: &Connection) -> rusqlite::Result<()> {
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS groups_v1 (
        share TEXT PRIMARY KEY, epoch INTEGER NOT NULL, version INTEGER NOT NULL
    ) STRICT;
    CREATE TABLE IF NOT EXISTS members_v1 (
        share TEXT NOT NULL, id TEXT NOT NULL, label TEXT NOT NULL, role TEXT NOT NULL,
        ticket TEXT UNIQUE, expires INTEGER NOT NULL, device TEXT UNIQUE, wrapped TEXT NOT NULL,
        PRIMARY KEY(share,id)
    ) STRICT;",
    )
}

fn state(db: &Connection, share: &str) -> rusqlite::Result<(i64, i64)> {
    Ok(db
        .query_row(
            "SELECT epoch,version FROM groups_v1 WHERE share=?1",
            [share],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?
        .unwrap_or_default())
}

pub fn access(
    db: &Connection,
    share: &str,
    digest: &str,
    headers: &HeaderMap,
    owner: bool,
) -> Result<&'static str, Failure> {
    let role = if owner {
        "editor"
    } else {
        let role = db
            .query_row(
                "SELECT role FROM members_v1 WHERE share=?1 AND device=?2",
                params![share, digest],
                |r| r.get::<_, String>(0),
            )
            .optional()
            .map_err(internal)?
            .ok_or(Status::FORBIDDEN)?;
        if role == "editor" { "editor" } else { "viewer" }
    };
    let (epoch, _) = state(db, share).map_err(internal)?;
    if headers
        .get("x-cairn-epoch")
        .and_then(|v| v.to_str().ok())
        .and_then(|s| s.parse().ok())
        != Some(epoch)
    {
        // Folder shares always require the current epoch; tell the client which.
        return Err(Failure::StaleEpoch(epoch));
    }
    Ok(role)
}

/// Logs a storage error; a busy or locked database is 503 so clients retry.
fn internal(err: rusqlite::Error) -> Status {
    eprintln!("Storage error: {err}");
    operations::sqlite_status(err)
}

/// A uniqueness violation is a genuine conflict; any other storage failure is
/// the server's fault and must not look like one to retrying clients.
pub(crate) fn conflict(err: rusqlite::Error) -> Status {
    match err {
        rusqlite::Error::SqliteFailure(e, _)
            if matches!(
                e.extended_code.get(),
                rusqlite::ffi::SQLITE_CONSTRAINT_UNIQUE
                    | rusqlite::ffi::SQLITE_CONSTRAINT_PRIMARYKEY
            ) =>
        {
            Status::CONFLICT
        }
        err => internal(err),
    }
}

#[derive(Serialize)]
struct Member {
    id: String,
    label: String,
    role: String,
    pending: bool,
    expires: i64,
}

#[derive(Serialize)]
struct Report {
    epoch: i64,
    version: i64,
    head: String,
    members: Vec<Member>,
    wrapped: Option<String>,
    id: Option<String>,
    role: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Change {
    action: String,
    id: String,
    version: Option<i64>,
    label: Option<String>,
    role: Option<String>,
    ticket: Option<String>,
    lifetime_hours: Option<u32>,
    device: Option<String>,
    wrapped: Option<std::collections::BTreeMap<String, String>>,
}

/// Bidirectional embedding, override, isolate and mark characters. They are
/// format characters, not controls, but let one member's label render like
/// another's (for example in an owner's revoke dialog).
fn bidi_control(c: char) -> bool {
    matches!(
        c,
        '\u{061C}' | '\u{200E}' | '\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}'
    )
}

fn valid_hash(hash: &str) -> bool {
    hash.len() == 64
        && hash
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

fn bundle<'a>(change: &'a Change, id: &str) -> Result<&'a str, Status> {
    change
        .wrapped
        .as_ref()
        .and_then(|map| map.get(id))
        .map(String::as_str)
        .filter(|s| (40..=65536).contains(&s.len()))
        .ok_or(Status::BAD_REQUEST)
}

fn handle(
    db: &mut Connection,
    share: &str,
    digest: &str,
    original: &str,
    change: Option<Change>,
) -> Result<Response, Status> {
    let tx = db
        .transaction_with_behavior(TransactionBehavior::Immediate)
        .map_err(internal)?;
    // Serialize changes with ownership transfers on the console connection.
    web::check_device(&tx, share, digest)?;
    let hash = web::effective(&tx, share, original).map_err(internal)?;
    let owner = bool::from(hash.as_bytes().ct_eq(digest.as_bytes()));
    let (epoch, version) = state(&tx, share).map_err(internal)?;
    if let Some(c) = change {
        if !valid_id(&c.id) {
            return Err(Status::BAD_REQUEST);
        }
        let mut rotate = false;
        if c.action == "claim" {
            let device = c
                .device
                .filter(|d| valid_hash(d))
                .ok_or(Status::BAD_REQUEST)?;
            // Only the first claimant can bind a device to this invitation. A device
            // already bound elsewhere gets the same 403 as a used or expired ticket, so
            // a ticket holder cannot probe which device hashes are members anywhere.
            let changed = tx
                .execute(
                    "UPDATE members_v1 SET device=?1,ticket=NULL
                WHERE share=?2 AND id=?3 AND ticket=?4 AND expires>unixepoch() AND device IS NULL",
                    params![device, share, c.id, digest],
                )
                .map_err(|err| match conflict(err) {
                    Status::CONFLICT => Status::FORBIDDEN,
                    status => status,
                })?;
            if changed == 0 {
                return Err(Status::FORBIDDEN);
            }
        } else {
            if !owner {
                return Err(Status::FORBIDDEN);
            }
            if c.version != Some(version) {
                return Err(Status::PRECONDITION_FAILED);
            }
            let role = || {
                c.role
                    .as_deref()
                    .filter(|v| matches!(*v, "viewer" | "editor"))
                    .ok_or(Status::BAD_REQUEST)
            };
            match c.action.as_str() {
                "invite" => {
                    // Unclaimed, expired tickets never received the folder keys.
                    tx.execute(
                        "DELETE FROM members_v1 WHERE share=?1 AND device IS NULL AND expires<=unixepoch()",
                        [share],
                    )
                    .map_err(internal)?;
                    // Reserve space to rotate once per device, including pending invites.
                    // The owner sends one base64 key bundle per survivor in a 1 MiB request.
                    let count: i64 = tx
                        .query_row(
                            "SELECT COUNT(*) FROM members_v1 WHERE share=?1",
                            [share],
                            |row| row.get(0),
                        )
                        .map_err(internal)?;
                    let devices = count + 1;
                    let last_epoch = epoch + devices;
                    if last_epoch > 1024
                        || devices * (128 + 48 * (last_epoch + 1)) + 256 > 1024 * 1024
                    {
                        return Err(Status::PAYLOAD_TOO_LARGE);
                    }
                    let label = c
                        .label
                        .as_deref()
                        .filter(|v| {
                            !v.trim().is_empty()
                                && v.len() <= 100
                                && !v.chars().any(|c| c.is_control() || bidi_control(c))
                        })
                        .ok_or(Status::BAD_REQUEST)?;
                    let ticket = c
                        .ticket
                        .as_deref()
                        .filter(|v| valid_hash(v))
                        .ok_or(Status::BAD_REQUEST)?;
                    let hours = c.lifetime_hours.unwrap_or(24);
                    if !(1..=720).contains(&hours) {
                        return Err(Status::BAD_REQUEST);
                    }
                    tx.execute(
                        "INSERT INTO members_v1(share,id,label,role,ticket,expires,wrapped)
                         VALUES(?1,?2,?3,?4,?5,unixepoch()+?6,?7)",
                        params![
                            share,
                            c.id,
                            label,
                            role()?,
                            ticket,
                            hours * 3600,
                            bundle(&c, &c.id)?
                        ],
                    )
                    .map_err(conflict)?;
                }
                "role" => {
                    if tx
                        .execute(
                            "UPDATE members_v1 SET role=?1 WHERE share=?2 AND id=?3",
                            params![role()?, share, c.id],
                        )
                        .map_err(internal)?
                        == 0
                    {
                        return Err(Status::NOT_FOUND);
                    }
                }
                "revoke" => {
                    if tx
                        .execute(
                            "DELETE FROM members_v1 WHERE share=?1 AND id=?2",
                            params![share, c.id],
                        )
                        .map_err(internal)?
                        == 0
                    {
                        return Err(Status::NOT_FOUND);
                    }
                    // Never commit a rotation missing an active or pending member's new envelope.
                    let mut stmt = tx
                        .prepare("SELECT id FROM members_v1 WHERE share=?1")
                        .map_err(internal)?;
                    for row in stmt
                        .query_map([share], |r| r.get::<_, String>(0))
                        .map_err(internal)?
                    {
                        let id = row.map_err(internal)?;
                        tx.execute(
                            "UPDATE members_v1 SET wrapped=?1 WHERE share=?2 AND id=?3",
                            params![bundle(&c, &id)?, share, id],
                        )
                        .map_err(internal)?;
                    }
                    rotate = true;
                }
                _ => return Err(Status::BAD_REQUEST),
            }
        }
        tx.execute(
            "INSERT OR REPLACE INTO groups_v1 VALUES(?1,?2,?3)",
            params![share, epoch + i64::from(rotate), version + 1],
        )
        .map_err(internal)?;
        tx.commit().map_err(internal)?;
        return Ok(Status::NO_CONTENT.into_response());
    }
    let mut members = Vec::new();
    let (id, wrapped, role) = if owner {
        let mut stmt=tx.prepare("SELECT id,label,role,device IS NULL,expires FROM members_v1 WHERE share=?1 ORDER BY label,id").map_err(internal)?;
        members = stmt
            .query_map([share], |r| {
                Ok(Member {
                    id: r.get(0)?,
                    label: r.get(1)?,
                    role: r.get(2)?,
                    pending: r.get(3)?,
                    expires: r.get(4)?,
                })
            })
            .map_err(internal)?
            .collect::<rusqlite::Result<_>>()
            .map_err(internal)?;
        (None, None, "owner".to_owned())
    } else {
        tx.query_row(
            "SELECT id,wrapped,role FROM members_v1 WHERE share=?1 AND device=?2",
            params![share, digest],
            |r| Ok((Some(r.get(0)?), Some(r.get(1)?), r.get(2)?)),
        )
        .optional()
        .map_err(internal)?
        .ok_or(Status::FORBIDDEN)?
    };
    let head = tx
        .query_row(
            "SELECT id FROM ops WHERE share=?1 ORDER BY seq DESC LIMIT 1",
            [share],
            |r| r.get(0),
        )
        .optional()
        .map_err(internal)?
        .unwrap_or_else(|| "start".to_owned());
    Ok(Json(Report {
        epoch,
        version,
        head,
        members,
        wrapped,
        id,
        role,
    })
    .into_response())
}

async fn request(
    server: Arc<Server>,
    share: String,
    headers: HeaderMap,
    change: Option<Change>,
) -> Result<Response, Status> {
    if !valid_id(&share) {
        return Err(Status::BAD_REQUEST);
    }
    let digest = credential(&headers)?;
    tokio::task::spawn_blocking(move || {
        let (mut db, grants) = server.lock()?;
        let root = grants
            .iter()
            .find(|g| g.share == share && g.owner)
            .ok_or(Status::FORBIDDEN)?;
        handle(&mut db, &share, &digest, &root.token_hash, change)
    })
    .await
    .map_err(|_| Status::INTERNAL_SERVER_ERROR)?
}

pub async fn list(
    State(server): State<Arc<Server>>,
    Path(share): Path<String>,
    headers: HeaderMap,
) -> Result<Response, Status> {
    request(server, share, headers, None).await
}
pub async fn modify(
    State(server): State<Arc<Server>>,
    Path(share): Path<String>,
    headers: HeaderMap,
    Json(change): Json<Change>,
) -> Result<Response, Status> {
    request(server, share, headers, Some(change)).await
}
