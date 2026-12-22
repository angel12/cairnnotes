//! Cairn v1 development server. The append-only log contains opaque client envelopes.
mod access;
mod admin;
mod backup;
mod ink;
mod limits;
mod live;
mod membership;
mod operations;
mod pairing;
mod retention;
mod retire;
mod socket;
mod stats;
mod storage;
#[cfg(test)]
mod tests;
mod web;
use axum::{
    Router,
    body::Bytes,
    extract::{DefaultBodyLimit, Path, State},
    http::{
        HeaderMap, HeaderValue, StatusCode as Status,
        header::{AUTHORIZATION, CACHE_CONTROL},
    },
    response::{IntoResponse, Response},
    routing::{get, put},
};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    sync::{Arc, Mutex},
    time::SystemTime,
};
use subtle::ConstantTimeEq;

#[derive(Debug, Clone, PartialEq, Eq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Grant {
    share: String,
    token_hash: String,
    write: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    folder_only: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    owner: bool,
}

/// A request failure. Most are a bare status; a stale epoch also tells the
/// client which epoch to send next.
#[derive(Debug)]
enum Failure {
    Status(Status),
    StaleEpoch(i64),
}

impl Failure {
    fn status(self) -> Status {
        match self {
            Self::Status(status) => status,
            Self::StaleEpoch(_) => Status::PRECONDITION_FAILED,
        }
    }
}

impl From<Status> for Failure {
    fn from(status: Status) -> Self {
        Self::Status(status)
    }
}

impl IntoResponse for Failure {
    fn into_response(self) -> Response {
        match self {
            Self::Status(status) => status.into_response(),
            Self::StaleEpoch(epoch) => (
                Status::PRECONDITION_FAILED,
                axum::Json(serde_json::json!({
                    "error": "stale_epoch",
                    "epoch": epoch,
                    "hint": "Send X-Cairn-Epoch with the current epoch from GET /v1/shares/{share}/members",
                })),
            )
                .into_response(),
        }
    }
}

/// Identifies one version of the grants file. Atomic replacement changes the
/// inode; an in-place rewrite changes the modification time or length.
#[derive(Clone, PartialEq, Eq)]
struct Stamp {
    modified: Option<SystemTime>,
    len: u64,
    #[cfg(unix)]
    inode: (u64, u64, i64, i64),
}

impl Stamp {
    fn of(config: &std::path::Path) -> std::io::Result<Self> {
        let meta = std::fs::metadata(config)?;
        Ok(Self {
            modified: meta.modified().ok(),
            len: meta.len(),
            #[cfg(unix)]
            inode: {
                use std::os::unix::fs::MetadataExt;
                (meta.dev(), meta.ino(), meta.ctime(), meta.ctime_nsec())
            },
        })
    }
}

struct Server {
    config: std::path::PathBuf,
    grants: Mutex<Option<(Stamp, Arc<Vec<Grant>>)>>,
    db: Mutex<Connection>,
    /// Set when the grants file was re-read, so pairings of removed grants are pruned.
    prune_pairings: std::sync::atomic::AtomicBool,
    ink: ink::Store,
    presence: live::Presence,
    events: socket::Events,
    /// Requests admitted at once across all share routes, HTTP and socket commands alike.
    slots: Arc<tokio::sync::Semaphore>,
    /// Requests admitted at once per credential digest.
    requests: limits::Keyed,
    /// How long an admitted request may take to send its body.
    body_timeout: std::time::Duration,
}

/// Whether `value` is exactly `len` lowercase hexadecimal digits.
fn valid_hex(value: &str, len: usize) -> bool {
    value.len() == len
        && value
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

fn valid_id(id: &str) -> bool {
    valid_hex(id, 32)
}

fn load_grants(config: &std::path::Path) -> Result<Vec<Grant>, Box<dyn std::error::Error>> {
    parse_grants(&std::fs::read(config)?)
}

/// Parses and validates grants exactly as the server does on every request.
fn parse_grants(bytes: &[u8]) -> Result<Vec<Grant>, Box<dyn std::error::Error>> {
    let grants: Vec<Grant> = serde_json::from_slice(bytes)?;
    let mut seen = HashSet::new();
    if grants.iter().any(|g| {
        (g.owner
            && (!g.folder_only
                || !g.write
                || grants.iter().filter(|other| other.share == g.share).count() != 1))
            || !valid_id(&g.share)
            || g.token_hash.len() != 64
            || !g
                .token_hash
                .bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
            || !seen.insert(&g.token_hash)
    }) {
        return Err(
            "Expected 32 lowercase hex share IDs and unique 64 lowercase hex SHA-256 token hashes"
                .into(),
        );
    }
    Ok(grants)
}

fn credential(headers: &HeaderMap) -> Result<String, Status> {
    let token = headers
        .get(AUTHORIZATION)
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.strip_prefix("Bearer "))
        .ok_or(Status::UNAUTHORIZED)?;
    Ok(crate::backup::hex(&Sha256::digest(token.as_bytes())))
}

