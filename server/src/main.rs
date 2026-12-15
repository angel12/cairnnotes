//! Cairn v1 development server. The append-only log contains opaque client envelopes.
mod membership;
use axum::{
    Router,
    body::Bytes,
    extract::{DefaultBodyLimit, Path, State},
    http::{HeaderMap, StatusCode as Status, header::AUTHORIZATION},
    response::{IntoResponse, Response},
    routing::{get, put},
};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::Deserialize;
use sha2::{Digest, Sha256};
use std::{
    collections::HashSet,
    sync::{Arc, Mutex},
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

struct Server {
    config: std::path::PathBuf,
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
    fn authorize(
        &self,
        db: &Connection,
        headers: &HeaderMap,
        share: &str,
        writing: bool,
    ) -> Result<&'static str, Status> {
        let digest = credential(headers)?;
        // Re-open the atomically replaced file for every operation. A malformed
        // replacement must never leave a revoked credential working.
        let grants = load_grants(&self.config).map_err(|_| Status::SERVICE_UNAVAILABLE)?;
        if let Some(owner) = grants.iter().find(|g| g.share == share && g.owner) {
            if headers.get("x-cairn-scope").and_then(|v| v.to_str().ok()) != Some("folder") {
                return Err(Status::FORBIDDEN);
            }
            let role = membership::access(
                db,
                share,
                &digest,
                headers,
                bool::from(owner.token_hash.as_bytes().ct_eq(digest.as_bytes())),
            )?;
            if writing && role != "editor" {
                return Err(Status::FORBIDDEN);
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
            return Err(Status::FORBIDDEN);
        }
        if grant.folder_only
            && headers.get("x-cairn-scope").and_then(|v| v.to_str().ok()) != Some("folder")
        {
            return Err(Status::FORBIDDEN);
        }
        Ok(if grant.write { "editor" } else { "viewer" })
    }

    async fn run(
        self: Arc<Self>,
        headers: HeaderMap,
        share: String,
        writing: bool,
        work: impl FnOnce(&mut Connection, String) -> rusqlite::Result<Response> + Send + 'static,
    ) -> Result<Response, Status> {
        tokio::task::spawn_blocking(move || {
            let mut db = self.db.lock().map_err(|_| Status::INTERNAL_SERVER_ERROR)?;
            let role = self.authorize(&db, &headers, &share, writing)?;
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

async fn append(
    State(server): State<Arc<Server>>,
    Path((share, id)): Path<(String, String)>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, Status> {
    if let Some(value) = headers.get("x-cairn-epoch") {
        let epoch = value
            .to_str()
            .ok()
            .and_then(|s| s.parse::<u32>().ok())
            .ok_or(Status::BAD_REQUEST)?;
        if body.len() < 32 || !body.starts_with(&epoch.to_be_bytes()) {
            return Err(Status::BAD_REQUEST);
        }
    }
    if !valid_id(&id) || body.len() < 28 {
        return Err(Status::BAD_REQUEST);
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
) -> Result<Response, Status> {
    if cursor != "start" && !valid_id(&cursor) {
        return Err(Status::BAD_REQUEST);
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
            Some((id,seq,data)) => ([("x-cairn-id",id),("x-cairn-sequence",seq.to_string()),("cache-control","no-store".to_owned())],data).into_response(),
            None => (Status::NO_CONTENT,[("cache-control","no-store")]).into_response(),
        })
    }).await
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args_os().skip(1);
    let db_path = args
        .next()
        .ok_or("Expected database path and grants.json")?;
    let config = args.next().ok_or("Expected grants.json")?;
    let config = std::path::PathBuf::from(config);
    load_grants(&config)?;
    let db = Connection::open(db_path)?;
    db.execute_batch(
        "PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS ops (
          share TEXT NOT NULL, id TEXT NOT NULL, seq INTEGER NOT NULL,
          envelope BLOB NOT NULL, PRIMARY KEY(share,seq), UNIQUE(share,id)
        ) STRICT;",
    )?;
    membership::initialize(&db)?;
    let app = Router::new()
        .route(
            "/v1/shares/{share}/members",
            get(membership::list).post(membership::modify),
        )
        .route("/v1/shares/{share}/ops/{id}", put(append))
        .route("/v1/shares/{share}/next/{cursor}", get(next))
        .layer(DefaultBodyLimit::max(1024 * 1024))
        .with_state(Arc::new(Server {
            config,
            db: Mutex::new(db),
        }));
    let port = std::env::var("CAIRN_PORT")
        .unwrap_or_else(|_| "47392".into())
        .parse::<u16>()?;
    let bind = std::env::var("CAIRN_BIND").unwrap_or_else(|_| "127.0.0.1".into());
    let listener = tokio::net::TcpListener::bind((bind.as_str(), port)).await?;
    println!("http://{}", listener.local_addr()?);
    axum::serve(listener, app).await?;
    Ok(())
}
