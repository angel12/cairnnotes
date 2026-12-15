//! Private, ephemeral drawing previews. No payload enters the operation log.
use super::{Server, Status, credential, valid_hex};
use axum::{
    Json,
    body::Bytes,
    extract::{Path, Query, State},
    http::HeaderMap,
    response::{IntoResponse, Response},
};
use serde::Deserialize;
use serde_json::json;
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

const ROOM_LIMIT: usize = 4 * 1024 * 1024;
const TTL: Duration = Duration::from_secs(10);
type Key = (String, String, String);

pub struct Store {
    budget: usize,
    streams: Mutex<HashMap<Key, Stream>>,
}

impl Default for Store {
    fn default() -> Self {
        Self {
            budget: std::env::var("CAIRN_INK_PREVIEW_BYTES")
                .ok()
                .and_then(|s| s.parse().ok())
                .unwrap_or(64 * 1024 * 1024),
            streams: Mutex::default(),
        }
    }
}

struct Stream {
    ended: bool,
    owner: String,
    touched: Instant,
    first: u32,
    frames: Vec<String>,
    pending: String,
    next_part: u32,
    pending_seq: u32,
    pending_full: bool,
    parts: u32,
}

impl Stream {
    fn new(owner: String, ended: bool) -> Self {
        Self {
            ended,
            owner,
            touched: Instant::now(),
            first: 0,
            frames: vec![],
            pending: String::new(),
            next_part: 0,
            pending_seq: 0,
            pending_full: false,
            parts: 0,
        }
    }
    fn head(&self) -> u32 {
        self.first
            .saturating_add(self.frames.len() as u32)
            .saturating_sub(1)
    }
    fn size(&self) -> usize {
        self.frames.iter().map(String::len).sum::<usize>() + self.pending.len()
    }
}

#[derive(Deserialize)]
pub struct Write {
    peer: String,
    seq: u32,
    kind: String,
    part: u32,
    parts: u32,
}

#[derive(Deserialize)]
pub struct Cursor {
    pub peer: String,
    pub after: u32,
}

impl Store {
    pub fn expire(&self) {
        if let Ok(mut streams) = self.streams.lock() {
            streams.retain(|_, s| s.touched.elapsed() < TTL);
        }
    }

    fn update(&self, key: Key, owner: String, w: Write, data: String) -> Status {
        self.expire();
        let Ok(mut streams) = self.streams.lock() else {
            return Status::SERVICE_UNAVAILABLE;
        };
        if streams.get(&key).is_some_and(|s| s.owner != owner) {
            return Status::FORBIDDEN;
        }
        if w.kind == "end" {
            // A cancelled upload can arrive after Discard. Keep a short-lived
            // tombstone with no payload so it cannot reopen this session.
            if streams.len() < 512 || streams.contains_key(&key) {
                streams.insert(key, Stream::new(owner, true));
            }
            return Status::NO_CONTENT;
        }
        if streams.get(&key).is_some_and(|s| s.ended) {
            return Status::CONFLICT;
        }
        if w.kind == "ping" {
            let Some(s) = streams.get_mut(&key) else {
                return Status::CONFLICT;
            };
            s.touched = Instant::now();
            return Status::NO_CONTENT;
        }
        let full = w.kind == "full";
        if !full && w.kind != "delta"
            || !(1..=8).contains(&w.parts)
            || w.part >= w.parts
            || !(1..=i32::MAX as u32).contains(&w.seq)
            || data.is_empty()
            || !data
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"+/=".contains(&b))
        {
            return Status::BAD_REQUEST;
        }
        if !streams.contains_key(&key) && (!full || w.part != 0) {
            return Status::CONFLICT;
        }
        if streams.len() >= 512 && !streams.contains_key(&key) {
            return Status::TOO_MANY_REQUESTS;
        }
        let mut total = data.len();
        let mut room = data.len();
        for ((share, id, _), s) in streams.iter() {
            let size = s.size();
            total += size;
            if share == &key.0 && id == &key.1 {
                room += size;
            }
        }
        if total > self.budget {
            return Status::SERVICE_UNAVAILABLE;
        }
        // Keep the committed prefix readable during multipart uploads. Under
        // pressure only an incoming replacement may evict its own old history.
        let evict = room > ROOM_LIMIT && full;
        if evict && let Some(stream) = streams.get(&key) {
            room -= stream.frames.iter().map(String::len).sum::<usize>();
        }
        if room > ROOM_LIMIT {
            return Status::PAYLOAD_TOO_LARGE;
        }
        let s = streams
            .entry(key)
            .or_insert_with(|| Stream::new(owner, false));
        if w.seq <= s.head()
            || (!full && (s.frames.is_empty() || w.seq != s.head() + 1 || s.frames.len() >= 256))
        {
            return Status::CONFLICT;
        }
        if w.part == 0 {
            s.pending_full = full;
            s.pending.clear();
            s.pending_seq = w.seq;
            s.parts = w.parts;
            s.next_part = 0;
        }
        if s.pending_seq != w.seq
            || s.parts != w.parts
            || s.next_part != w.part
            || full != s.pending_full
        {
            return Status::CONFLICT;
        }
        if evict {
            s.frames.clear();
        }
        s.touched = Instant::now();
        s.pending.push_str(&data);
        s.next_part += 1;
        if s.next_part == s.parts {
            if full {
                s.frames.clear();
                s.first = w.seq;
            }
            s.frames.push(std::mem::take(&mut s.pending));
            Status::NO_CONTENT
        } else {
            Status::ACCEPTED
        }
    }
}