impl Server {
    fn new(config: std::path::PathBuf, db: Connection) -> Self {
        Self {
            config,
            grants: Mutex::new(None),
            db: Mutex::new(db),
            prune_pairings: std::sync::atomic::AtomicBool::new(true),
            ink: ink::Store::default(),
            presence: live::Presence::default(),
            events: socket::Events::new(),
            slots: Arc::new(tokio::sync::Semaphore::new(IN_FLIGHT)),
            requests: limits::Keyed::default(),
            body_timeout: BODY_TIMEOUT,
        }
    }

    /// Whether `digest` could be authorized for `share` at all: a grant, a paired
    /// device, the folder owner, or a member or pending invitation. Admission uses
    /// it to refuse strangers before they hold a slot or send a body; `authorize`
    /// still makes the real decision, so this may only ever err towards `true`.
    fn known(&self, share: &str, digest: &str) -> Result<bool, Status> {
        let grants = self.grants()?;
        let same = |hash: &str| bool::from(hash.as_bytes().ct_eq(digest.as_bytes()));
        let owner = grants.iter().find(|g| g.share == share && g.owner);
        if owner.is_none()
            && grants
                .iter()
                .any(|g| g.share == share && same(&g.token_hash))
        {
            return Ok(true);
        }
        let db = self.db.lock().map_err(|_| Status::INTERNAL_SERVER_ERROR)?;
        let found = match owner {
            Some(owner) => {
                same(&web::effective(&db, share, &owner.token_hash).map_err(operations::sqlite_status)?)
                    || db
                        .query_row(
                            "SELECT EXISTS(SELECT 1 FROM members_v1 WHERE share=?1 AND (device=?2 OR ticket=?2))",
                            params![share, digest],
                            |row| row.get(0),
                        )
                        .map_err(operations::sqlite_status)?
            }
            None => db
                .query_row(
                    "SELECT EXISTS(SELECT 1 FROM private_pairings WHERE share=?1 AND device=?2)",
                    params![share, digest],
                    |row| row.get(0),
                )
                .map_err(operations::sqlite_status)?,
        };
        Ok(found)
    }

    /// The current grants, re-read only when the file changes. Runs before the
    /// database lock so floods of requests never hold it during file I/O.
    /// A missing or malformed file fails closed: a revoked credential must
    /// never keep working from a stale cache.
    fn grants(&self) -> Result<Arc<Vec<Grant>>, Status> {
        fn unavailable<E>(_: E) -> Status {
            Status::SERVICE_UNAVAILABLE
        }
        let mut cache = self
            .grants
            .lock()
            .map_err(|_| Status::INTERNAL_SERVER_ERROR)?;
        for _ in 0..3 {
            let stamp = Stamp::of(&self.config).map_err(unavailable)?;
            if let Some((cached, grants)) = cache.as_ref()
                && *cached == stamp
            {
                return Ok(grants.clone());
            }
            *cache = None;
            let grants = Arc::new(load_grants(&self.config).map_err(unavailable)?);
            // Only grants read from an unchanged file are trusted; a write that
            // raced the read may have returned the file before a revocation.
            if Stamp::of(&self.config).map_err(unavailable)? == stamp {
                *cache = Some((stamp, grants.clone()));
                self.prune_pairings
                    .store(true, std::sync::atomic::Ordering::SeqCst);
                return Ok(grants);
            }
        }
        Err(Status::SERVICE_UNAVAILABLE)
    }

    /// Takes the database lock with grants that are current as of acquiring it.
    /// Reading grants first keeps file I/O outside the lock; re-checking after
    /// is a cheap stat, so a request queued behind the lock never authorizes
    /// against grants revoked while it waited.
    fn lock(&self) -> Result<(std::sync::MutexGuard<'_, Connection>, Arc<Vec<Grant>>), Status> {
        self.grants()?;
        let db = self.db.lock().map_err(|_| Status::INTERNAL_SERVER_ERROR)?;
        let grants = self.grants()?;
        // Pairings of a revoked grant are deleted, so restoring the grant cannot revive them.
        if self
            .prune_pairings
            .swap(false, std::sync::atomic::Ordering::SeqCst)
            && let Err(err) = pairing::prune(&db, &grants, admin::now())
        {
            self.prune_pairings
                .store(true, std::sync::atomic::Ordering::SeqCst);
            eprintln!("Pruning private pairings failed: {err}");
        }
        Ok((db, grants))
    }

