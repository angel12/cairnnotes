//! `POST /v1/shares/{share}/live/{room}/retire`: an editor states that a snapshot
//! holds every edit in a live room up to `head`. Retention may remove the room
//! after a grace period, but only while no further edit has arrived.
//! See `docs/retention-contract.md` §3.
use super::{Server, Status, valid_hex, valid_id};
use crate::storage;
use axum::{
    body::Bytes,
    extract::{Path, State},
    http::HeaderMap,
    response::{IntoResponse, Response},
};
use rusqlite::{OptionalExtension, TransactionBehavior, params};
use serde::Deserialize;
use std::sync::Arc;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
struct Retirement {
    head: i64,
    snapshot: String,
}

pub async fn retire(
    State(server): State<Arc<Server>>,
    Path((share, room)): Path<(String, String)>,
    headers: HeaderMap,
    body: Bytes,
) -> Result<Response, Status> {
    let request: Retirement = serde_json::from_slice(&body).map_err(|_| Status::BAD_REQUEST)?;
    if !valid_hex(&room, 64) || !valid_id(&request.snapshot) || request.head < 1 {
        return Err(Status::BAD_REQUEST);
    }
    server
        .run(headers, share, true, move |db, share| {
            let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
            if storage::room_pruned(&tx, &share, &room)? {
                return Ok(Status::GONE.into_response());
            }
            let head: i64 = tx.query_row(
                "SELECT COALESCE(MAX(seq),0) FROM live_ops_v1 WHERE share=?1 AND room=?2",
                params![share, room],
                |r| r.get(0),
            )?;
            if head != request.head {
                return Ok(Status::PRECONDITION_FAILED.into_response());
            }
            let published = tx
                .query_row(
                    "SELECT 1 FROM ops WHERE share=?1 AND id=?2",
                    params![share, request.snapshot],
                    |_| Ok(()),
                )
                .optional()?
                .is_some();
            if !published {
                return Ok(Status::CONFLICT.into_response());
            }
            // A replay keeps the original time so the grace period cannot be extended
            // or shortened by retries.
            tx.execute(
                "INSERT INTO live_rooms_v1(share,room,retired_head,retired_snapshot,retired_at)
                 VALUES(?1,?2,?3,?4,unixepoch())
                 ON CONFLICT(share,room) DO UPDATE SET
                   retired_snapshot=excluded.retired_snapshot,
                   retired_at=CASE WHEN live_rooms_v1.retired_head IS excluded.retired_head
                     THEN COALESCE(live_rooms_v1.retired_at,excluded.retired_at)
                     ELSE excluded.retired_at END,
                   retired_head=excluded.retired_head",
                params![share, room, request.head, request.snapshot],
            )?;
            tx.commit()?;
            Ok(Status::NO_CONTENT.into_response())
        })
        .await
        .map_err(crate::Failure::status)
}
