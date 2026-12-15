//! Encrypted live-collaboration rooms: a durable, ordered log of opaque client
//! ciphertexts plus short-lived presence. The server never sees plaintext or keys.
use super::{Server, Status, valid_hex};
use axum::{
    Json,
    body::Bytes,
    extract::{Path, Query, State},
    http::HeaderMap,
    response::{IntoResponse, Response},
};
use base64::{Engine, engine::general_purpose::STANDARD};
use rusqlite::{Connection, OptionalExtension, TransactionBehavior, params};
use serde::{Deserialize, Serialize};
use std::{
    collections::{BTreeMap, HashMap},
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

/// Largest accepted base64 operation, matching the snapshot log's 1 MiB body limit.
pub const MAX_OP_ENCODED: usize = 1024 * 1024;
/// Request body limit for an append: one maximal operation plus its JSON framing.
pub const MAX_APPEND_BODY: usize = MAX_OP_ENCODED + 4096;
/// Largest accepted base64 presence payload.
const MAX_PRESENCE_ENCODED: usize = 8 * 1024;
/// Presence older than this is dropped. Clients refresh well inside it while polling.
const PRESENCE_TTL: Duration = Duration::from_secs(10);
/// Bounds memory per room; a further distinct peer is refused until others expire.
const MAX_PEERS_PER_ROOM: usize = 64;
/// Most operations in one page. The client keeps polling until it reaches `head`.
const PAGE_OPS: i64 = 256;
/// Approximate decoded bytes per page; a page always carries at least one operation.
const PAGE_BYTES: usize = 4 * 1024 * 1024;

pub fn initialize(db: &Connection) -> rusqlite::Result<()> {
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS live_ops_v1 (
          share TEXT NOT NULL, room TEXT NOT NULL, seq INTEGER NOT NULL, id TEXT NOT NULL,
          data BLOB NOT NULL, PRIMARY KEY(share,room,seq), UNIQUE(share,room,id)
        ) STRICT;",
    )
}

type RoomKey = (String, String);

/// One peer's latest presence payload and when it arrived.
#[derive(Debug)]
struct Beacon {
    seen: Instant,
    data: String,
}

impl Beacon {
    fn is_live(&self, now: Instant) -> bool {
        now.duration_since(self.seen) < PRESENCE_TTL
    }
}

/// Ephemeral, in-memory presence per room. Lost on restart by design.
#[derive(Debug, Default)]
pub struct Presence {
    rooms: Mutex<HashMap<RoomKey, BTreeMap<String, Beacon>>>,
}

impl Presence {
    /// Records `data` for `peer`, or returns `false` when the room is full of other live peers.
    fn update(&self, key: RoomKey, peer: String, data: String) -> bool {
        let now = Instant::now();
        let mut rooms = self.rooms.lock().expect("presence lock poisoned");
        // Sweep every room so abandoned rooms do not accumulate.
        rooms.retain(|_, peers| {
            peers.retain(|_, beacon| beacon.is_live(now));
            !peers.is_empty()
        });
        let peers = rooms.entry(key).or_default();
        if !peers.contains_key(&peer) && peers.len() >= MAX_PEERS_PER_ROOM {
            return false;
        }
        peers.insert(peer, Beacon { seen: now, data });
        true
    }