    fn authorize(
        db: &Connection,
        grants: &[Grant],
        headers: &HeaderMap,
        share: &str,
        writing: bool,
    ) -> Result<&'static str, Failure> {
        let digest = credential(headers)?;
        web::check_device(db, share, &digest)?;
        if let Some(owner) = grants.iter().find(|g| g.share == share && g.owner) {
            if headers.get("x-cairn-scope").and_then(|v| v.to_str().ok()) != Some("folder") {
                return Err(Status::FORBIDDEN.into());
            }
            let owner_hash =
                web::effective(db, share, &owner.token_hash).map_err(operations::sqlite_status)?;
            let is_owner = bool::from(owner_hash.as_bytes().ct_eq(digest.as_bytes()));
            if headers.contains_key("x-cairn-checkpoint") && !is_owner {
                return Err(Status::FORBIDDEN.into());
            }
            let role = membership::access(db, share, &digest, headers, is_owner)?;
            if writing && role != "editor" {
                return Err(Status::FORBIDDEN.into());
            }
            return Ok(role);
        }
        let find = |hash: &str| {
            grants.iter().find(|g| {
                g.share == share && bool::from(g.token_hash.as_bytes().ct_eq(hash.as_bytes()))
            })
        };
        let grant = if let Some(grant) = find(&digest) {
            grant
        } else {
            let parent = pairing::authenticate(db, share, &digest, admin::now())
                .map_err(operations::sqlite_status)?
                .ok_or(Status::FORBIDDEN)?;
            web::check_device(db, share, &parent)?;
            let grant = find(&parent)
                .filter(|g| pairing::can_pair(g))
                .ok_or(Status::FORBIDDEN)?;
            pairing::claim(db, share, &digest).map_err(operations::sqlite_status)?;
            grant
        };
        if writing && !grant.write {
            return Err(Status::FORBIDDEN.into());
        }
        if grant.folder_only
            && headers.get("x-cairn-scope").and_then(|v| v.to_str().ok()) != Some("folder")
        {
            return Err(Status::FORBIDDEN.into());
        }
        Ok(if grant.write { "editor" } else { "viewer" })
    }

    async fn run(
        self: Arc<Self>,
        headers: HeaderMap,
        share: String,
        writing: bool,
        work: impl FnOnce(&mut Connection, String) -> rusqlite::Result<Response> + Send + 'static,
    ) -> Result<Response, Failure> {
        if !valid_id(&share) {
            return Err(Status::BAD_REQUEST.into());
        }
        tokio::task::spawn_blocking(move || {
            let (mut db, grants) = self.lock()?;
            let role = Self::authorize(&db, &grants, &headers, &share, writing)?;
            if writing || !headers.contains_key("x-cairn-retention") {
                storage::log_tracking(storage::record_access(
                    &db,
                    &share,
                    &credential(&headers)?,
                    storage::Capability::from_headers(&headers),
                    None,
                    1,
                ));
            }
            let mut response = work(&mut db, share).map_err(operations::sqlite_status)?;
            response
                .headers_mut()
                .insert("x-cairn-role", axum::http::HeaderValue::from_static(role));
            response.headers_mut().insert(
                "x-cairn-retention",
                axum::http::HeaderValue::from_static("1"),
            );
            Ok(response)
        })
        .await
        .map_err(|_| Status::INTERNAL_SERVER_ERROR)?
    }
}