pub async fn write(
    State(server): State<Arc<Server>>,
    Path((share, room)): Path<(String, String)>,
    Query(w): Query<Write>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, Status> {
    if !valid_hex(&room, 64) || !valid_hex(&w.peer, 32) || headers.contains_key("x-cairn-scope") {
        return Err(Status::BAD_REQUEST);
    }
    let owner = credential(&headers)?;
    let data = String::from_utf8(body.to_vec()).map_err(|_| Status::BAD_REQUEST)?;
    let state = server.clone();
    server
        .run(headers, share, true, move |_, share| {
            let key = (share.clone(), room.clone(), w.peer.clone());
            let notify = w.kind != "ping";
            let status = state.ink.update(key, owner, w, data);
            if notify && status == Status::NO_CONTENT {
                state.events.wake(share, room);
            }
            Ok(status.into_response())
        })
        .await
        .map_err(super::Failure::status)
}

pub async fn read(
    State(server): State<Arc<Server>>,
    Path((share, room)): Path<(String, String)>,
    Query(cursor): Query<Cursor>,
    headers: HeaderMap,
) -> Result<Response, Status> {
    if !valid_hex(&room, 64) || headers.contains_key("x-cairn-scope") {
        return Err(Status::BAD_REQUEST);
    }
    let state = server.clone();
    server
        .run(headers, share, false, move |_, share| {
            state.ink.expire();
            let Ok(streams) = state.ink.streams.lock() else {
                return Ok(Status::SERVICE_UNAVAILABLE.into_response());
            };
            let active: Vec<_> = streams
                .iter()
                .filter(|((a, b, _), s)| *a == share && *b == room && !s.frames.is_empty())
                .collect();
            let peers: Vec<_> = active.iter().map(|((_, _, peer), _)| peer).collect();
            let (first, head, ops) = if let [((_, _, peer), s)] = active.as_slice() {
                let skip = if &cursor.peer == peer && cursor.after <= s.head() {
                    (cursor.after + 1).saturating_sub(s.first) as usize
                } else {
                    0
                };
                (s.first + skip as u32, s.head(), &s.frames[skip..])
            } else {
                (0, 0, &[][..])
            };
            Ok(Json(json!({"first":first,"head":head,"ops":ops,"presence":peers})).into_response())
        })
        .await
        .map_err(super::Failure::status)
}

#[cfg(test)]
mod tests {
    use super::{Status, Store, TTL, Write};

    #[test]
    fn expiry_drops_replay_and_discard_blocks_late_uploads() {
        let store = Store::default();
        let key = ("share".to_owned(), "room".to_owned(), "peer".to_owned());
        let send = |kind: &str, seq| {
            store.update(
                key.clone(),
                "owner".into(),
                Write {
                    peer: key.2.clone(),
                    seq,
                    kind: kind.into(),
                    part: 0,
                    parts: 1,
                },
                "YWJj".into(),
            )
        };
        assert_eq!(send("full", 1), Status::NO_CONTENT);
        store.streams.lock().unwrap().get_mut(&key).unwrap().touched -= TTL;
        assert_eq!(send("delta", 2), Status::CONFLICT);
        assert!(store.streams.lock().unwrap().is_empty());
        assert_eq!(send("full", 3), Status::NO_CONTENT);
        assert_eq!(send("end", 4), Status::NO_CONTENT);
        assert_eq!(send("full", 5), Status::CONFLICT);
        assert_eq!(store.streams.lock().unwrap()[&key].size(), 0);
    }
}