    /// Live payloads ordered by peer ID.
    fn active(&self, key: &RoomKey) -> Vec<String> {
        let now = Instant::now();
        let rooms = self.rooms.lock().expect("presence lock poisoned");
        rooms.get(key).map_or_else(Vec::new, |peers| {
            peers
                .values()
                .filter(|beacon| beacon.is_live(now))
                .map(|beacon| beacon.data.clone())
                .collect()
        })
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Cursor {
    #[serde(default)]
    pub(crate) after: u32,
}

#[derive(Serialize)]
struct Page {
    #[serde(skip_serializing_if = "Option::is_none")]
    first: Option<i64>,
    head: i64,
    ops: Vec<String>,
    presence: Vec<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Append {
    #[serde(default)]
    checkpoint: bool,
    expected: i64,
    id: String,
    data: String,
}

#[derive(Serialize)]
struct Appended {
    head: i64,
}

fn valid_room(room: &str) -> bool {
    valid_hex(room, 64)
}

/// Decodes canonical standard base64, rejecting empty or malformed input.
fn decode(data: &str) -> Result<Vec<u8>, Status> {
    STANDARD
        .decode(data)
        .ok()
        .filter(|bytes| !bytes.is_empty())
        .ok_or(Status::BAD_REQUEST)
}

fn head(db: &Connection, share: &str, room: &str) -> rusqlite::Result<i64> {
    db.query_row(
        "SELECT COALESCE(MAX(seq),0) FROM live_ops_v1 WHERE share=?1 AND room=?2",
        params![share, room],
        |row| row.get(0),
    )
}

/// `GET /v1/shares/{share}/live/{room}?after=N`
pub async fn read(
    State(server): State<Arc<Server>>,
    Path((share, room)): Path<(String, String)>,
    Query(cursor): Query<Cursor>,
    headers: HeaderMap,
) -> Result<Response, Status> {
    if !valid_room(&room) {
        return Err(Status::BAD_REQUEST);
    }
    let after = i64::from(cursor.after);
    let supports_base = headers.get("x-cairn-live").is_some_and(|v| v == "2");
    let state = Arc::clone(&server);
    server
        .run(headers, share, false, move |db, share| {
            let tx = db.transaction()?;
            if crate::storage::room_pruned(&tx, &share, &room)? {
                return Ok(Status::GONE.into_response());
            }
            let head = head(&tx, &share, &room)?;
            let first: i64 = tx.query_row(
                "SELECT coalesce(min(seq),1) FROM live_ops_v1 WHERE share=? AND room=?",
                params![share, room],
                |r| r.get(0),
            )?;
            let reset = (first > after + 1).then_some(first);
            if reset.is_some() && !supports_base {
                return Ok(Status::UPGRADE_REQUIRED.into_response());
            }
            let mut ops = Vec::new();
            let mut bytes = 0;
            {
                let mut stmt = tx.prepare(
                    "SELECT data FROM live_ops_v1 WHERE share=?1 AND room=?2 AND seq>?3
                     ORDER BY seq LIMIT ?4",
                )?;
                let mut rows = stmt.query(params![share, room, after, PAGE_OPS])?;
                while let Some(row) = rows.next()? {
                    let data: Vec<u8> = row.get(0)?;
                    if !ops.is_empty() && bytes + data.len() > PAGE_BYTES {
                        break;
                    }
                    bytes += data.len();
                    ops.push(STANDARD.encode(data));
                }
            }
            tx.finish()?;
            let presence = state.presence.active(&(share, room));
            Ok((
                [("cache-control", "no-store")],
                Json(Page {
                    first: reset,
                    head,
                    ops,
                    presence,
                }),
            )
                .into_response())
        })
        .await
        .map_err(crate::Failure::status)
}

/// `PUT /v1/shares/{share}/live/{room}`: append when the head still equals `expected`.
pub async fn append(
    State(server): State<Arc<Server>>,
    Path((share, room)): Path<(String, String)>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, Status> {
    if !valid_room(&room) {
        return Err(Status::BAD_REQUEST);
    }
    let request: Append = serde_json::from_slice(&body).map_err(|_| Status::BAD_REQUEST)?;
    if request.data.len() > MAX_OP_ENCODED {
        return Err(Status::PAYLOAD_TOO_LARGE);
    }
    if !valid_hex(&request.id, 32) || request.expected < 0 {
        return Err(Status::BAD_REQUEST);
    }
    if request.checkpoint
        && (request.expected < 127 || headers.get("x-cairn-live").is_none_or(|v| v != "2"))
    {
        return Err(Status::BAD_REQUEST);
    }
    let events = server.clone();
    let data = decode(&request.data)?;
    server
        .run(headers, share, true, move |db, share| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            // Retention removed this room; recreating it would hide that from peers.
            if crate::storage::room_pruned(&tx, &share, &room)? {
                return Ok(Status::GONE.into_response());
            }
            let previous = tx
                .query_row(
                    "SELECT seq, data = ?4 FROM live_ops_v1 WHERE share=?1 AND room=?2 AND id=?3",
                    params![share, room, request.id, data],
                    |row| Ok((row.get::<_, i64>(0)?, row.get::<_, bool>(1)?)),
                )
                .optional()?;
            // A lost acknowledgment replays an already committed operation; answer as before.
            let committed = match previous {
                Some((seq, true)) => seq,
                Some((_, false)) => return Ok(Status::CONFLICT.into_response()),
                None => {
                    let head = head(&tx, &share, &room)?;
                    if head != request.expected {
                        return Ok(Status::PRECONDITION_FAILED.into_response());
                    }
                    // A checkpoint is a complete encrypted Yrs update, including
                    // tombstones. Replace the prefix in the same transaction.
                    if request.checkpoint {
                        tx.execute(
                            "DELETE FROM live_ops_v1 WHERE share=? AND room=? AND seq<=?",
                            params![share, room, head],
                        )?;
                    }
                    tx.execute(
                        "INSERT INTO live_ops_v1(share,room,seq,id,data) VALUES(?1,?2,?3,?4,?5)",
                        params![share, room, head + 1, request.id, data],
                    )?;
                    tx.commit()?;
                    events.events.wake(share, room);
                    head + 1
                }
            };
            Ok(Json(Appended { head: committed }).into_response())
        })
        .await
        .map_err(crate::Failure::status)
}

/// `PUT /v1/shares/{share}/live/{room}/presence/{peer}` with a raw base64 body.
pub async fn announce(
    State(server): State<Arc<Server>>,
    Path((share, room, peer)): Path<(String, String, String)>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, Status> {
    if !valid_room(&room) || !valid_hex(&peer, 32) {
        return Err(Status::BAD_REQUEST);
    }
    if body.len() > MAX_PRESENCE_ENCODED {
        return Err(Status::PAYLOAD_TOO_LARGE);
    }
    let data = String::from_utf8(body.to_vec()).map_err(|_| Status::BAD_REQUEST)?;
    decode(&data)?;
    let state = Arc::clone(&server);
    server
        .run(headers, share, true, move |db, share| {
            if crate::storage::room_pruned(db, &share, &room)? {
                return Ok(Status::GONE.into_response());
            }
            Ok(
                if state
                    .presence
                    .update((share.clone(), room.clone()), peer, data)
                {
                    state.events.wake(share, room);
                    Status::NO_CONTENT.into_response()
                } else {
                    Status::TOO_MANY_REQUESTS.into_response()
                },
            )
        })
        .await
        .map_err(crate::Failure::status)
}