/// Every response carries client data or authorization state; no shared cache
/// may store or replay one.
async fn no_store(mut response: Response) -> Response {
    response
        .headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

/// Liveness and readiness: the grants file parses and the database answers.
async fn health(State(server): State<Arc<Server>>) -> Response {
    tokio::task::spawn_blocking(move || {
        // `lock` rather than `grants`: a probe that is first to see a removed
        // grant must also delete its pairings, or a later restore revives them.
        let ready = server.lock().is_ok_and(|(db, _)| {
            // Touch the application tables, not just the SQL engine.
            db.query_row(
                "SELECT EXISTS(SELECT 1 FROM ops), EXISTS(SELECT 1 FROM members_v1)",
                [],
                |_| Ok(()),
            )
            .is_ok()
        });
        if ready {
            Status::OK
        } else {
            Status::SERVICE_UNAVAILABLE
        }
    })
    .await
    .map(|status| {
        if status == Status::OK {
            (status, "ok\n").into_response()
        } else {
            status.into_response()
        }
    })
    .unwrap_or_else(|_| Status::SERVICE_UNAVAILABLE.into_response())
}

/// `cairn-server --healthcheck` probes `/healthz` on the local port, for
/// container health checks in images without an HTTP client.
fn healthcheck() -> Result<(), Box<dyn std::error::Error>> {
    use std::io::{Read, Write};
    let port = std::env::var("CAIRN_PORT")
        .unwrap_or_else(|_| "47392".into())
        .parse::<u16>()?;
    let timeout = std::time::Duration::from_secs(3);
    let mut stream = std::net::TcpStream::connect_timeout(
        &(std::net::Ipv4Addr::LOCALHOST, port).into(),
        timeout,
    )?;
    stream.set_read_timeout(Some(timeout))?;
    stream.set_write_timeout(Some(timeout))?;
    stream.write_all(b"GET /healthz HTTP/1.0\r\nHost: localhost\r\n\r\n")?;
    let mut reply = Vec::new();
    stream.take(64).read_to_end(&mut reply)?;
    if reply.starts_with(b"HTTP/1.0 200") || reply.starts_with(b"HTTP/1.1 200") {
        Ok(())
    } else {
        Err("Server is not ready".into())
    }
}

fn upload_epoch(headers: &HeaderMap) -> Result<Option<u32>, Status> {
    headers
        .get("x-cairn-epoch")
        .map(|v| {
            v.to_str()
                .ok()
                .and_then(|s| s.parse().ok())
                .ok_or(Status::BAD_REQUEST)
        })
        .transpose()
}

fn valid_envelope(body: &[u8], epoch: Option<u32>) -> bool {
    (28..=1024 * 1024).contains(&body.len())
        && epoch.is_none_or(|e| body.len() >= 32 && body.starts_with(&e.to_be_bytes()))
}

async fn append(
    State(server): State<Arc<Server>>,
    Path((share, id)): Path<(String, String)>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, Failure> {
    if !valid_id(&id) || !valid_envelope(&body, upload_epoch(&headers)?) {
        return Err(Status::BAD_REQUEST.into());
    }
    let expected = headers
        .get("x-cairn-expected")
        .map(|h| {
            h.to_str()
                .map(str::to_owned)
                .map_err(|_| Status::BAD_REQUEST)
        })
        .transpose()?;
    let anchor = headers
        .get("x-cairn-after")
        .map(|h| {
            h.to_str()
                .map(str::to_owned)
                .map_err(|_| Status::BAD_REQUEST)
        })
        .transpose()?;
    let supports_checkpoint = headers.get("x-cairn-retention").is_some_and(|h| h == "1");
    let checkpoint = headers
        .get("x-cairn-checkpoint")
        .map(|value| {
            let base = value.to_str().map_err(|_| Status::BAD_REQUEST)?;
            if !valid_id(base) || expected.is_none() {
                return Err(Status::BAD_REQUEST);
            }
            Ok(base.to_owned())
        })
        .transpose()?;
    server
        .run(headers, share, true, move |db, share| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            // Older clients might reuse parts predating the checkpoint, which
            // would invalidate future restores after a prefix is pruned.
            if !supports_checkpoint
                && (checkpoint.is_some()
                    || tx.query_row(
                        "SELECT EXISTS(SELECT 1 FROM checkpoints_v1 WHERE share=?1)",
                        [&share],
                        |row| row.get::<_, bool>(0),
                    )?)
            {
                return Ok(Status::UPGRADE_REQUIRED.into_response());
            }
            if let Some(anchor) = anchor
                && tx
                    .query_row(
                        "SELECT 1 FROM ops WHERE share=?1 AND id=?2",
                        params![share, anchor],
                        |_| Ok(()),
                    )
                    .optional()?
                    .is_none()
            {
                return Ok(Status::CONFLICT.into_response());
            }
            let previous = tx
                .query_row(
                    "SELECT seq, envelope = ?3 FROM ops WHERE share=?1 AND id=?2",
                    params![share, id, body.as_ref()],
                    |row| Ok((row.get::<_, i64>(0)?, row.get::<_, bool>(1)?)),
                )
                .optional()?;
            // A snapshot can only become visible if its preview still describes the log.
            // A lost acknowledgment may replay an already committed operation.
            if previous.is_none()
                && let Some(expected) = expected
            {
                let last: Option<String> = tx
                    .query_row(
                        "SELECT id FROM ops WHERE share=?1 ORDER BY seq DESC LIMIT 1",
                        [&share],
                        |row| row.get(0),
                    )
                    .optional()?;
                if last.as_deref().unwrap_or("start") != expected {
                    return Ok(Status::PRECONDITION_FAILED.into_response());
                }
            }
            let seq = match previous {
                Some((_, false)) => return Ok(Status::CONFLICT.into_response()),
                Some((seq, true)) => seq,
                None => tx.query_row(
                    "INSERT INTO ops(share,id,seq,envelope)
                 VALUES(?1,?2,(SELECT COALESCE(MAX(seq),0)+1 FROM ops WHERE share=?1),?3)
                 RETURNING seq",
                    params![share, id, body.as_ref()],
                    |row| row.get(0),
                )?,
            };
            if let Some(base) = checkpoint {
                if previous.is_some() {
                    // Retrying a committed ID must never create or change its boundary.
                    return Ok(seq.to_string().into_response());
                }
                let rows = tx.execute(
                    "INSERT INTO checkpoints_v1(share,base,snapshot,created)
                     SELECT share,id,?3,unixepoch() FROM ops WHERE share=?1 AND id=?2 AND seq<?4",
                    params![share, base, id, seq],
                )?;
                if rows != 1 {
                    return Ok(Status::CONFLICT.into_response());
                }
            }
            tx.commit()?;
            Ok(seq.to_string().into_response())
        })
        .await
}

// Leave room under the default reverse proxy's 2 MB request limit.
const UPLOAD_BYTES: usize = 1792 * 1024;

fn parse_parts(mut body: &[u8], epoch: Option<u32>) -> Result<Vec<(&str, &[u8])>, Status> {
    let mut parts = Vec::new();
    let mut ids = HashSet::new();
    while !body.is_empty() {
        if parts.len() == BATCH_RECORDS as usize {
            return Err(Status::BAD_REQUEST);
        }
        let (raw_id, rest) = body.split_at_checked(32).ok_or(Status::BAD_REQUEST)?;
        let id = std::str::from_utf8(raw_id).map_err(|_| Status::BAD_REQUEST)?;
        let (size, rest) = rest.split_first_chunk::<4>().ok_or(Status::BAD_REQUEST)?;
        let (data, rest) = rest
            .split_at_checked(u32::from_be_bytes(*size) as usize)
            .ok_or(Status::BAD_REQUEST)?;
        if !valid_id(id) || !ids.insert(id) || !valid_envelope(data, epoch) {
            return Err(Status::BAD_REQUEST);
        }
        parts.push((id, data));
        body = rest;
    }
    if parts.is_empty() {
        return Err(Status::BAD_REQUEST);
    }
    Ok(parts)
}

async fn append_parts(
    State(server): State<Arc<Server>>,
    Path(share): Path<String>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, Failure> {
    if !headers.get("x-cairn-retention").is_some_and(|h| h == "1")
        || headers.contains_key("x-cairn-expected")
        || headers.contains_key("x-cairn-checkpoint")
    {
        return Err(Status::BAD_REQUEST.into());
    }
    let epoch = upload_epoch(&headers)?;
    let anchor = headers.get("x-cairn-after").cloned();
    server
        .run(headers, share, true, move |db, share| {
            let Ok(parts) = parse_parts(&body, epoch) else {
                return Ok(Status::BAD_REQUEST.into_response());
            };
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            if let Some(anchor) = anchor {
                let Ok(id) = anchor.to_str() else {
                    return Ok(Status::BAD_REQUEST.into_response());
                };
                if !tx.query_row(
                    "SELECT EXISTS(SELECT 1 FROM ops WHERE share=?1 AND id=?2)",
                    params![share, id],
                    |r| r.get::<_, bool>(0),
                )? {
                    return Ok(Status::CONFLICT.into_response());
                }
            }

            // A retry must match a contiguous run byte-for-byte. Never mix replayed
            // operations with new ones, even if a later frame would otherwise fit.
            let mut first = 0;
            let mut replay = false;
            for (offset, (id, data)) in parts.into_iter().enumerate() {
                let prior = tx
                    .query_row(
                        "SELECT seq,envelope=?3 FROM ops WHERE share=?1 AND id=?2",
                        params![share, id, data],
                        |r| Ok((r.get::<_, i64>(0)?, r.get::<_, bool>(1)?)),
                    )
                    .optional()?;
                if offset == 0 {
                    replay = prior.is_some();
                }
                let seq = match prior {
                    Some((seq, true)) if replay => seq,
                    None if !replay => tx.query_row(
                        "INSERT INTO ops(share,id,seq,envelope)
                    VALUES(?1,?2,(SELECT COALESCE(MAX(seq),0)+1 FROM ops WHERE share=?1),?3)
                    RETURNING seq",
                        params![share, id, data],
                        |r| r.get(0),
                    )?,
                    _ => return Ok(Status::CONFLICT.into_response()),
                };
                if offset == 0 {
                    first = seq;
                }
                if first.checked_add(offset as i64) != Some(seq) {
                    return Ok(Status::CONFLICT.into_response());
                }
            }
            tx.commit()?;
            Ok(first.to_string().into_response())
        })
        .await
}

// Bound both the time spent under the database lock and response memory.
// Each frame is a 32-byte operation ID, big-endian sequence and length,
// followed by the exact ciphertext accepted by PUT.
const BATCH_BYTES: usize = 2 * 1024 * 1024;
const BATCH_RECORDS: i64 = 64;

fn next_batch(db: &Connection, share: &str, after: i64) -> rusqlite::Result<Response> {
    let mut query = db.prepare(
        "SELECT id,seq,envelope FROM ops WHERE share=?1 AND seq>?2 ORDER BY seq LIMIT ?3",
    )?;
    let mut rows = query.query(params![share, after, BATCH_RECORDS])?;
    let mut body = Vec::new();
    let mut base = None;
    while let Some(row) = rows.next()? {
        let id: String = row.get(0)?;
        let seq: i64 = row.get(1)?;
        let rusqlite::types::ValueRef::Blob(data) = row.get_ref(2)? else {
            return Ok(Status::INTERNAL_SERVER_ERROR.into_response());
        };
        if !valid_id(&id) || !(28..=1024 * 1024).contains(&data.len()) {
            return Ok(Status::INTERNAL_SERVER_ERROR.into_response());
        }
        if body.len() + 44 + data.len() > BATCH_BYTES {
            break;
        }
        if body.is_empty() && after == 0 && seq > 1 {
            base = Some(seq);
        }
        body.extend_from_slice(id.as_bytes());
        body.extend_from_slice(&seq.to_be_bytes());
        body.extend_from_slice(&(data.len() as u32).to_be_bytes());
        body.extend_from_slice(data);
    }
    if body.is_empty() {
        return Ok((Status::NO_CONTENT, [("cache-control", "no-store")]).into_response());
    }
    let mut response = (
        [("x-cairn-batch", "1"), ("cache-control", "no-store")],
        body,
    )
        .into_response();
    if let Some(seq) = base {
        response.headers_mut().insert("x-cairn-base", seq.into());
    }
    Ok(response)
}

// The previous operation ID anchors a cursor even when a backup has lost a suffix.
async fn next(
    State(server): State<Arc<Server>>,
    Path((share, cursor)): Path<(String, String)>,
    headers: HeaderMap,
) -> Result<Response, Failure> {
    if cursor != "start" && !valid_id(&cursor) {
        return Err(Status::BAD_REQUEST.into());
    }
    let batch = headers.get("x-cairn-batch").is_some_and(|h| h == "1");
    let capability = storage::Capability::from_headers(&headers);
    let digest = credential(&headers)?;
    let mut response = server.run(headers, share, false, move |db, share| {
        let after = if cursor == "start" { 0_i64 } else {
            let Some(seq) = db.query_row("SELECT seq FROM ops WHERE share=?1 AND id=?2",
                params![share,cursor], |row| row.get(0)).optional()? else {
                    return Ok(Status::CONFLICT.into_response());
                };
            seq
        };
        if batch {
            let response = next_batch(db, &share, after)?;
            let stride = if response.status() == Status::NO_CONTENT { 1 } else { storage::CURSOR_STRIDE };
            storage::log_tracking(storage::record_access(db, &share, &digest, capability, Some(after), stride));
            return Ok(response);
        }
        let entry = db.query_row("SELECT id,seq,envelope FROM ops WHERE share=?1 AND seq>?2 ORDER BY seq LIMIT 1",
            params![share,after], |row| Ok((row.get::<_,String>(0)?,row.get::<_,i64>(1)?,row.get::<_,Vec<u8>>(2)?))).optional()?;
        // Mid-download, write the confirmed cursor only every CURSOR_STRIDE envelopes
        // instead of once per envelope; a caught-up client is always recorded.
        let stride = if entry.is_some() { storage::CURSOR_STRIDE } else { 1 };
        storage::log_tracking(storage::record_access(db, &share, &digest, capability, Some(after), stride));
        Ok(match entry {
            Some((id,seq,data)) => {
                let mut response = ([("x-cairn-id",id),("x-cairn-sequence",seq.to_string()),("cache-control","no-store".to_owned())],data).into_response();
                if after == 0 && seq > 1 {
                    response.headers_mut().insert("x-cairn-base", seq.into());
                }
                response
            },
            None => (Status::NO_CONTENT,[("cache-control","no-store")]).into_response(),
        })
    }).await?;
    response
        .headers_mut()
        .insert("x-cairn-upload-batch", HeaderValue::from_static("1"));
    Ok(response)
}

/// Requests admitted at once across all share routes. Every request runs on
/// one database connection, so a deeper queue only adds latency and memory;
/// beyond this the server sheds load with 503 instead of queueing.
const IN_FLIGHT: usize = 64;
/// Requests one credential may have admitted at once, so a single device or
/// token cannot hold every slot (for example with slow uploads).
const PER_CREDENTIAL: usize = 16;
/// How long an admitted request may take to send its body.
const BODY_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(20);
/// Largest body admission buffers; each route's own limit still applies after.
const MAX_BODY: usize = UPLOAD_BYTES;

/// Admits a share request in order of cost: a well-formed share and bearer
/// (headers only), a free per-credential and global slot, a credential the
/// share knows, and only then the body, which must arrive within
/// `BODY_TIMEOUT`. Strangers never hold a slot while sending a body.
async fn admit(
    State(server): State<Arc<Server>>,
    request: axum::extract::Request,
    next: axum::middleware::Next,
) -> Response {
    let share = request
        .uri()
        .path()
        .split('/')
        .nth(3)
        .unwrap_or_default()
        .to_owned();
    if !valid_id(&share) {
        return Status::BAD_REQUEST.into_response();
    }
    let digest = match credential(request.headers()) {
        Ok(digest) => digest,
        Err(status) => return status.into_response(),
    };
    let Some(_mine) = server.requests.try_acquire(&digest, PER_CREDENTIAL) else {
        return Status::TOO_MANY_REQUESTS.into_response();
    };
    let Ok(_slot) = server.slots.clone().try_acquire_owned() else {
        return Status::SERVICE_UNAVAILABLE.into_response();
    };
    let check = server.clone();
    match tokio::task::spawn_blocking(move || check.known(&share, &digest)).await {
        Ok(Ok(true)) => {}
        Ok(Ok(false)) => return Status::FORBIDDEN.into_response(),
        Ok(Err(status)) => return status.into_response(),
        Err(_) => return Status::INTERNAL_SERVER_ERROR.into_response(),
    }
    let (parts, body) = request.into_parts();
    let body = match tokio::time::timeout(server.body_timeout, axum::body::to_bytes(body, MAX_BODY))
        .await
    {
        Ok(Ok(body)) => body,
        Ok(Err(_)) => return Status::PAYLOAD_TOO_LARGE.into_response(),
        Err(_) => return Status::REQUEST_TIMEOUT.into_response(),
    };
    next.run(axum::extract::Request::from_parts(
        parts,
        axum::body::Body::from(body),
    ))
    .await
}

async fn pair_private_device(
    State(server): State<Arc<Server>>,
    Path((share, device)): Path<(String, String)>,
    headers: HeaderMap,
) -> Result<Status, Failure> {
    if !valid_id(&share) || !valid_hex(&device, 64) {
        return Err(Status::BAD_REQUEST.into());
    }
    tokio::task::spawn_blocking(move || {
        let (db, grants) = server.lock()?;
        let parent = credential(&headers)?;
        web::check_device(&db, &share, &parent)?;
        if !grants.iter().any(|g| {
            g.share == share
                && pairing::can_pair(g)
                && bool::from(g.token_hash.as_bytes().ct_eq(parent.as_bytes()))
        }) {
            return Err(Status::FORBIDDEN.into());
        }
        if grants.iter().any(|g| g.token_hash == device) {
            return Err(Status::CONFLICT.into());
        }
        pairing::register(&db, &share, &device, &parent, admin::now())
            .map_err(operations::sqlite_status)?
            .map_err(|_| Status::CONFLICT)?;
        Ok(Status::NO_CONTENT)
    })
    .await
    .map_err(|_| Status::INTERNAL_SERVER_ERROR)?
}

fn router(server: Arc<Server>) -> Router {
    Router::new()
        .route(
            "/v1/shares/{share}/members",
            get(membership::list).post(membership::modify),
        )
        .route(
            "/v1/shares/{share}/private-devices/{device}",
            put(pair_private_device),
        )
        .route("/v1/shares/{share}/ops/{id}", put(append))
        .route(
            "/v1/shares/{share}/parts",
            put(append_parts).layer(DefaultBodyLimit::max(UPLOAD_BYTES)),
        )
        .route(
            "/v1/shares/{share}/live/{room}/socket",
            get(socket::upgrade),
        )
        .route(
            "/v1/shares/{share}/live/{room}/ink",
            get(ink::read).put(ink::write),
        )
        .route("/v1/shares/{share}/next/{cursor}", get(next))
        .route(
            "/v1/shares/{share}/live/{room}",
            get(live::read)
                .put(live::append)
                .layer(DefaultBodyLimit::max(live::MAX_APPEND_BODY)),
        )
        .route(
            "/v1/shares/{share}/live/{room}/presence/{peer}",
            put(live::announce),
        )
        .route(
            "/v1/shares/{share}/live/{room}/retire",
            axum::routing::post(retire::retire),
        )
        .layer(axum::middleware::from_fn_with_state(server.clone(), admit))
        // Added after the limit so health probes are never shed.
        .route("/healthz", get(health))
        .layer(DefaultBodyLimit::max(1024 * 1024))
        .layer(axum::middleware::map_response(no_store))
        .with_state(server)
}

/// Grants hold token hashes; refuse to run from a file other local users can read.
fn private_grants(config: &std::path::Path) -> Result<(), Box<dyn std::error::Error>> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(config)?.permissions().mode();
        if mode & 0o077 != 0 {
            return Err(format!(
                "{} is readable or writable by group or others (mode {:o}); run chmod 600",
                config.display(),
                mode & 0o777
            )
            .into());
        }
    }
    Ok(())
}

