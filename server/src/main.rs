//! Cairn v1 development server. The append-only log contains opaque client envelopes.
mod membership;
#[cfg(test)]
mod tests;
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
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    sync::{Arc, Mutex},
    time::SystemTime,
};
use subtle::ConstantTimeEq;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Grant {
    share: String,
    token_hash: String,
    write: bool,
    #[serde(default)]
    folder_only: bool,
    #[serde(default)]
    owner: bool,
}

/// A request failure. Most are a bare status; a stale epoch also tells the
/// client which epoch to send next.
#[derive(Debug)]
enum Failure {
    Status(Status),
    StaleEpoch(i64),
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
}

fn valid_id(id: &str) -> bool {
    id.len() == 32
        && id
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

fn load_grants(config: &std::path::Path) -> Result<Vec<Grant>, Box<dyn std::error::Error>> {
    let grants: Vec<Grant> = serde_json::from_slice(&std::fs::read(config)?)?;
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
    Ok(format!("{:x}", Sha256::digest(token.as_bytes())))
}

impl Server {
    fn new(config: std::path::PathBuf, db: Connection) -> Self {
        Self {
            config,
            grants: Mutex::new(None),
            db: Mutex::new(db),
        }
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
        Ok((db, self.grants()?))
    }

    fn authorize(
        db: &Connection,
        grants: &[Grant],
        headers: &HeaderMap,
        share: &str,
        writing: bool,
    ) -> Result<&'static str, Failure> {
        let digest = credential(headers)?;
        if let Some(owner) = grants.iter().find(|g| g.share == share && g.owner) {
            if headers.get("x-cairn-scope").and_then(|v| v.to_str().ok()) != Some("folder") {
                return Err(Status::FORBIDDEN.into());
            }
            let role = membership::access(
                db,
                share,
                &digest,
                headers,
                bool::from(owner.token_hash.as_bytes().ct_eq(digest.as_bytes())),
            )?;
            if writing && role != "editor" {
                return Err(Status::FORBIDDEN.into());
            }
            return Ok(role);
        }
        let grant = grants
            .iter()
            .find(|g| {
                g.share == share && bool::from(g.token_hash.as_bytes().ct_eq(digest.as_bytes()))
            })
            .ok_or(Status::FORBIDDEN)?;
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
            let mut response = work(&mut db, share).map_err(|err| {
                eprintln!("Storage error: {err}");
                Status::INTERNAL_SERVER_ERROR
            })?;
            response
                .headers_mut()
                .insert("x-cairn-role", axum::http::HeaderValue::from_static(role));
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
async fn health(State(server): State<Arc<Server>>) -> Status {
    tokio::task::spawn_blocking(move || {
        let ready = server.grants().is_ok()
            && server.db.lock().is_ok_and(|db| {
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
    .unwrap_or(Status::SERVICE_UNAVAILABLE)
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

async fn append(
    State(server): State<Arc<Server>>,
    Path((share, id)): Path<(String, String)>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, Failure> {
    if let Some(value) = headers.get("x-cairn-epoch") {
        let epoch = value
            .to_str()
            .ok()
            .and_then(|s| s.parse::<u32>().ok())
            .ok_or(Status::BAD_REQUEST)?;
        if body.len() < 32 || !body.starts_with(&epoch.to_be_bytes()) {
            return Err(Status::BAD_REQUEST.into());
        }
    }
    if !valid_id(&id) || body.len() < 28 {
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
    server
        .run(headers, share, true, move |db, share| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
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
            tx.commit()?;
            Ok(seq.to_string().into_response())
        })
        .await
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
    server.run(headers, share, false, move |db, share| {
        let after = if cursor == "start" { 0_i64 } else {
            let Some(seq) = db.query_row("SELECT seq FROM ops WHERE share=?1 AND id=?2",
                params![share,cursor], |row| row.get(0)).optional()? else {
                    return Ok(Status::CONFLICT.into_response());
                };
            seq
        };
        let entry = db.query_row("SELECT id,seq,envelope FROM ops WHERE share=?1 AND seq>?2 ORDER BY seq LIMIT 1",
            params![share,after], |row| Ok((row.get::<_,String>(0)?,row.get::<_,i64>(1)?,row.get::<_,Vec<u8>>(2)?))).optional()?;
        Ok(match entry {
            Some((id,seq,data)) => ([("x-cairn-id",id),("x-cairn-sequence",seq.to_string())],data).into_response(),
            None => Status::NO_CONTENT.into_response(),
        })
    }).await
}

/// Requests admitted at once across all share routes. Every request runs on
/// one database connection, so a deeper queue only adds latency and memory;
/// beyond this the server sheds load with 503 instead of queueing.
const IN_FLIGHT: usize = 64;

/// Admits a request only while a slot is free; holds it until the response.
async fn shed(
    State(slots): State<Arc<tokio::sync::Semaphore>>,
    request: axum::extract::Request,
    next: axum::middleware::Next,
) -> Response {
    match slots.try_acquire_owned() {
        Ok(_slot) => next.run(request).await,
        Err(_) => Status::SERVICE_UNAVAILABLE.into_response(),
    }
}

fn router(server: Arc<Server>) -> Router {
    limited_router(server, Arc::new(tokio::sync::Semaphore::new(IN_FLIGHT)))
}

fn limited_router(server: Arc<Server>, slots: Arc<tokio::sync::Semaphore>) -> Router {
    Router::new()
        .route(
            "/v1/shares/{share}/members",
            get(membership::list).post(membership::modify),
        )
        .route("/v1/shares/{share}/ops/{id}", put(append))
        .route("/v1/shares/{share}/next/{cursor}", get(next))
        .layer(axum::middleware::from_fn_with_state(slots, shed))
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

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    if std::env::args_os()
        .nth(1)
        .is_some_and(|arg| arg == "--healthcheck")
    {
        return healthcheck();
    }
    let mut args = std::env::args_os().skip(1);
    let db_path = args
        .next()
        .ok_or("Expected database path and grants.json")?;
    let config = args.next().ok_or("Expected grants.json")?;
    let config = std::path::PathBuf::from(config);
    load_grants(&config)?;
    private_grants(&config)?;
    let db = Connection::open(db_path)?;
    db.execute_batch(
        "PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS ops (
          share TEXT NOT NULL, id TEXT NOT NULL, seq INTEGER NOT NULL,
          envelope BLOB NOT NULL, PRIMARY KEY(share,seq), UNIQUE(share,id)
        ) STRICT;",
    )?;
    membership::initialize(&db)?;
    let app = router(Arc::new(Server::new(config, db)));
    let port = std::env::var("CAIRN_PORT")
        .unwrap_or_else(|_| "47392".into())
        .parse::<u16>()?;
    let bind = std::env::var("CAIRN_BIND").unwrap_or_else(|_| "127.0.0.1".into());
    let listener = tokio::net::TcpListener::bind((bind.as_str(), port)).await?;
    println!("http://{}", listener.local_addr()?);
    axum::serve(listener, app).await?;
    Ok(())
}