/// Creates or migrates every table. Additive and idempotent; shared with `admin`.
fn initialize(db: &Connection) -> rusqlite::Result<()> {
    db.execute_batch(
        "PRAGMA synchronous=FULL;
        PRAGMA journal_size_limit=67108864;
        CREATE TABLE IF NOT EXISTS checkpoints_v1 (
          share TEXT NOT NULL, base TEXT NOT NULL, snapshot TEXT NOT NULL, created INTEGER NOT NULL,
          PRIMARY KEY(share,snapshot)
        ) STRICT;
        CREATE TABLE IF NOT EXISTS ops (
          share TEXT NOT NULL, id TEXT NOT NULL, seq INTEGER NOT NULL,
          envelope BLOB NOT NULL, PRIMARY KEY(share,seq), UNIQUE(share,id)
        ) STRICT;",
    )?;
    membership::initialize(db)?;
    live::initialize(db)?;
    storage::initialize(db)?;
    operations::initialize(db)?;
    pairing::initialize(db)?;
    web::initialize(db)
}

/// How long a request waits for an administrator's transaction before failing.
const BUSY_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);

/// Opens the server's database, creating it on first use, in WAL mode.
///
/// WAL lets a backup or another long read run without blocking writers. The mode
/// is stored in the file, so admin commands use it too.
fn open_database(path: &std::path::Path) -> rusqlite::Result<Connection> {
    let db = Connection::open(path)?;
    db.busy_timeout(BUSY_TIMEOUT)?;
    // Some network and shared filesystems cannot support WAL. Serve without it.
    match db.query_row("PRAGMA journal_mode=WAL", [], |r| r.get::<_, String>(0)) {
        Ok(mode) if mode == "wal" => {}
        Ok(mode) => eprintln!("WAL mode is unavailable (using {mode}); backups will delay writes"),
        Err(err) => eprintln!("WAL mode is unavailable ({err}); backups will delay writes"),
    }
    initialize(&db)?;
    Ok(db)
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args_os().skip(1);
    let first = args
        .next()
        .ok_or("Expected database path and grants.json, or admin")?;
    if first == "--healthcheck" {
        return healthcheck();
    }
    if first == "admin" {
        if let Err(err) = admin::main(args) {
            eprintln!("error: {err:#}");
            std::process::exit(1);
        }
        return Ok(());
    }
    let config = args.next().ok_or("Expected grants.json")?;
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()?;
    let result = runtime.block_on(serve(first.into(), config.into()));
    // A request still waiting on SQLite must not hold the process past the grace period.
    runtime.shutdown_timeout(std::time::Duration::from_secs(1));
    result
}

async fn serve(
    db_path: std::path::PathBuf,
    config: std::path::PathBuf,
) -> Result<(), Box<dyn std::error::Error>> {
    private_grants(&config)?;
    load_grants(&config)?;
    let db = open_database(&db_path)?;
    let monitoring = operations::routes(db_path.clone())?;
    let console = web::routes(db_path.clone(), config.clone())?;
    let server = Arc::new(Server::new(config, db));
    let sweep = Arc::downgrade(&server);
    tokio::spawn(async move {
        while let Some(server) = sweep.upgrade() {
            server.ink.expire();
            drop(server);
            tokio::time::sleep(std::time::Duration::from_secs(1)).await;
        }
    });
    let app = router(server)
        .merge(console)
        .merge(monitoring)
        .layer(axum::middleware::from_fn(operations::observe));
    let port = std::env::var("CAIRN_PORT")
        .unwrap_or_else(|_| "47392".into())
        .parse::<u16>()?;
    let bind = std::env::var("CAIRN_BIND").unwrap_or_else(|_| "127.0.0.1".into());
    // SIGTERM (`docker stop`, systemd) and SIGINT stop the server gracefully. They are
    // registered before the address is printed, so a supervisor can signal at once.
    use tokio::signal::unix::{SignalKind, signal};
    let mut terminate = signal(SignalKind::terminate())?;
    let mut interrupt = signal(SignalKind::interrupt())?;
    let listener = tokio::net::TcpListener::bind((bind.as_str(), port)).await?;
    println!("http://{}", listener.local_addr()?);
    let (stopping, mut stopped) = tokio::sync::watch::channel(false);
    // The peer address keys the console's sign-in limits.
    let serving = axum::serve(
        listener,
        app.into_make_service_with_connect_info::<std::net::SocketAddr>(),
    )
    .with_graceful_shutdown(async move {
        tokio::select! {
            _ = terminate.recv() => {}
            _ = interrupt.recv() => {}
        }
        eprintln!("Shutting down");
        let _ = stopping.send(true);
    });
    // Requests finish their SQLite transactions before the process exits. Long-lived
    // connections such as WebSockets get a short grace period, well inside Docker's
    // default 10 seconds before SIGKILL.
    tokio::select! {
        result = serving => result?,
        () = async {
            if stopped.wait_for(|stop| *stop).await.is_err() {
                std::future::pending::<()>().await;
            }
            tokio::time::sleep(SHUTDOWN_GRACE).await;
        } => eprintln!("Stopping with connections still open after {SHUTDOWN_GRACE:?}"),
    }
    // Leave a stopped server's data in the main file. Committed data is safe in the
    // write-ahead log either way, so a failure here only leaves that file behind.
    match Connection::open(&db_path).and_then(|db| {
        db.busy_timeout(std::time::Duration::from_secs(1))?;
        fold_wal(&db)
    }) {
        Ok(true) => {}
        Ok(false) => eprintln!(
            "The write-ahead log is still in use. Copy the database together with its -wal file."
        ),
        Err(err) => eprintln!("Could not fold the write-ahead log into the database: {err}"),
    }
    Ok(())
}

/// Moves the write-ahead log into the database file. False if a reader held on
/// to it, which `SQLite` reports as a result rather than an error.
fn fold_wal(db: &Connection) -> rusqlite::Result<bool> {
    db.query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |r| {
        r.get::<_, i64>(0).map(|busy| busy == 0)
    })
}

/// How long a stopping server waits for open connections to close.
const SHUTDOWN_GRACE: std::time::Duration = std::time::Duration::from_secs(5);
